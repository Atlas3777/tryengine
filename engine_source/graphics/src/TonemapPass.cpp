#include "engine/graphics/TonemapPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/DeferredGpuDelete.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/PackedColor.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! Mirror of TonemapCamera in Tonemap.slang. The matrix is a BDA pointer for the same reason
//! the sky pass uses one: push-constant matrix layout is not the natural row-major layout of
//! `das::float4x4`, and a direction projected with the transposed matrix lands off-screen.
struct alignas(16) TonemapCameraGPU {
    das::float4x4 view;
    das::float4x4 proj;
    das::float4x4 view_inverse;
    das::float4x4 proj_inverse;
    das::float4x4 prev_view_proj;
    das::float2 prev_jitter;
    das::float2 _pad;
};

static_assert(sizeof(TonemapCameraGPU) == 336, "TonemapCameraGPU must match TonemapCamera in Tonemap.slang");

//! Mirror of TonemapSun in Tonemap.slang.
struct alignas(16) TonemapSunGPU {
    das::float4 direction;  // xyz toward the light, w = 1 when a sun exists
    das::float4 radiance;   // linear colour * intensity
};

//! Mirror of TonemapPushConstants in Tonemap.slang: eight scalars and two BDA pointers.
struct TonemapPushConstants {
    float exposure;
    float bloom;
    float afterimage;
    float lens_flare;
    float volumetric_light;
    float screen_width;
    float screen_height;
    float history_valid;
    VkDeviceAddress camera;
    VkDeviceAddress sun;
};

static_assert(sizeof(TonemapPushConstants) == 48, "TonemapPushConstants must match Tonemap.slang");
static_assert(offsetof(TonemapPushConstants, camera) == 32);
static_assert(offsetof(TonemapPushConstants, sun) == 40);

constexpr VkFormat kHistoryFormat = VK_FORMAT_R16G16B16A16_SFLOAT;

float ClampSetting(const float value, const float lo, const float hi, const float fallback) {
    if (value != value)
        return fallback;
    return value < lo ? lo : (value > hi ? hi : value);
}

}  // namespace

TonemapPass::~TonemapPass() {
    DestroyTargets();
}

void TonemapPass::Collect(CollectContext& ctx) {
    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    // Ноль или отрицательное значение сделало бы кадр чёрным независимо от сцены.
    const float authored = settings != nullptr ? settings->exposure : 1.0f;
    exposure_ = ClampSetting(authored, 0.05f, 16.0f, 1.0f);
    bloom_enabled_ = settings == nullptr || settings->bloom;
    afterimage_ = settings != nullptr ? ClampSetting(settings->afterimage, 0.0f, 0.95f, 0.85f) : 0.85f;
    lens_flare_ = settings != nullptr ? ClampSetting(settings->lens_flare, 0.0f, 3.0f, 1.0f) : 1.0f;
    volumetric_light_ = settings != nullptr ? ClampSetting(settings->volumetric_light, 0.0f, 3.0f, 1.0f) : 1.0f;

    // TAA идёт до тонмаппинга и оставляет вместо сцены HDR-разрешение. Флаг кладёт `TaaPass`
    // в том же scope; порядок `AddNode` — контракт, а без пасса флаг отсутствует и сцена
    // читается напрямую.
    const auto* taa = ctx.cpu_bb.GetAs<bool>(RGTag_v<"TaaResolved">);
    taa_input_ = taa != nullptr && *taa;
    if (taa_input_ != was_taa_input_) {
        was_taa_input_ = taa_input_;
        history_valid_ = false;
    }
    if (afterimage_ <= 0.0f)
        history_valid_ = false;

    // Устройство живёт в графе: `VulkanDevice` — не система движка, и в реестре его нет.
    device_ = &ctx.graph.GetDevice();
    sun_ = CollectDirectionalLight(ctx.engine);

    // Размер истории меняется вместе с viewport'ом, поэтому проверять его нужно каждый кадр,
    // а не один раз при загрузке шейдера. Редактор на старте отдаёт 1x1, пока скрипты не
    // компилируются, а потом — реальный размер; старые таргеты оставили бы тонмаппинг
    // рисующим лишь угол кадра, а остальное (с LOAD у сетки) копило бы прошлые кадры.
    if (const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
        extent != nullptr && !EnsureTargets(*device_, *extent)) {
        return;
    }

    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kTonemapShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Tonemap: shader {} is not registered", kTonemapShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void TonemapPass::Setup(RenderGraphBuilder& builder) {
    const auto* extent = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent == nullptr || extent->width == 0 || extent->height == 0)
        return;

    // Вход — сцена в разрешении рендера: тональная компрессия идёт до апскейла, иначе
    // апскейлер получил бы линейную картинку с пересветами, то есть не то, на чём обучен.
    // С включённым TAA это уже разрешённый кадр, но всё ещё HDR: кривая применяется после
    // временного блендинга, а не до него.
    if (taa_input_)
        color_ = builder.Read(RGTag_v<"TaaColor">, RGUsageHint::ShaderRead);
    else
        color_ = builder.Read(RGTag_v<"SceneColor">, RGUsageHint::ShaderRead);

    // The glow of this frame, already in exposed units and with its own intensity applied.
    // `BloomPass` runs before this pass in every scope; its target is a quarter of the frame.
    bloom_ = builder.Read(RGTag_v<"BloomTexture">, RGUsageHint::ShaderRead);
    // Depth tells the lens flare and the sun shafts where the sky ends. The sky pass only reads
    // the depth attachment, so sampling it here does not insert a write dependency.
    depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{
        .width = extent->width,
        .height = extent->height,
        .layers = 1,
        .mips = 1,
        .format = VK_FORMAT_R8G8B8A8_UNORM,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
        .debug_name = "DisplayColor"};
    display_ = builder.Write(builder.CreateTexture("DisplayColor", desc), RGUsageHint::ColorAttachment);
    builder.Export(RGTag_v<"DisplayColor">, display_);
}

void TonemapPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!shader || device_ == nullptr || history_extent_.width == 0)
        return;

    const VkImageView source = ctx.GetImageView(color_);
    const VkImageView bloom = ctx.GetImageView(bloom_);
    const VkImageView depth = ctx.GetImageView(depth_);
    const VkImageView display = ctx.GetImageView(display_);
    if (source == VK_NULL_HANDLE || bloom == VK_NULL_HANDLE || depth == VK_NULL_HANDLE || display == VK_NULL_HANDLE)
        return;

    // Previous frame is read; this frame is written. The pair alternates like TAA's history,
    // but carries exposed colour rather than radiance: the afterimage is a display effect with
    // bright highlights already compressed by the exposure.
    Target& source_history = history_[history_index_];
    Target& target_history = history_[history_index_ ^ 1u];
    TransitionTarget(ctx.cmd_buffer, source_history, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                     VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    TransitionTarget(ctx.cmd_buffer, target_history, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

    VkDescriptorImageInfo image_infos[4]{};
    image_infos[0].sampler = linear_sampler_;
    image_infos[0].imageView = source;
    image_infos[0].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[1].sampler = linear_sampler_;
    image_infos[1].imageView = bloom;
    image_infos[1].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[2].sampler = point_sampler_;
    image_infos[2].imageView = depth;
    image_infos[2].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[3].sampler = linear_sampler_;
    image_infos[3].imageView = source_history.view;
    image_infos[3].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkRenderingAttachmentInfo attachments[2]{};
    attachments[0].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[0].imageView = display;
    attachments[0].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    attachments[0].loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[0].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    attachments[1].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[1].imageView = target_history.view;
    attachments[1].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    attachments[1].loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[1].storeOp = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingInfo rendering_info{VK_STRUCTURE_TYPE_RENDERING_INFO};
    rendering_info.renderArea = {{0, 0}, history_extent_};
    rendering_info.layerCount = 1;
    rendering_info.colorAttachmentCount = 2;
    rendering_info.pColorAttachments = attachments;
    vkCmdBeginRendering(ctx.cmd_buffer, &rendering_info);

    SetViewportScissor(ctx.cmd_buffer, history_extent_);
    ApplyRasterState(
        ctx.cmd_buffer,
        {.cull_mode = VK_CULL_MODE_NONE, .depth_test = false, .depth_write = false, .color_attachments = 2});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    VkWriteDescriptorSet writes[4]{};
    for (uint32_t i = 0; i < 4; ++i) {
        writes[i].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[i].dstBinding = i;
        writes[i].descriptorCount = 1;
        writes[i].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        writes[i].pImageInfo = &image_infos[i];
    }
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 4, writes);

    TonemapPushConstants pc{};
    pc.exposure = exposure_;
    pc.bloom = bloom_enabled_ ? 1.0f : 0.0f;
    pc.afterimage = afterimage_;
    pc.lens_flare = lens_flare_;
    pc.volumetric_light = volumetric_light_;
    pc.screen_width = static_cast<float>(history_extent_.width);
    pc.screen_height = static_cast<float>(history_extent_.height);
    TonemapCameraGPU camera{};
    bool can_reproject = false;
    if (const auto* camera_data = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
        camera_data != nullptr && camera_data->proj.m[0].x != 0.0f) {
        camera.view = camera_data->view;
        camera.proj = camera_data->proj;
        camera.view_inverse = das::float4x4_inverse(camera_data->view);
        if (const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">)) {
            camera.proj_inverse = das::float4x4_inverse(motion->jittered_proj);
            camera.prev_view_proj = motion->prev_view_proj;
            camera.prev_jitter = das::float2(motion->prev_jitter_x, motion->prev_jitter_y);
        } else {
            camera.proj_inverse = das::float4x4_inverse(camera_data->proj);
            camera.prev_view_proj = das::float4x4_mul(camera_data->proj, camera_data->view);
        }
        can_reproject = true;
    }
    pc.history_valid = history_valid_ && afterimage_ > 0.0f && can_reproject ? 1.0f : 0.0f;
    TonemapSunGPU sun{};
    if (sun_.direction.w > 0.5f) {
        sun.direction = das::float4(sun_.direction.x, sun_.direction.y, sun_.direction.z, 1.0f);
        const auto radiance = UnpackColorSrgb(sun_.color);
        sun.radiance =
            das::float4(radiance[0] * sun_.intensity, radiance[1] * sun_.intensity, radiance[2] * sun_.intensity, 1.0f);
    } else {
        sun.direction = das::float4(0.0f, 0.0f, -1.0f, 0.0f);
        sun.radiance = das::float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera, sizeof(camera), alignof(TonemapCameraGPU));
    TransientAllocation sun_alloc = ctx.AllocateTransient(&sun, sizeof(sun), alignof(TonemapSunGPU));
    pc.camera = camera_alloc.bda_address;
    pc.sun = sun_alloc.bda_address;

    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(TonemapPushConstants), &pc);

    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    ctx.EndRendering();

    history_index_ ^= 1u;
    history_valid_ = true;
}

bool TonemapPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kTonemapShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Tonemap: shader {} is not registered", kTonemapShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool TonemapPass::CreateTarget(VulkanDevice& device, VkExtent2D extent, Target& target) {
    VkImageCreateInfo image_info{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    image_info.imageType = VK_IMAGE_TYPE_2D;
    image_info.format = kHistoryFormat;
    image_info.extent = {extent.width, extent.height, 1};
    image_info.mipLevels = 1;
    image_info.arrayLayers = 1;
    image_info.samples = VK_SAMPLE_COUNT_1_BIT;
    image_info.tiling = VK_IMAGE_TILING_OPTIMAL;
    image_info.usage =
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    image_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    image_info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    VmaAllocationCreateInfo allocation_info{};
    allocation_info.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    if (vmaCreateImage(device.GetAllocator(), &image_info, &allocation_info, &target.image, &target.allocation,
                       nullptr) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Tonemap: failed to allocate the {}x{} afterimage", extent.width,
                 extent.height);
        target = {};
        return false;
    }

    VkImageViewCreateInfo view_info{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    view_info.image = target.image;
    view_info.viewType = VK_IMAGE_VIEW_TYPE_2D;
    view_info.format = kHistoryFormat;
    view_info.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    view_info.subresourceRange.baseMipLevel = 0;
    view_info.subresourceRange.levelCount = 1;
    view_info.subresourceRange.baseArrayLayer = 0;
    view_info.subresourceRange.layerCount = 1;

    if (vkCreateImageView(device.GetDevice(), &view_info, nullptr, &target.view) != VK_SUCCESS) {
        vmaDestroyImage(device.GetAllocator(), target.image, target.allocation);
        target = {};
        return false;
    }

    target.layout = VK_IMAGE_LAYOUT_UNDEFINED;
    return true;
}

bool TonemapPass::EnsureTargets(VulkanDevice& device, VkExtent2D extent) {
    if (history_extent_.width == extent.width && history_extent_.height == extent.height &&
        history_[0].image != VK_NULL_HANDLE && history_[1].image != VK_NULL_HANDLE) {
        return true;
    }

    RetireTargets();

    if (linear_sampler_ == VK_NULL_HANDLE) {
        VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        info.magFilter = VK_FILTER_LINEAR;
        info.minFilter = VK_FILTER_LINEAR;
        info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.maxLod = 0.0f;
        if (vkCreateSampler(device.GetDevice(), &info, nullptr, &linear_sampler_) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "Tonemap: failed to create the linear sampler");
            return false;
        }
    }
    if (point_sampler_ == VK_NULL_HANDLE) {
        VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        info.magFilter = VK_FILTER_NEAREST;
        info.minFilter = VK_FILTER_NEAREST;
        info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.maxLod = 0.0f;
        if (vkCreateSampler(device.GetDevice(), &info, nullptr, &point_sampler_) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "Tonemap: failed to create the point sampler");
            return false;
        }
    }

    if (!CreateTarget(device, extent, history_[0]) || !CreateTarget(device, extent, history_[1])) {
        DestroyTargets();
        return false;
    }

    history_index_ = 0;
    history_valid_ = false;
    history_extent_ = extent;
    return true;
}

void TonemapPass::RetireTargets() {
    if (device_ != nullptr) {
        for (Target* target : {&history_[0], &history_[1]}) {
            DeferredGpuDelete::Instance().RetireTexture(device_->GetDevice(), device_->GetAllocator(), target->image,
                                                        target->view, target->allocation);
            *target = {};
        }
    }
    history_valid_ = false;
    history_index_ = 0;
    history_extent_ = {};
}

void TonemapPass::DestroyTargets() {
    if (device_ != nullptr) {
        const VkDevice device = device_->GetDevice();
        for (Target* target : {&history_[0], &history_[1]}) {
            if (target->view != VK_NULL_HANDLE)
                vkDestroyImageView(device, target->view, nullptr);
            if (target->image != VK_NULL_HANDLE)
                vmaDestroyImage(device_->GetAllocator(), target->image, target->allocation);
            *target = {};
        }
        if (linear_sampler_ != VK_NULL_HANDLE) {
            vkDestroySampler(device, linear_sampler_, nullptr);
            linear_sampler_ = VK_NULL_HANDLE;
        }
        if (point_sampler_ != VK_NULL_HANDLE) {
            vkDestroySampler(device, point_sampler_, nullptr);
            point_sampler_ = VK_NULL_HANDLE;
        }
    }
    history_valid_ = false;
    history_index_ = 0;
    history_extent_ = {};
}

void TonemapPass::TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
                                   VkPipelineStageFlags2 dst_stage, VkAccessFlags2 dst_access) {
    if (target.image == VK_NULL_HANDLE || target.layout == new_layout)
        return;

    const bool undefined = target.layout == VK_IMAGE_LAYOUT_UNDEFINED;
    VkImageMemoryBarrier2 barrier{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2};
    barrier.srcStageMask = undefined ? VK_PIPELINE_STAGE_2_TOP_OF_PIPE_BIT : VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
    barrier.srcAccessMask = undefined ? 0 : (VK_ACCESS_2_MEMORY_READ_BIT | VK_ACCESS_2_MEMORY_WRITE_BIT);
    barrier.dstStageMask = dst_stage;
    barrier.dstAccessMask = dst_access;
    barrier.oldLayout = target.layout;
    barrier.newLayout = new_layout;
    barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    barrier.image = target.image;
    barrier.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    barrier.subresourceRange.baseMipLevel = 0;
    barrier.subresourceRange.levelCount = 1;
    barrier.subresourceRange.baseArrayLayer = 0;
    barrier.subresourceRange.layerCount = 1;

    VkDependencyInfo dependency{VK_STRUCTURE_TYPE_DEPENDENCY_INFO};
    dependency.imageMemoryBarrierCount = 1;
    dependency.pImageMemoryBarriers = &barrier;
    vkCmdPipelineBarrier2(cmd, &dependency);
    target.layout = new_layout;
}

}  // namespace tryengine::graphics
