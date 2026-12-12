#pragma once

#include <EASTL/array.h>
#include <EASTL/string.h>

#include "bench/OffscreenTarget.hpp"
#include "engine/graphics/FrameContext.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {
class VulkanDevice;
}

namespace trybench {

class VideoSink;

//! Кадр бенчмарка в свою картинку, без окна и без презентации.
//!
//! Отличие от `trygame::GameRender` ровно одно, и оно тут всё и решает: нет
//! `vkAcquireNextImageKHR`/`vkQueuePresentKHR`, поэтому кадр не ждёт композитора и меряется
//! работа GPU, а не частота монитора. Порядок проходов тот же, кроме `PresentPass`:
//! презентовать нечего, а его барьер перевёл бы образ в `PRESENT_SRC_KHR`.
class OffscreenRender {
public:
    OffscreenRender(tryengine::graphics::RenderGraph& render_graph, tryengine::graphics::FrameSync& frame_sync,
                    OffscreenTarget& target, VideoSink& video, eastl::string dump_path);

    void Render(tryengine::core::Engine& engine, tryengine::graphics::VulkanDevice& device);

    //! Последний кадр замера в PPM. Вызывается на выходе, когда кадров больше не будет: дамп
    //! нужен для сравнения картинки, а не для просмотра, поэтому кодировщик здесь только
    //! испортил бы данные — три байта на пиксель без потерь.
    void WriteDump(tryengine::graphics::VulkanDevice& device);

private:
    void ImportTarget(const OffscreenTarget::Slot& slot) const;
    void RecordReadback(VkCommandBuffer cmd, const OffscreenTarget::Slot& slot) const;

    tryengine::graphics::RenderGraph& rg_;
    tryengine::graphics::FrameSync& frame_sync_;
    OffscreenTarget& target_;
    VideoSink& video_;
    VkExtent2D last_viewport_{0, 0};
    //! Версия RenderSettings прошлого кадра: смена апскейла меняет разрешение рендера.
    uint32_t last_settings_version_ = 0;
    //! Кадр слота выгружен в его буфер и ждёт своей fence: писать его в видео можно только
    //! после неё, иначе на диск уедет недорисованное.
    eastl::array<bool, tryengine::graphics::kMaxFramesInFlight> pending_video_{};

    eastl::string dump_path_;
    //! Слот и fence кадра, который ушёл в дамп: буфер читается только после fence.
    uint32_t dump_slot_ = 0;
    VkFence dump_fence_ = VK_NULL_HANDLE;
    bool dump_pending_ = false;
};

}  // namespace trybench
