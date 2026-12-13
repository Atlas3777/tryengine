#include "engine/graphics/SsaoPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! Fixed constants of the effect. Radius and intensity are authored in `SceneSettings`: a
//! large radius is what makes a hanging object darken the floor under it, so it is a scene
//! decision, not a renderer-wide one. The bias keeps a surface from occluding itself; power
//! shapes the falloff, because a linear AO reads as a uniform grey wash.
constexpr float kSsaoBias = 0.02f;
constexpr float kSsaoPower = 1.5f;

//! How far a 4x4 blur neighbor may differ in linear view depth and still contribute.
constexpr float kSsaoBlurDepthThreshold = 0.15f;

constexpr VkFormat kRawFormat = VK_FORMAT_R16G16_SFLOAT;
constexpr VkFormat kAoFormat = VK_FORMAT_R8_UNORM;

struct alignas(16) SsaoParamsGPU {
    das::float4x4 proj;
    das::float4x4 view;
    das::float2 target_size;
    float radius;
    float intensity;
    float bias;
    float power;
    float _pad[2] = {0.0f, 0.0f};
};

static_assert(sizeof(SsaoParamsGPU) == 160, "SsaoParamsGPU must match SsaoParams in Ssao.slang");
static_assert(offsetof(SsaoParamsGPU, view) == 64);
static_assert(offsetof(SsaoParamsGPU, target_size) == 128);
static_assert(offsetof(SsaoParamsGPU, radius) == 136);
static_assert(offsetof(SsaoParamsGPU, bias) == 144);

//! Single BDA pointer: the parameter block does not fit into the 128-byte push range.
struct SsaoPushConstants {
    VkDeviceAddress params;
};

static_assert(sizeof(SsaoPushConstants) == 8);

//! Mirror of BlurPushConstants in SsaoBlur.slang.
struct BlurPushConstants {
    float target_width;
    float target_height;
    float depth_threshold;
    float _pad = 0.0f;
};

static_assert(sizeof(BlurPushConstants) == 16);

bool CreatePointSampler(VkDevice device, VkSampler& sampler) {
    if (sampler != VK_NULL_HANDLE)
        return true;

    VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    info.magFilter = VK_FILTER_NEAREST;
    info.minFilter = VK_FILTER_NEAREST;
    info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
    info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.maxLod = 0.0f;
    if (vkCreateSampler(device, &info, nullptr, &sampler) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "SSAO: failed to create the point sampler");
        sampler = VK_NULL_HANDLE;
        return false;
    }
    return true;
}

VkExtent2D HalfExtent(VkExtent2D extent) {
    return VkExtent2D{.width = extent.width > 1 ? extent.width / 2 : 1,
                      .height = extent.height > 1 ? extent.height / 2 : 1};
}

}  // namespace

SsaoPass::~SsaoPass() {
    if (device_ != nullptr && point_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), point_sampler_, nullptr);
}

void SsaoPass::Collect(CollectContext& ctx) {
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent != nullptr)
        half_ = HalfExtent(*extent);

    // Absence of the system means the default path; the editor, the game and the benchmark
    // all register it, but a test harness should not lose the pass to a missing system.
    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    const bool enabled = settings == nullptr || settings->ssao;
    // A prepass that did not run (SSAO off, or its shader is not resident yet) leaves no
    // depth/normal pair: AO then has nothing to read and the forward path owns the depth.
    const auto* prepass = ctx.cpu_bb.GetAs<bool>(RGTag_v<"PrepassActive">);
    const bool prepass_active = prepass != nullptr && *prepass;
    if (enabled != setup_enabled_ || prepass_active != setup_prepass_active_) {
        setup_enabled_ = enabled;
        setup_prepass_active_ = prepass_active;
        ctx.graph.Invalidate();
    }
    enabled_ = enabled;
    prepass_active_ = prepass_active;
    if (settings != nullptr) {
        // The inspector range is advisory for a hand-edited scene; a zero radius would make
        // the shader's smoothstep degenerate, so clamp it here.
        radius_ = settings->ssao_radius > 0.01f ? settings->ssao_radius : 0.01f;
        intensity_ = settings->ssao_intensity;
    }

    device_ = &ctx.graph.GetDevice();
    LoadShader(ctx.engine);
}

void SsaoPass::Setup(RenderGraphBuilder& builder) {
    if (half_.width == 0 || half_.height == 0)
        return;

    // A disabled SSAO only clears its target white. Reading the G-buffer then would order
    // this pass after whatever wrote the depth — with no prepass that is `Opaque`, which reads
    // the blurred AO, so the graph would have a cycle. The flag flips rarely, and `Collect`
    // invalidates the graph once so the access list matches.
    if (enabled_ && prepass_active_) {
        normal_ = builder.Read(RGTag_v<"SceneNormal">, RGUsageHint::ShaderRead);
        // The taps compare against the same DepthPrepass output the depth test already uses.
        // The graph turns the attachment into a sampled depth image; the producer is still the
        // prepass, because `Opaque` declares the depth as attachment-read when a prepass runs.
        depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);
    }

    RGTextureDesc desc{.width = half_.width,
                       .height = half_.height,
                       .layers = 1,
                       .mips = 1,
                       .format = kRawFormat,
                       .usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "SsaoRaw"};
    ao_ = builder.Write(builder.CreateTexture("SsaoRaw", desc), RGUsageHint::StorageWrite);
    builder.Export(RGTag_v<"SsaoRaw">, ao_);
}

void SsaoPass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& desc = ctx.GetTextureDesc(ao_);
    if (desc.width == 0 || desc.height == 0)
        return;

    Shader* shader = shader_.Get();
    const auto* camera = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    const bool can_draw = enabled_ && prepass_active_ && shader != nullptr && device_ != nullptr && camera != nullptr &&
                          motion != nullptr && camera->proj.m[0].x != 0.0f && EnsurePointSampler(*device_);

    if (!can_draw) {
        // White means "no occlusion". This is also the disabled path: the blur and the
        // material then run on a defined, unoccluded AO image instead of a stale one. The
        // graph already put the image into GENERAL for the storage write.
        VkClearColorValue clear{};
        clear.float32[0] = 1.0f;
        VkImageSubresourceRange range{};
        range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        range.baseMipLevel = 0;
        range.levelCount = 1;
        range.baseArrayLayer = 0;
        range.layerCount = 1;
        vkCmdClearColorImage(ctx.cmd_buffer, ctx.GetTexture(ao_), VK_IMAGE_LAYOUT_GENERAL, &clear, 1, &range);
        return;
    }

    SsaoParamsGPU params{};
    params.proj = motion->jittered_proj;
    params.view = camera->view;
    params.target_size = das::float2(static_cast<float>(desc.width), static_cast<float>(desc.height));
    params.radius = radius_;
    params.intensity = intensity_;
    params.bias = kSsaoBias;
    params.power = kSsaoPower;
    TransientAllocation params_alloc = ctx.AllocateTransient(&params, sizeof(params), alignof(SsaoParamsGPU));

    BindComputeShader(ctx.cmd_buffer, *shader);

    VkDescriptorImageInfo normal_info{};
    normal_info.sampler = point_sampler_;
    normal_info.imageView = ctx.GetImageView(normal_);
    normal_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkDescriptorImageInfo depth_info{};
    depth_info.sampler = point_sampler_;
    depth_info.imageView = ctx.GetImageView(depth_);
    depth_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkDescriptorImageInfo ao_info{};
    ao_info.sampler = VK_NULL_HANDLE;
    ao_info.imageView = ctx.GetImageView(ao_);
    ao_info.imageLayout = VK_IMAGE_LAYOUT_GENERAL;

    VkWriteDescriptorSet writes[3] = {};
    writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[0].dstBinding = 0;
    writes[0].descriptorCount = 1;
    writes[0].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    writes[0].pImageInfo = &normal_info;
    writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[1].dstBinding = 1;
    writes[1].descriptorCount = 1;
    writes[1].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    writes[1].pImageInfo = &depth_info;
    writes[2].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[2].dstBinding = 2;
    writes[2].descriptorCount = 1;
    writes[2].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    writes[2].pImageInfo = &ao_info;
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_COMPUTE, shader->layout, 0, 3, writes);

    const SsaoPushConstants pc{.params = params_alloc.bda_address};
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(pc), &pc);

    vkCmdDispatch(ctx.cmd_buffer, (desc.width + 7) / 8, (desc.height + 7) / 8, 1);
}

bool SsaoPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "SSAO: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool SsaoPass::EnsurePointSampler(VulkanDevice& device) {
    return CreatePointSampler(device.GetDevice(), point_sampler_);
}

SsaoBlurPass::~SsaoBlurPass() {
    if (device_ != nullptr && point_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), point_sampler_, nullptr);
}

void SsaoBlurPass::Collect(CollectContext& ctx) {
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent != nullptr)
        half_ = HalfExtent(*extent);

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    enabled_ = settings == nullptr || settings->ssao;

    device_ = &ctx.graph.GetDevice();
    LoadShader(ctx.engine);
}

void SsaoBlurPass::Setup(RenderGraphBuilder& builder) {
    if (half_.width == 0 || half_.height == 0)
        return;

    raw_ = builder.Read(RGTag_v<"SsaoRaw">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{.width = half_.width,
                       .height = half_.height,
                       .layers = 1,
                       .mips = 1,
                       .format = kAoFormat,
                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "SceneAO"};
    ao_ = builder.Write(builder.CreateTexture("SceneAO", desc), RGUsageHint::ColorAttachment);
    builder.Export(RGTag_v<"SceneAO">, ao_);
}

void SsaoBlurPass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& desc = ctx.GetTextureDesc(ao_);
    if (desc.width == 0 || desc.height == 0)
        return;

    RGColorAttachment attachment{};
    attachment.handle = ao_;
    attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    attachment.clear_value.color = {{1.0f, 1.0f, 1.0f, 1.0f}};

    ctx.BeginRendering({&attachment, 1}, nullptr, VkRect2D{{0, 0}, {desc.width, desc.height}});

    Shader* shader = shader_.Get();
    if (enabled_ && shader != nullptr && device_ != nullptr && EnsurePointSampler(*device_)) {
        BindFullscreenShader(ctx.cmd_buffer, *shader, {desc.width, desc.height});

        VkDescriptorImageInfo info{};
        info.sampler = point_sampler_;
        info.imageView = ctx.GetImageView(raw_);
        info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

        VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
        write.dstBinding = 0;
        write.descriptorCount = 1;
        write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        write.pImageInfo = &info;
        vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 1, &write);

        BlurPushConstants pc{.target_width = static_cast<float>(desc.width),
                             .target_height = static_cast<float>(desc.height),
                             .depth_threshold = kSsaoBlurDepthThreshold};
        vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                           sizeof(pc), &pc);

        vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    }

    ctx.EndRendering();
}

bool SsaoBlurPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "SSAO blur: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool SsaoBlurPass::EnsurePointSampler(VulkanDevice& device) {
    return CreatePointSampler(device.GetDevice(), point_sampler_);
}

}  // namespace tryengine::graphics
