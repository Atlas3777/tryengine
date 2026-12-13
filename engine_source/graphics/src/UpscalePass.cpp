#include "engine/graphics/UpscalePass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/graphics/Dlss.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderFeatures.hpp"
#include "engine/graphics/RenderSettings.hpp"

namespace tryengine::graphics {

bool TemporalUpscaleActive(const core::Engine& engine) {
    const auto* settings = engine.TryGet<RenderSettings>();
    if (settings == nullptr)
        return false;
    // TAA — тоже временной resolve: без сдвига у него нет новых сэмплов, и он просто
    // размывает историю.
    if (settings->upscaler == Upscaler::Taa)
        return true;
    if (settings->upscaler != Upscaler::Dlss)
        return false;
    const auto* features = engine.TryGet<RenderFeatures>();
    const auto* dlss = engine.TryGet<Dlss>();
    return features != nullptr && features->dlss && dlss != nullptr && dlss->Available();
}

void UpscalePass::Collect(CollectContext& ctx) {
    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    dlss_ = ctx.engine.TryGet<Dlss>();

    if (settings != nullptr) {
        quality_ = settings->upscale_quality;
        preset_ = settings->upscale_preset;
    }

    // Решение принимается здесь, а не в `Execute`: форма графа зависит от него, а `Setup`
    // идёт после `Collect` и покадровые данные читать не может. `TemporalUpscaleActive`
    // отвечает и за TAA, но путь NGX — только для DLSS: у TAA свой проход до тонмаппинга.
    ngx_ = settings != nullptr && settings->upscaler == Upscaler::Dlss && TemporalUpscaleActive(ctx.engine);
}

void UpscalePass::Setup(RenderGraphBuilder& builder) {
    const auto* target = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    if (target == nullptr || target->width == 0 || target->height == 0)
        return;

    // Без апскейла кадр уже в целевом разрешении: `ForwardColor` — это тот же образ, что
    // `DisplayColor`. Копировать его в отдельную текстуру размером с кадр — чистая
    // пропускная способность (запись + чтение 1080p), поэтому тег просто алиасится на уже
    // существующий ресурс, а проход ничего не делает. Формат и usage у `DisplayColor` те же,
    // что нужны UI и `BlitPass`.
    const auto* render_size = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    identity_ =
        !ngx_ && render_size != nullptr && render_size->width == target->width && render_size->height == target->height;
    if (identity_) {
        forward_color_ = builder.Read(RGTag_v<"DisplayColor">, RGUsageHint::TransferSrc);
        builder.Export(RGTag_v<"ForwardColor">, forward_color_);
        return;
    }

    // NGX читает входы и пишет результат как изображения; билинейный композит — обычный
    // transfer. Второй набор состояний на тот же ресурс и есть вся разница между двумя путями.
    // Апскейлер читает уже тонально сжатый кадр: DLSS обучен на display-referred картинке,
    // а не на линейной радиансе, и пересветы ему восстанавливать не из чего.
    scene_color_ = ngx_ ? builder.Read(RGTag_v<"DisplayColor">, RGUsageHint::ShaderRead)
                        : builder.Read(RGTag_v<"DisplayColor">, RGUsageHint::TransferSrc);
    if (ngx_) {
        scene_depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);
        scene_motion_ = builder.Read(RGTag_v<"SceneMotion">, RGUsageHint::ShaderRead);
    }

    RGTextureDesc desc{.width = target->width,
                       .height = target->height,
                       .layers = 1,
                       .mips = 1,
                       .format = VK_FORMAT_R8G8B8A8_UNORM,
                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                                VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                                VK_IMAGE_USAGE_STORAGE_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "ForwardColor"};
    forward_color_ = builder.Write(builder.CreateTexture("ForwardColor", desc),
                                   ngx_ ? RGUsageHint::StorageWrite : RGUsageHint::TransferDst);
    builder.Export(RGTag_v<"ForwardColor">, forward_color_);
}

void UpscalePass::Execute(RGExecuteContext& ctx) {
    if (identity_)
        return;

    const VkImage source = ctx.GetTexture(scene_color_);
    const VkImage destination = ctx.GetTexture(forward_color_);
    if (source == VK_NULL_HANDLE || destination == VK_NULL_HANDLE) {
        TRY_ASSERT(false, "Upscale: scene color or target is missing");
        return;
    }

    if (ngx_) {
        const RGTextureDesc& from = ctx.GetTextureDesc(scene_color_);
        const RGTextureDesc& to = ctx.GetTextureDesc(forward_color_);
        const RGTextureDesc& depth = ctx.GetTextureDesc(scene_depth_);
        const RGTextureDesc& motion = ctx.GetTextureDesc(scene_motion_);
        const auto* camera_motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);

        Dlss::Frame frame{};
        frame.color_image = source;
        frame.color_view = ctx.GetImageView(scene_color_);
        frame.color_format = from.format;
        frame.depth_image = ctx.GetTexture(scene_depth_);
        frame.depth_view = ctx.GetImageView(scene_depth_);
        frame.depth_format = depth.format;
        frame.motion_image = ctx.GetTexture(scene_motion_);
        frame.motion_view = ctx.GetImageView(scene_motion_);
        frame.motion_format = motion.format;
        frame.output_image = destination;
        frame.output_view = ctx.GetImageView(forward_color_);
        frame.render = {from.width, from.height};
        frame.target = {to.width, to.height};
        frame.quality = quality_;
        frame.preset = preset_;
        if (camera_motion != nullptr) {
            frame.jitter_x = camera_motion->jitter_x;
            frame.jitter_y = camera_motion->jitter_y;
        }

        if (dlss_->Evaluate(feature_slot_, ctx.cmd_buffer, frame))
            return;

        // NGX отказал на живой карте: кадр всё равно нужен, поэтому его собирает билинейка.
        // Таргет уже переведён в состояние storage-image, и blit пишет именно в него.
        RecordBlit(ctx, source, destination, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_IMAGE_LAYOUT_GENERAL);
        return;
    }

    RecordBlit(ctx, source, destination, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
}

void UpscalePass::RecordBlit(RGExecuteContext& ctx, VkImage source, VkImage destination, VkImageLayout src_layout,
                             VkImageLayout dst_layout) {
    const RGTextureDesc& from = ctx.GetTextureDesc(scene_color_);
    const RGTextureDesc& to = ctx.GetTextureDesc(forward_color_);

    VkImageBlit2 region{};
    region.sType = VK_STRUCTURE_TYPE_IMAGE_BLIT_2;
    region.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.srcSubresource.layerCount = 1;
    region.srcOffsets[1] = {static_cast<int32_t>(from.width), static_cast<int32_t>(from.height), 1};
    region.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.dstSubresource.layerCount = 1;
    region.dstOffsets[1] = {static_cast<int32_t>(to.width), static_cast<int32_t>(to.height), 1};

    VkBlitImageInfo2 info{};
    info.sType = VK_STRUCTURE_TYPE_BLIT_IMAGE_INFO_2;
    info.srcImage = source;
    info.srcImageLayout = src_layout;
    info.dstImage = destination;
    info.dstImageLayout = dst_layout;
    info.regionCount = 1;
    info.pRegions = &region;
    info.filter = VK_FILTER_LINEAR;

    vkCmdBlitImage2(ctx.cmd_buffer, &info);
}

}  // namespace tryengine::graphics
