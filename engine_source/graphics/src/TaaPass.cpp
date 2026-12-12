#include "engine/graphics/TaaPass.hpp"

#include "engine/core/Log.hpp"
#include "engine/graphics/DeferredGpuDelete.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! Mirror of TaaPushConstants in Taa.slang. All members are 4-byte scalars, so the std430
//! offsets are the same numbers on both sides without a padding guess.
struct TaaPushConstants {
    float render_width;
    float render_height;
    float jitter_x;
    float jitter_y;
    float prev_jitter_x;
    float prev_jitter_y;
    float depth_m22;
    float depth_m32;
    float alpha;
    uint32_t history_valid;
    uint32_t _pad0 = 0;
    uint32_t _pad1 = 0;
};

static_assert(sizeof(TaaPushConstants) == 48, "TaaPushConstants must match Taa.slang");

//! Доля нового кадра в истории. 0.1 — окно примерно в десять кадров: джиттер успевает
//! покрыть пиксель, а движущийся объект не тянет за собой длинный хвост.
constexpr float kBlend = 0.1f;

//! Форматы истории. Цвет — HDR: resolve идёт до тонмаппинга, и пересветы должны пережить
//! блендинг. Глубина — линейная, чтобы тест на дисокклюзию не зависел от нелинейности NDC.
constexpr VkFormat kColorFormat = VK_FORMAT_R16G16B16A16_SFLOAT;
constexpr VkFormat kDepthFormat = VK_FORMAT_R32_SFLOAT;

}  // namespace

TaaPass::~TaaPass() {
    DestroyTargets();
}

void TaaPass::Collect(CollectContext& ctx) {
    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    device_ = &ctx.graph.GetDevice();

    bool desired = settings != nullptr && settings->upscaler == Upscaler::Taa;
    if (desired) {
        const auto* render = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
        const auto* target = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
        // TAA нативный по определению: если рендер меньше цели, это уже не сглаживание, а
        // апскейл, которого этот проход не делает.
        if (render == nullptr || target == nullptr || render->width == 0 || render->height == 0 ||
            render->width != target->width || render->height != target->height) {
            desired = false;
        } else if (!LoadShader(ctx.engine) || !shader_.IsReady() || !EnsureTargets(*device_, *render)) {
            desired = false;
        }
    }

    // Граф собран под прошлое решение, а смена режима или готовности шейдера меняет его
    // форму: при выключенном TAA `TaaColor` не экспортируется, и тонмаппинг читает
    // `SceneColor`.
    if (desired != enabled_) {
        enabled_ = desired;
        ctx.graph.Invalidate();
    }
    const bool shader_ready = shader_.IsReady();
    if (shader_ready != shader_ready_) {
        shader_ready_ = shader_ready;
        ctx.graph.Invalidate();
    }

    if (!enabled_ || !was_enabled_)
        history_valid_ = false;
    was_enabled_ = enabled_;

    // Тонмаппинг идёт после этого пасса и должен знать, какой таргет читать. Флаг кладётся
    // в скоуп-борду каждый кадр, поэтому порядок `AddNode` и есть контракт.
    ctx.cpu_bb.Put(RGTag_v<"TaaResolved">, enabled_);
}

void TaaPass::Setup(RenderGraphBuilder& builder) {
    if (!enabled_)
        return;

    const auto* extent = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent == nullptr || extent->width == 0 || extent->height == 0)
        return;

    scene_color_ = builder.Read(RGTag_v<"SceneColor">, RGUsageHint::ShaderRead);
    scene_depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);
    scene_motion_ = builder.Read(RGTag_v<"SceneMotion">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{.width = extent->width,
                       .height = extent->height,
                       .layers = 1,
                       .mips = 1,
                       .format = kColorFormat,
                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                                VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "TaaColor"};
    // Разрешение пишется в свою историю и копируется сюда; тонмаппинг читает этот тег.
    taa_color_ = builder.Write(builder.CreateTexture("TaaColor", desc), RGUsageHint::TransferDst);
    builder.Export(RGTag_v<"TaaColor">, taa_color_);
}

void TaaPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!enabled_ || shader == nullptr || device_ == nullptr || history_extent_.width == 0)
        return;

    const VkImage destination = ctx.GetTexture(taa_color_);
    if (destination == VK_NULL_HANDLE)
        return;

    Target& source_color = history_color_[history_index_];
    Target& target_color = history_color_[history_index_ ^ 1u];
    Target& source_depth = history_depth_[history_index_];
    Target& target_depth = history_depth_[history_index_ ^ 1u];

    TransitionTarget(ctx.cmd_buffer, source_color, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                     VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    TransitionTarget(ctx.cmd_buffer, source_depth, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                     VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
    TransitionTarget(ctx.cmd_buffer, target_color, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
    TransitionTarget(ctx.cmd_buffer, target_depth, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                     VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);

    // Входы читает граф, историю — сам пасс. Пуш-дескриптор set 0 не требует выделения и
    // поэтому пинг-понг истории не оставляет за собой мусора в пулах.
    VkDescriptorImageInfo image_infos[5]{};
    image_infos[0].sampler = linear_sampler_;
    image_infos[0].imageView = ctx.GetImageView(scene_color_);
    image_infos[0].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[1].sampler = point_sampler_;
    image_infos[1].imageView = ctx.GetImageView(scene_depth_);
    image_infos[1].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[2].sampler = point_sampler_;
    image_infos[2].imageView = ctx.GetImageView(scene_motion_);
    image_infos[2].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[3].sampler = linear_sampler_;
    image_infos[3].imageView = source_color.view;
    image_infos[3].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[4].sampler = point_sampler_;
    image_infos[4].imageView = source_depth.view;
    image_infos[4].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkRenderingAttachmentInfo attachments[2]{};
    attachments[0].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[0].imageView = target_color.view;
    attachments[0].imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    attachments[0].loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachments[0].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    attachments[1].sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    attachments[1].imageView = target_depth.view;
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

    VkWriteDescriptorSet writes[5]{};
    for (uint32_t i = 0; i < 5; ++i) {
        writes[i].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[i].dstBinding = i;
        writes[i].descriptorCount = 1;
        writes[i].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        writes[i].pImageInfo = &image_infos[i];
    }
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 5, writes);

    TaaPushConstants pc{};
    pc.render_width = static_cast<float>(history_extent_.width);
    pc.render_height = static_cast<float>(history_extent_.height);
    pc.alpha = kBlend;
    pc.history_valid = history_valid_ ? 1u : 0u;
    const auto* camera_motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    if (camera_motion != nullptr) {
        pc.jitter_x = camera_motion->jitter_x;
        pc.jitter_y = camera_motion->jitter_y;
        pc.prev_jitter_x = camera_motion->prev_jitter_x;
        pc.prev_jitter_y = camera_motion->prev_jitter_y;
        pc.depth_m22 = camera_motion->jittered_proj.m[2].z;
        pc.depth_m32 = camera_motion->jittered_proj.m[3].z;
    } else {
        // Без истории камеры перепроецировать нечем: кадр рисуется как есть, и следующий
        // кадр начнёт историю заново.
        pc.history_valid = 0;
    }

    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(TaaPushConstants), &pc);

    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    ctx.EndRendering();

    // Resolve — это новый кадр истории; в `TaaColor` он едет побайтовой копией, чтобы
    // тонмаппинг и дальше работали с обычным цветовым таргетом.
    TransitionTarget(ctx.cmd_buffer, target_color, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                     VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT);

    VkImageCopy2 region{};
    region.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.srcSubresource.layerCount = 1;
    region.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.dstSubresource.layerCount = 1;
    region.extent = {history_extent_.width, history_extent_.height, 1};

    VkCopyImageInfo2 copy{VK_STRUCTURE_TYPE_COPY_IMAGE_INFO_2};
    copy.srcImage = target_color.image;
    copy.srcImageLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    copy.dstImage = destination;
    copy.dstImageLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    copy.regionCount = 1;
    copy.pRegions = &region;
    vkCmdCopyImage2(ctx.cmd_buffer, &copy);

    history_index_ ^= 1u;
    history_valid_ = true;
}

bool TaaPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "TAA: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

bool TaaPass::CreateTarget(VulkanDevice& device, VkExtent2D extent, VkFormat format, VkImageUsageFlags usage,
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
        LogError(LogCategory::Graphics, "TAA: failed to allocate the {}x{} history image", extent.width, extent.height);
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

bool TaaPass::EnsureTargets(VulkanDevice& device, VkExtent2D extent) {
    if (history_extent_.width == extent.width && history_extent_.height == extent.height &&
        history_color_[0].image != VK_NULL_HANDLE && history_depth_[0].image != VK_NULL_HANDLE) {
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
            LogError(LogCategory::Graphics, "TAA: failed to create the linear sampler");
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
            LogError(LogCategory::Graphics, "TAA: failed to create the point sampler");
            return false;
        }
    }

    bool ok = true;
    for (uint32_t i = 0; i < 2 && ok; ++i) {
        ok = CreateTarget(
                 device, extent, kColorFormat,
                 VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
                 history_color_[i]) &&
             CreateTarget(device, extent, kDepthFormat,
                          VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT, history_depth_[i]);
    }
    if (!ok) {
        DestroyTargets();
        return false;
    }

    history_index_ = 0;
    history_valid_ = false;
    history_extent_ = extent;
    return true;
}

void TaaPass::RetireTargets() {
    if (device_ != nullptr) {
        for (Target* target : {&history_color_[0], &history_color_[1], &history_depth_[0], &history_depth_[1]}) {
            DeferredGpuDelete::Instance().RetireTexture(device_->GetDevice(), device_->GetAllocator(), target->image,
                                                        target->view, target->allocation);
            *target = {};
        }
    }
    history_valid_ = false;
    history_index_ = 0;
    history_extent_ = {};
}

void TaaPass::DestroyTargets() {
    if (device_ != nullptr) {
        const VkDevice device = device_->GetDevice();
        for (Target* target : {&history_color_[0], &history_color_[1], &history_depth_[0], &history_depth_[1]}) {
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

void TaaPass::TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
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
