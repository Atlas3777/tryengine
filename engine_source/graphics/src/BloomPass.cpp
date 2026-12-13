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
    float threshold;
    float intensity;
    float exposure;
    float _pad[3] = {0.0f, 0.0f, 0.0f};
};

static_assert(sizeof(BloomPushConstants) == 32, "BloomPushConstants must match Bloom.slang");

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

}  // namespace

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
    threshold_ = settings != nullptr ? settings->bloom_threshold : 1.2f;
    // The threshold is in exposed units, so the pass has to know the exposure the tonemap
    // will apply. Same clamp as `TonemapPass`: the two must agree or a highlight glows at one
    // exposure and not at another.
    const float authored = settings != nullptr ? settings->exposure : 1.0f;
    exposure_ = authored > 0.05f ? (authored < 16.0f ? authored : 16.0f) : 0.05f;

    // Same source as the tonemap: with TAA on, the resolved HDR image, not the scene target
    // the history already consumed.
    const auto* taa = ctx.cpu_bb.GetAs<bool>(RGTag_v<"TaaResolved">);
    taa_input_ = taa != nullptr && *taa;

    device_ = &ctx.graph.GetDevice();
    LoadShader(ctx.engine);
}

void BloomPass::Setup(RenderGraphBuilder& builder) {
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
                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "BloomColor"};
    bloom_ = builder.Write(builder.CreateTexture("BloomColor", desc), RGUsageHint::ColorAttachment);
    builder.Export(RGTag_v<"BloomTexture">, bloom_);
}

void BloomPass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& desc = ctx.GetTextureDesc(bloom_);
    if (desc.width == 0 || desc.height == 0)
        return;

    RGColorAttachment attachment{};
    attachment.handle = bloom_;
    // The whole target is rewritten, so a disabled bloom only has to leave it black: the
    // tonemap adds the sample unconditionally, and black is "no glow".
    attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    attachment.clear_value.color = {{0.0f, 0.0f, 0.0f, 1.0f}};

    ctx.BeginRendering({&attachment, 1}, nullptr, VkRect2D{{0, 0}, {desc.width, desc.height}});

    Shader* shader = shader_.Get();
    if (intensity_ > 0.0f && shader != nullptr && device_ != nullptr && EnsureSampler(*device_)) {
        BindFullscreenShader(ctx.cmd_buffer, *shader, {desc.width, desc.height});

        // Set 0 is the pass scope, pushed rather than allocated: the image is the frame's
        // scene target, not a property of a material.
        VkDescriptorImageInfo info{};
        info.sampler = sampler_;
        info.imageView = ctx.GetImageView(source_);
        info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

        VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
        write.dstBinding = 0;
        write.descriptorCount = 1;
        write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        write.pImageInfo = &info;
        vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 1, &write);

        const BloomPushConstants pc{.target_width = static_cast<float>(desc.width),
                                    .target_height = static_cast<float>(desc.height),
                                    .threshold = threshold_,
                                    .intensity = intensity_,
                                    .exposure = exposure_};
        vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                           sizeof(pc), &pc);

        vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    }

    ctx.EndRendering();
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
