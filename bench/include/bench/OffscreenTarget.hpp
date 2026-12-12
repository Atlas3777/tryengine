#pragma once

#include <EASTL/array.h>
#include <cstddef>
#include <vk_mem_alloc.h>
#include <volk.h>

#include "engine/graphics/FrameConfig.hpp"

namespace tryengine::graphics {
class VulkanDevice;
}

namespace trybench {

//! Кадр, который бенчмарк рендерит сам, без swapchain.
//!
//! `vkAcquireNextImageKHR` ждёт, пока композитор отдаст образ, и на FIFO-поверхности кадр
//! упирается в частоту монитора: 120 fps на 120 Гц — это не работа GPU. Своя картинка
//! меряет ровно то, что нарисовал движок, и заодно даёт то, чего у swapchain нет —
//! выгрузку в host-память для записи видео.
//!
//! Образ и буфер выгрузки лежат в слоте кадра: два кадра в полёте не делят ни то, ни другое.
class OffscreenTarget {
public:
    struct Slot {
        VkImage image = VK_NULL_HANDLE;
        VkImageView view = VK_NULL_HANDLE;
        VmaAllocation image_allocation = VK_NULL_HANDLE;
        VkBuffer readback = VK_NULL_HANDLE;
        VmaAllocation readback_allocation = VK_NULL_HANDLE;
        uint8_t* mapped = nullptr;
    };

    void Recreate(tryengine::graphics::VulkanDevice& device, uint32_t width, uint32_t height);
    void Destroy(tryengine::graphics::VulkanDevice& device);

    [[nodiscard]] const Slot& At(const uint32_t index) const {
        return slots_[index];
    }

    [[nodiscard]] VkFormat Format() const {
        return format_;
    }

    [[nodiscard]] VkExtent2D Extent() const {
        return extent_;
    }

    [[nodiscard]] size_t FrameBytes() const {
        return frame_bytes_;
    }

private:
    eastl::array<Slot, tryengine::graphics::kMaxFramesInFlight> slots_{};
    //! Формат тот же, что бенчмарк просит у swapchain: картинка не должна зависеть от того,
    //! презентуем мы её или нет.
    VkFormat format_ = VK_FORMAT_B8G8R8A8_UNORM;
    VkExtent2D extent_{0, 0};
    size_t frame_bytes_ = 0;
};

}  // namespace trybench
