#include "bench/OffscreenTarget.hpp"

#include "engine/core/Assert.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace trybench {

using namespace tryengine::graphics;

void OffscreenTarget::Recreate(VulkanDevice& device, const uint32_t width, const uint32_t height) {
    Destroy(device);
    if (width == 0 || height == 0)
        return;

    extent_ = {width, height};
    frame_bytes_ = static_cast<size_t>(width) * height * 4;
    VmaAllocator allocator = device.GetAllocator();

    for (Slot& slot : slots_) {
        VkImageCreateInfo image_info{};
        image_info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        image_info.imageType = VK_IMAGE_TYPE_2D;
        image_info.format = format_;
        image_info.extent = {width, height, 1};
        image_info.mipLevels = 1;
        image_info.arrayLayers = 1;
        image_info.samples = VK_SAMPLE_COUNT_1_BIT;
        image_info.tiling = VK_IMAGE_TILING_OPTIMAL;
        // BlitPass пишет картинку как TransferDst, выгрузка читает её как TransferSrc.
        image_info.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        image_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        image_info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

        VmaAllocationCreateInfo image_alloc{};
        image_alloc.usage = VMA_MEMORY_USAGE_AUTO;

        TRY_CHECK(vmaCreateImage(allocator, &image_info, &image_alloc, &slot.image, &slot.image_allocation, nullptr) ==
                      VK_SUCCESS,
                  "Не удалось создать offscreen-образ бенчмарка {}x{}", width, height);

        VkImageViewCreateInfo view_info{};
        view_info.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        view_info.image = slot.image;
        view_info.viewType = VK_IMAGE_VIEW_TYPE_2D;
        view_info.format = format_;
        view_info.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        view_info.subresourceRange.levelCount = 1;
        view_info.subresourceRange.layerCount = 1;

        TRY_CHECK(vkCreateImageView(device.GetDevice(), &view_info, nullptr, &slot.view) == VK_SUCCESS,
                  "Не удалось создать view offscreen-образа бенчмарка");

        VkBufferCreateInfo buffer_info{};
        buffer_info.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        buffer_info.size = frame_bytes_;
        buffer_info.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        buffer_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

        // Кадр читается один раз на своей fence, поэтому память host-видимая и замаплена сразу.
        VmaAllocationCreateInfo buffer_alloc{};
        buffer_alloc.usage = VMA_MEMORY_USAGE_AUTO;
        buffer_alloc.flags = VMA_ALLOCATION_CREATE_HOST_ACCESS_SEQUENTIAL_WRITE_BIT | VMA_ALLOCATION_CREATE_MAPPED_BIT;

        VmaAllocationInfo allocation_info{};
        TRY_CHECK(vmaCreateBuffer(allocator, &buffer_info, &buffer_alloc, &slot.readback, &slot.readback_allocation,
                                  &allocation_info) == VK_SUCCESS,
                  "Не удалось создать буфер выгрузки кадра бенчмарка");
        slot.mapped = static_cast<uint8_t*>(allocation_info.pMappedData);
        TRY_CHECK(slot.mapped != nullptr, "Буфер выгрузки кадра бенчмарка не замаплен");
    }
}

void OffscreenTarget::Destroy(VulkanDevice& device) {
    VmaAllocator allocator = device.GetAllocator();
    VkDevice vk_device = device.GetDevice();

    for (Slot& slot : slots_) {
        if (slot.view) {
            vkDestroyImageView(vk_device, slot.view, nullptr);
            slot.view = VK_NULL_HANDLE;
        }
        if (slot.image) {
            vmaDestroyImage(allocator, slot.image, slot.image_allocation);
            slot.image = VK_NULL_HANDLE;
            slot.image_allocation = VK_NULL_HANDLE;
        }
        if (slot.readback) {
            vmaDestroyBuffer(allocator, slot.readback, slot.readback_allocation);
            slot.readback = VK_NULL_HANDLE;
            slot.readback_allocation = VK_NULL_HANDLE;
        }
        slot.mapped = nullptr;
    }

    extent_ = {0, 0};
    frame_bytes_ = 0;
}

}  // namespace trybench
