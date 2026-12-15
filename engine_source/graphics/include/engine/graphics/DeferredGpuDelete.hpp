#pragma once

#include <EASTL/vector.h>
#include <mutex>
#include <vk_mem_alloc.h>
#include <volk.h>

#include "engine/graphics/FrameConfig.hpp"

namespace tryengine::graphics {

//! Сериализует работу с пулами дескрипторов: vkAllocateDescriptorSets и vkFreeDescriptorSets
//! требуют внешней синхронизации на пуле, а материалы грузятся на пуле потоков, тогда как
//! очередь освобождает наборы на потоке рендера.
inline std::mutex& MaterialDescriptorMutex() {
    static std::mutex mutex;
    return mutex;
}

//! GPU-объекты материала, освобождение которых отложено до конца кадра, который мог их читать.
//!
//! Материал умирает не в кадре: `TonemapPass` пересоздаёт свой при пересборке графа (ресайз),
//! UI — после перепекания текстуры, а кеш ресурсов выгружает материал, когда спадают ссылки.
//! В этот момент его `VkDescriptorSet` ещё привязан в command buffer'е, который выполняет GPU
//! (VUID-vkFreeDescriptorSets-pDescriptorSets-00309), а буфер униформов ещё читается шейдером.
//! Поэтому освобождение неблокирующее: объект кладётся в слот текущего кадра и освобождается
//! на следующем `BeginFrame` этого слота — то есть уже после `vkWaitForFences` его fence'а.
//!
//! Очередь одна на процесс: устройство тоже одно (редактор, игра и бенчмарк — разные процессы).
struct RetiredGpuObjects {
    VkDevice device = VK_NULL_HANDLE;
    VkDescriptorPool descriptor_pool = VK_NULL_HANDLE;
    VkDescriptorSet descriptor_set = VK_NULL_HANDLE;
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    //! Картинка, которой владеет пасс (история TAA), а не пул графа: пул живёт по своим
    //! правилам, а пассу нужно пересоздать её на ресайзе, не дожидаясь GPU.
    VmaAllocator allocator = VK_NULL_HANDLE;
    VkImage image = VK_NULL_HANDLE;
    VkImageView image_view = VK_NULL_HANDLE;
    VmaAllocation allocation = VK_NULL_HANDLE;
};

class DeferredGpuDelete {
public:
    static DeferredGpuDelete& Instance();

    DeferredGpuDelete(const DeferredGpuDelete&) = delete;
    DeferredGpuDelete& operator=(const DeferredGpuDelete&) = delete;

    //! Кадр слота начался и его fence уже дождались: отложенное в этот слот свободно.
    //! Зовут обе точки, где fence кадра ждут: `FrameSync::BeginFrame` и кадр бенчмарка без
    //! swapchain (`OffscreenRender`).
    void BeginFrame(uint32_t slot);

    void RetireDescriptorSet(VkDevice device, VkDescriptorPool pool, VkDescriptorSet set);
    void RetireBuffer(VkDevice device, VkBuffer buffer, VkDeviceMemory memory);
    //! VMA-буфер (staging загрузки, scratch BLAS): освобождается через vmaDestroyBuffer.
    void RetireMeshBuffer(VmaAllocator allocator, VkBuffer buffer, VmaAllocation allocation);
    //! Картинка пасса (история TAA) освобождается после fence'а слота, как и остальное здесь:
    //! ресайз вьюпорта пересоздаёт её, пока предыдущие кадры ещё читают старую.
    void RetireTexture(VkDevice device, VmaAllocator allocator, VkImage image, VkImageView view,
                       VmaAllocation allocation);

    //! Устройство уничтожается. Буферы и память освобождаем, наборы бросаем: к этому моменту
    //! шейдеры уже уничтожены, и их пулы освободили свои наборы вместе с собой.
    void Abandon();

private:
    DeferredGpuDelete() = default;

    void Release(const RetiredGpuObjects& objects);

    std::mutex mutex_;
    eastl::vector<RetiredGpuObjects> buckets_[kMaxFramesInFlight];
    uint32_t slot_ = 0;
};

}  // namespace tryengine::graphics
