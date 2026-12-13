#include "engine/graphics/BloomPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

constexpr VkFormat kBloomFormat = VK_FORMAT_R16G16B16A16_SFLOAT;

//! Mirror of BloomPushConstants in Bloom.slang.
struct alignas(16) BloomPushConstants {
    float target_width;
    float target_height;
    float source_width;
    float source_height;
    float threshold;
    float intensity;
    float exposure;
    uint32_t stage;
    float _pad[2] = {0.0f, 0.0f};
};

static_assert(sizeof(BloomPushConstants) == 48, "BloomPushConstants must match Bloom.slang");
static_assert(offsetof(BloomPushConstants, source_width) == 8);
static_assert(offsetof(BloomPushConstants, threshold) == 16);
static_assert(offsetof(BloomPushConstants, stage) == 28);

//! The bloom target is a quarter of the render resolution in each axis: 1/16 of the pixels.
//! Bloom is the lowest frequency thing in the frame, and the kernel's two-texel stride still
//! reaches 16 pixels of the frame.
VkExtent2D QuarterExtent(VkExtent2D extent) {
    return VkExtent2D{.width = extent.width > 3 ? extent.width / 4 : 1,
                      .height = extent.height > 3 ? extent.height / 4 : 1};
}

//! Linear clamp, one mip: the kernel reads between texels and the tonemap upsamples the
//! result, so a nearest filter would turn the glow into 4x4 blocks.
bool CreateLinearSampler(VkDevice device, VkSampler& sampler) {
    if (sampler != VK_NULL_HANDLE)
        return true;

    VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    info.magFilter = VK_FILTER_LINEAR;
    info.minFilter = VK_FILTER_LINEAR;
    info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
    info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.maxLod = 0.0f;
    if (vkCreateSampler(device, &info, nullptr, &sampler) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Bloom: failed to create the linear sampler");
        sampler = VK_NULL_HANDLE;
        return false;
    }
    return true;
}

void ClearBlack(RGExecuteContext& ctx, RGResourceHandle target) {
    VkClearColorValue clear{};
    VkImageSubresourceRange range{};
    range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    range.baseMipLevel = 0;
    range.levelCount = 1;
    range.baseArrayLayer = 0;
    range.layerCount = 1;
    vkCmdClearColorImage(ctx.cmd_buffer, ctx.GetTexture(target), VK_IMAGE_LAYOUT_GENERAL, &clear, 1, &range);
}

float ClampedExposure(const RenderSettings* settings) {
    const float authored = settings != nullptr ? settings->exposure : 1.0f;
    return authored > 0.05f ? (authored < 16.0f ? authored : 16.0f) : 0.05f;
}

}  // namespace

BloomDownsamplePass::~BloomDownsamplePass() {
    if (device_ != nullptr && sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), sampler_, nullptr);
}

void BloomDownsamplePass::Collect(CollectContext& ctx) {
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    size_ = extent != nullptr ? QuarterExtent(*extent) : VkExtent2D{};

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    threshold_ = settings != nullptr ? settings->bloom_threshold : 1.2f;
    intensity_ = settings != nullptr && settings->bloom ? settings->bloom_intensity : 0.0f;
    exposure_ = ClampedExposure(settings);

    // Same source as the tonemap: with TAA on, the resolved HDR image, not the scene target
    // the history already consumed.
    const auto* taa = ctx.cpu_bb.GetAs<bool>(RGTag_v<"TaaResolved">);
    taa_input_ = taa != nullptr && *taa;

    device_ = &ctx.graph.GetDevice();
    LoadShader(ctx.engine);
}

void BloomDownsamplePass::Setup(RenderGraphBuilder& builder) {
    if (size_.width == 0 || size_.height == 0)
        return;

    if (taa_input_)
        source_ = builder.Read(RGTag_v<"TaaColor">, RGUsageHint::ShaderRead);
    else
        source_ = builder.Read(RGTag_v<"SceneColor">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{.width = size_.width,
                       .height = size_.height,
                       .layers = 1,
                       .mips = 1,
                       .format = kBloomFormat,
                       .usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "BloomQuarter"};
    quarter_ = builder.Write(builder.CreateTexture("BloomQuarter", desc), RGUsageHint::StorageWrite);
    builder.Export(RGTag_v<"BloomQuarter">, quarter_);
}

void BloomDownsamplePass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& target = ctx.GetTextureDesc(quarter_);
    if (target.width == 0 || target.height == 0)
        return;

    Shader* shader = shader_.Get();
    if (intensity_ <= 0.0f || shader == nullptr || device_ == nullptr || !EnsureSampler(*device_)) {
        // Bloom off: the blur would multiply its result by zero, so the downsample is not
        // worth a dispatch either. The disabled path is one quarter-resolution clear.
        ClearBlack(ctx, quarter_);
        return;
    }

    const RGTextureDesc& source = ctx.GetTextureDesc(source_);
    BindComputeShader(ctx.cmd_buffer, *shader);

    VkDescriptorImageInfo source_info{};
    source_info.sampler = sampler_;
    source_info.imageView = ctx.GetImageView(source_);
    source_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkDescriptorImageInfo target_info{};
    target_info.imageView = ctx.GetImageView(quarter_);
    target_info.imageLayout = VK_IMAGE_LAYOUT_GENERAL;

    VkWriteDescriptorSet writes[2] = {};
    writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[0].dstBinding = 0;
    writes[0].descriptorCount = 1;
    writes[0].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    writes[0].pImageInfo = &source_info;
    writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[1].dstBinding = 1;
    writes[1].descriptorCount = 1;
    writes[1].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    writes[1].pImageInfo = &target_info;
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_COMPUTE, shader->layout, 0, 2, writes);

    const BloomPushConstants pc{.target_width = static_cast<float>(target.width),
                                .target_height = static_cast<float>(target.height),
                                .source_width = static_cast<float>(source.width),
                                .source_height = static_cast<float>(source.height),
                                .threshold = threshold_,
                                .intensity = 0.0f,
                                .exposure = exposure_,
                                .stage = 0};
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
    vkCmdDispatch(ctx.cmd_buffer, (target.width + 7) / 8, (target.height + 7) / 8, 1);
}

bool BloomDownsamplePass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Bloom downsample: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool BloomDownsamplePass::EnsureSampler(VulkanDevice& device) {
    return CreateLinearSampler(device.GetDevice(), sampler_);
}

BloomPass::~BloomPass() {
    if (device_ != nullptr && sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), sampler_, nullptr);
}

void BloomPass::Collect(CollectContext& ctx) {
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    size_ = extent != nullptr ? QuarterExtent(*extent) : VkExtent2D{};

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    // Absence of the system means the default look; a scene that turned bloom off pays only
    // the clear of the quarter-resolution target.
    intensity_ = settings != nullptr && settings->bloom ? settings->bloom_intensity : 0.0f;
    // The threshold is in exposed units, so the pass has to know the exposure the tonemap
    // will apply. Same clamp as `TonemapPass`: the two must agree or a highlight glows at one
    // exposure and not at another.
    exposure_ = ClampedExposure(settings);

    device_ = &ctx.graph.GetDevice();
    LoadShader(ctx.engine);
}

void BloomPass::Setup(RenderGraphBuilder& builder) {
    if (size_.width == 0 || size_.height == 0)
        return;

    quarter_ = builder.Read(RGTag_v<"BloomQuarter">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{.width = size_.width,
                       .height = size_.height,
                       .layers = 1,
                       .mips = 1,
                       .format = kBloomFormat,
                       .usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "BloomColor"};
    bloom_ = builder.Write(builder.CreateTexture("BloomColor", desc), RGUsageHint::StorageWrite);
    builder.Export(RGTag_v<"BloomTexture">, bloom_);
}

void BloomPass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& target = ctx.GetTextureDesc(bloom_);
    if (target.width == 0 || target.height == 0)
        return;

    Shader* shader = shader_.Get();
    if (intensity_ <= 0.0f || shader == nullptr || device_ == nullptr || !EnsureSampler(*device_)) {
        // The tonemap adds the sample unconditionally, and black is "no glow".
        ClearBlack(ctx, bloom_);
        return;
    }

    const RGTextureDesc& source = ctx.GetTextureDesc(quarter_);
    BindComputeShader(ctx.cmd_buffer, *shader);

    VkDescriptorImageInfo source_info{};
    source_info.sampler = sampler_;
    source_info.imageView = ctx.GetImageView(quarter_);
    source_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkDescriptorImageInfo target_info{};
    target_info.imageView = ctx.GetImageView(bloom_);
    target_info.imageLayout = VK_IMAGE_LAYOUT_GENERAL;

    VkWriteDescriptorSet writes[2] = {};
    writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[0].dstBinding = 0;
    writes[0].descriptorCount = 1;
    writes[0].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    writes[0].pImageInfo = &source_info;
    writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[1].dstBinding = 1;
    writes[1].descriptorCount = 1;
    writes[1].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    writes[1].pImageInfo = &target_info;
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_COMPUTE, shader->layout, 0, 2, writes);

    const BloomPushConstants pc{.target_width = static_cast<float>(target.width),
                                .target_height = static_cast<float>(target.height),
                                .source_width = static_cast<float>(source.width),
                                .source_height = static_cast<float>(source.height),
                                .threshold = 0.0f,
                                .intensity = intensity_,
                                .exposure = exposure_,
                                .stage = 1};
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);
    vkCmdDispatch(ctx.cmd_buffer, (target.width + 7) / 8, (target.height + 7) / 8, 1);
}

bool BloomPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Bloom: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool BloomPass::EnsureSampler(VulkanDevice& device) {
    return CreateLinearSampler(device.GetDevice(), sampler_);
}

}  // namespace tryengine::graphics
