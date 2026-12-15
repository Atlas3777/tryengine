#include "engine/graphics/DeferredGpuDelete.hpp"

#include <utility>

namespace tryengine::graphics {

DeferredGpuDelete& DeferredGpuDelete::Instance() {
    static DeferredGpuDelete queue;
    return queue;
}

void DeferredGpuDelete::BeginFrame(uint32_t slot) {
    slot %= kMaxFramesInFlight;

    eastl::vector<RetiredGpuObjects> released;
    {
        std::lock_guard lock(mutex_);
        slot_ = slot;
        released = std::move(buckets_[slot]);
        buckets_[slot].clear();
    }
    for (const auto& objects : released)
        Release(objects);
}

void DeferredGpuDelete::RetireDescriptorSet(VkDevice device, VkDescriptorPool pool, VkDescriptorSet set) {
    if (pool == VK_NULL_HANDLE || set == VK_NULL_HANDLE)
        return;

    std::lock_guard lock(mutex_);
    buckets_[slot_].push_back(RetiredGpuObjects{.device = device, .descriptor_pool = pool, .descriptor_set = set});
}

void DeferredGpuDelete::RetireBuffer(VkDevice device, VkBuffer buffer, VkDeviceMemory memory) {
    if (buffer == VK_NULL_HANDLE && memory == VK_NULL_HANDLE)
        return;

    std::lock_guard lock(mutex_);
    buckets_[slot_].push_back(RetiredGpuObjects{.device = device, .buffer = buffer, .memory = memory});
}

void DeferredGpuDelete::RetireMeshBuffer(VmaAllocator allocator, VkBuffer buffer, VmaAllocation allocation) {
    if (buffer == VK_NULL_HANDLE)
        return;

    std::lock_guard lock(mutex_);
    RetiredGpuObjects objects{};
    objects.allocator = allocator;
    objects.buffer = buffer;
    objects.allocation = allocation;
    buckets_[slot_].push_back(objects);
}

void DeferredGpuDelete::RetireTexture(VkDevice device, VmaAllocator allocator, VkImage image, VkImageView view,
                                      VmaAllocation allocation) {
    if (image == VK_NULL_HANDLE && view == VK_NULL_HANDLE)
        return;

    std::lock_guard lock(mutex_);
    buckets_[slot_].push_back(RetiredGpuObjects{
        .device = device, .allocator = allocator, .image = image, .image_view = view, .allocation = allocation});
}

void DeferredGpuDelete::Release(const RetiredGpuObjects& objects) {
    if (objects.descriptor_set != VK_NULL_HANDLE) {
        // Пул делят загрузчик на пуле потоков и кадр: без этого мьютекса
        // vkFreeDescriptorSets и vkAllocateDescriptorSets заходят в него одновременно.
        std::lock_guard lock(MaterialDescriptorMutex());
        vkFreeDescriptorSets(objects.device, objects.descriptor_pool, 1, &objects.descriptor_set);
    }
    if (objects.image_view != VK_NULL_HANDLE)
        vkDestroyImageView(objects.device, objects.image_view, nullptr);
    if (objects.image != VK_NULL_HANDLE && objects.allocator != VK_NULL_HANDLE)
        vmaDestroyImage(objects.allocator, objects.image, objects.allocation);
    if (objects.buffer != VK_NULL_HANDLE) {
        if (objects.allocator != VK_NULL_HANDLE && objects.allocation != VK_NULL_HANDLE)
            vmaDestroyBuffer(objects.allocator, objects.buffer, objects.allocation);
        else
            vkDestroyBuffer(objects.device, objects.buffer, nullptr);
    }
    if (objects.memory != VK_NULL_HANDLE)
        vkFreeMemory(objects.device, objects.memory, nullptr);
}

void DeferredGpuDelete::Abandon() {
    eastl::vector<RetiredGpuObjects> abandoned;
    {
        std::lock_guard lock(mutex_);
        for (auto& bucket : buckets_) {
            for (const auto& objects : bucket)
                abandoned.push_back(objects);
            bucket.clear();
        }
    }

    for (const auto& objects : abandoned) {
        // Набор уже освобождён своим пулом (шейдер уничтожен вместе с ним); буфер и память
        // принадлежат материалу, поэтому их освобождаем сами, пока устройство живо.
        if (objects.image_view != VK_NULL_HANDLE)
            vkDestroyImageView(objects.device, objects.image_view, nullptr);
        if (objects.image != VK_NULL_HANDLE && objects.allocator != VK_NULL_HANDLE)
            vmaDestroyImage(objects.allocator, objects.image, objects.allocation);
        if (objects.buffer != VK_NULL_HANDLE) {
            if (objects.allocator != VK_NULL_HANDLE && objects.allocation != VK_NULL_HANDLE)
                vmaDestroyBuffer(objects.allocator, objects.buffer, objects.allocation);
            else
                vkDestroyBuffer(objects.device, objects.buffer, nullptr);
        }
        if (objects.memory != VK_NULL_HANDLE)
            vkFreeMemory(objects.device, objects.memory, nullptr);
    }
}

}  // namespace tryengine::graphics
