#include "engine/graphics/CloudPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/DeferredGpuDelete.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/UpscalePass.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

// Mirror of CloudCamera in Cloud.slang: the matrices that reconstruct the ray, project the
// first cloud back to the camera for the history, and the position that anchors the slab.
struct alignas(16) CloudCameraGPU {
    das::float4x4 view;
    das::float4x4 view_inverse;
    das::float4x4 proj_inverse;
    das::float4x4 view_proj;
    das::float4x4 prev_view_proj;
    das::float3 position;
    float _pad = 0.0f;
};

static_assert(sizeof(CloudCameraGPU) == 336, "CloudCameraGPU must match CloudCamera in Cloud.slang");

// Mirror of CloudPushConstants in Cloud.slang.
struct CloudPushConstants {
    VkDeviceAddress camera;
    VkDeviceAddress sun;
    VkDeviceAddress sky;
    float screen_width;
    float screen_height;
    float frame_index;
    float history_valid;
};

static_assert(sizeof(CloudPushConstants) == 40, "CloudPushConstants must match Cloud.slang");

//! Половина разрешения рендера, округлённая вверх. Целевая картинка облаков — низкочастотная
//! среда, а накопление истории сглаживает шаг марша, поэтому половины разрешения достаточно.
VkExtent2D CloudExtent(VkExtent2D render) {
    return {(render.width + 1u) / 2u, (render.height + 1u) / 2u};
}

}  // namespace

CloudPass::~CloudPass() {
    DestroyTargets();
}

void CloudPass::Collect(CollectContext& ctx) {
    device_ = &ctx.graph.GetDevice();
    // `ctx.frame_index` is the ring-buffer slot, not a monotonic frame number. The temporal
    // jitter needs a continuously advancing sequence; reusing the slot would alternate between
    // one or two fixed dither patterns and leave that pattern visible after accumulation.
    ++frame_index_;

    if (const auto* camera = ctx.cpu_bb.GetAs<CameraData>(RGTag_v<"Camera">)) {
        if (has_last_camera_position_) {
            const float dx = camera->position.x - last_camera_position_.x;
            const float dy = camera->position.y - last_camera_position_.y;
            const float dz = camera->position.z - last_camera_position_.z;
            if (dx * dx + dy * dy + dz * dz > 100.0f * 100.0f)
                history_valid_ = false;
        }
        last_camera_position_ = camera->position;
        has_last_camera_position_ = true;
    }

    sun_ = CollectDirectionalLight(ctx.engine);
    sky_ = SkySettings{};
    if (const auto* settings = ctx.engine.TryGet<RenderSettings>())
        sky_ = settings->sky;

    if (const auto* render = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
        render != nullptr && render->width > 0 && render->height > 0) {
        EnsureTargets(*device_, CloudExtent(*render));
    }

    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kCloudShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Clouds: shader {} is not registered", kCloudShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void CloudPass::Setup(RenderGraphBuilder& builder) {
    const auto* extent = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent == nullptr || extent->width == 0 || extent->height == 0)
        return;

    const VkExtent2D cloud_extent = CloudExtent(*extent);
    RGTextureDesc color_desc{.width = cloud_extent.width,
                             .height = cloud_extent.height,
                             .layers = 1,
                             .mips = 1,
                             .format = VK_FORMAT_R16G16B16A16_SFLOAT,
                             .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                             .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                             .debug_name = "CloudTexture"};
    cloud_ = builder.Write(builder.CreateTexture("CloudTexture", color_desc), RGUsageHint::TransferDst);
    builder.Export(RGTag_v<"CloudTexture">, cloud_);

    RGTextureDesc depth_desc{.width = cloud_extent.width,
                             .height = cloud_extent.height,
                             .layers = 1,
                             .mips = 1,
                             .format = VK_FORMAT_R32_SFLOAT,
                             .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                             .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                             .debug_name = "CloudDepth"};
    depth_ = builder.Write(builder.CreateTexture("CloudDepth", depth_desc), RGUsageHint::TransferDst);
    builder.Export(RGTag_v<"CloudDepth">, depth_);
}

void CloudPass::Execute(RGExecuteContext& ctx) {
    if (!cloud_.IsValid() || !depth_.IsValid())
        return;

    Shader* shader = shader_.Get();
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    if (shader == nullptr || camera_cpu == nullptr || motion == nullptr || camera_cpu->proj.m[0].x == 0.0f ||
        history_extent_.width == 0 || history_color_[0].image == VK_NULL_HANDLE ||
        history_color_[1].image == VK_NULL_HANDLE || depth_target_.image == VK_NULL_HANDLE ||
        linear_sampler_ == VK_NULL_HANDLE) {
        // The graph still expects a written target: transmittance 1 is a clear sky, and the
        // far sentinel lets every scene object through. This also covers the frames while the
        // shader asset is still loading.
        ClearGraphTargets(ctx);
        history_valid_ = false;
        return;
    }

    const RGTextureDesc& desc = ctx.GetTextureDesc(cloud_);
    if (desc.width == 0 || desc.height == 0)
        return;

    Target& source = history_color_[history_index_];
    Target& target = history_color_[history_index_ ^ 1u];

    TransitionTarget(ctx.cmd_buffer, source, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                     VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    TransitionTarget(ctx.cmd_buffer, target, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    TransitionTarget(ctx.cmd_buffer, depth_target_, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

    CloudCameraGPU camera{};
    camera.view = camera_cpu->view;
    camera.view_inverse = das::float4x4_inverse(camera_cpu->view);
    camera.proj_inverse = das::float4x4_inverse(motion->jittered_proj);
    camera.view_proj = motion->view_proj;
    camera.prev_view_proj = motion->prev_view_proj;
    camera.position = camera_cpu->position;

    const VkExtent2D render_area_extent{desc.width, desc.height};
    VkRenderingAttachmentInfo attachments[2]{};
    attachments[0].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[0].imageView = target.view;
    attachments[0].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    attachments[0].loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[0].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    attachments[1].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[1].imageView = depth_target_.view;
    attachments[1].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    attachments[1].loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[1].storeOp = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingInfo rendering_info{VK_STRUCTURE_TYPE_RENDERING_INFO};
    rendering_info.renderArea = {{0, 0}, render_area_extent};
    rendering_info.layerCount = 1;
    rendering_info.colorAttachmentCount = 2;
    rendering_info.pColorAttachments = attachments;
    vkCmdBeginRendering(ctx.cmd_buffer, &rendering_info);

    SetViewportScissor(ctx.cmd_buffer, render_area_extent);
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE,
                                      .depth_test = false,
                                      .depth_write = false,
                                      .color_attachments = 2});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera, sizeof(camera), alignof(CloudCameraGPU));
    TransientAllocation sun_alloc = ctx.AllocateTransient(&sun_, sizeof(sun_), alignof(DirectionalLightGPU));
    TransientAllocation sky_alloc = ctx.AllocateTransient(&sky_, sizeof(sky_), alignof(SkySettings));

    VkDescriptorImageInfo history_info{};
    history_info.sampler = linear_sampler_;
    history_info.imageView = source.view;
    history_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    VkWriteDescriptorSet history_write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
    history_write.dstBinding = 0;
    history_write.descriptorCount = 1;
    history_write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    history_write.pImageInfo = &history_info;
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 1, &history_write);

    CloudPushConstants pc{.camera = camera_alloc.bda_address,
                          .sun = sun_alloc.bda_address,
                          .sky = sky_alloc.bda_address,
                          .screen_width = static_cast<float>(render_area_extent.width),
                          .screen_height = static_cast<float>(render_area_extent.height),
                          .frame_index = static_cast<float>(frame_index_),
                          .history_valid = history_valid_ ? 1.0f : 0.0f};
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(CloudPushConstants), &pc);
    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    ctx.EndRendering();

    // The graph targets are copy destinations; the pass owns the images it actually renders
    // into, so it can read yesterday's history while writing today's.
    TransitionTarget(ctx.cmd_buffer, target, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                     VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);
    TransitionTarget(ctx.cmd_buffer, depth_target_, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                     VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);

    VkImageCopy2 region{};
    region.sType = VK_STRUCTURE_TYPE_IMAGE_COPY_2;
    region.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.srcSubresource.layerCount = 1;
    region.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.dstSubresource.layerCount = 1;
    region.extent = {desc.width, desc.height, 1};

    VkCopyImageInfo2 copy{VK_STRUCTURE_TYPE_COPY_IMAGE_INFO_2};
    copy.srcImageLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    copy.dstImageLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    copy.regionCount = 1;
    copy.pRegions = &region;

    copy.srcImage = target.image;
    copy.dstImage = ctx.GetTexture(cloud_);
    vkCmdCopyImage2(ctx.cmd_buffer, &copy);
    copy.srcImage = depth_target_.image;
    copy.dstImage = ctx.GetTexture(depth_);
    vkCmdCopyImage2(ctx.cmd_buffer, &copy);

    history_index_ ^= 1u;
    history_valid_ = true;
}

void CloudPass::ClearGraphTargets(RGExecuteContext& ctx) const {
    VkImageSubresourceRange range{};
    range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    range.baseMipLevel = 0;
    range.levelCount = 1;
    range.baseArrayLayer = 0;
    range.layerCount = 1;

    VkClearColorValue color{};
    color.float32[0] = 0.0f;
    color.float32[1] = 0.0f;
    color.float32[2] = 0.0f;
    color.float32[3] = 1.0f;
    vkCmdClearColorImage(ctx.cmd_buffer, ctx.GetTexture(cloud_), VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &color, 1,
                         &range);

    VkClearColorValue depth{};
    depth.float32[0] = 1.0e9f;
    vkCmdClearColorImage(ctx.cmd_buffer, ctx.GetTexture(depth_), VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &depth, 1,
                         &range);
}

bool CloudPass::CreateTarget(VulkanDevice& device, VkExtent2D extent, VkFormat format, VkImageUsageFlags usage,
                             Target& target) {
    VkImageCreateInfo image_info{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    image_info.imageType = VK_IMAGE_TYPE_2D;
    image_info.format = format;
    image_info.extent = {extent.width, extent.height, 1};
    image_info.mipLevels = 1;
    image_info.arrayLayers = 1;
    image_info.samples = VK_SAMPLE_COUNT_1_BIT;
    image_info.tiling = VK_IMAGE_TILING_OPTIMAL;
    image_info.usage = usage;
    image_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    image_info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    VmaAllocationCreateInfo allocation_info{};
    allocation_info.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;
    if (vmaCreateImage(device.GetAllocator(), &image_info, &allocation_info, &target.image, &target.allocation,
                       nullptr) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Clouds: failed to allocate the {}x{} history image", extent.width,
                 extent.height);
        target = {};
        return false;
    }

    VkImageViewCreateInfo view_info{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    view_info.image = target.image;
    view_info.viewType = VK_IMAGE_VIEW_TYPE_2D;
    view_info.format = format;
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

bool CloudPass::EnsureTargets(VulkanDevice& device, VkExtent2D extent) {
    if (history_extent_.width == extent.width && history_extent_.height == extent.height &&
        history_color_[0].image != VK_NULL_HANDLE && history_color_[1].image != VK_NULL_HANDLE &&
        depth_target_.image != VK_NULL_HANDLE) {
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
            LogError(LogCategory::Graphics, "Clouds: failed to create the linear sampler");
            return false;
        }
    }

    constexpr VkImageUsageFlags kColorUsage =
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    constexpr VkImageUsageFlags kDepthUsage =
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;

    bool ok = CreateTarget(device, extent, VK_FORMAT_R16G16B16A16_SFLOAT, kColorUsage, history_color_[0]) &&
              CreateTarget(device, extent, VK_FORMAT_R16G16B16A16_SFLOAT, kColorUsage, history_color_[1]) &&
              CreateTarget(device, extent, VK_FORMAT_R32_SFLOAT, kDepthUsage, depth_target_);
    if (!ok) {
        DestroyTargets();
        return false;
    }

    history_extent_ = extent;
    history_index_ = 0;
    history_valid_ = false;
    return true;
}

void CloudPass::RetireTargets() {
    if (device_ != nullptr) {
        for (Target* target : {&history_color_[0], &history_color_[1], &depth_target_}) {
            DeferredGpuDelete::Instance().RetireTexture(device_->GetDevice(), device_->GetAllocator(), target->image,
                                                        target->view, target->allocation);
            *target = {};
        }
    }
    history_extent_ = {};
    history_index_ = 0;
    history_valid_ = false;
}

void CloudPass::DestroyTargets() {
    if (device_ != nullptr) {
        const VkDevice device = device_->GetDevice();
        for (Target* target : {&history_color_[0], &history_color_[1], &depth_target_}) {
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
    }
    history_extent_ = {};
    history_index_ = 0;
    history_valid_ = false;
}

void CloudPass::TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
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
