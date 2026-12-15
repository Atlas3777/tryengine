#include "engine/graphics/loaders/MeshLoader.hpp"

#include <cstring>

#include "engine/core/Log.hpp"
#include "engine/graphics/MeshPacking.hpp"

namespace tryengine::graphics {

using resources::IndexFormat;
using resources::MeshHeader;

namespace {

void DestroyMeshBuffers(VmaAllocator allocator, Mesh& mesh) {
    if (mesh.position_buffer)
        vmaDestroyBuffer(allocator, mesh.position_buffer, mesh.position_allocation);
    if (mesh.attribute_buffer)
        vmaDestroyBuffer(allocator, mesh.attribute_buffer, mesh.attribute_allocation);
    if (mesh.index_buffer)
        vmaDestroyBuffer(allocator, mesh.index_buffer, mesh.index_allocation);
    mesh.position_buffer = VK_NULL_HANDLE;
    mesh.attribute_buffer = VK_NULL_HANDLE;
    mesh.index_buffer = VK_NULL_HANDLE;
}

}  // namespace

Result<StagedMeshUpload> CreateMeshStaged(VulkanDevice& device, const MeshHeader& header,
                                          eastl::span<const uint8_t> position_data,
                                          eastl::span<const uint8_t> attribute_data,
                                          eastl::span<const uint8_t> index_data) {
    StagedMeshUpload out;
    Mesh& mesh = out.mesh;
    mesh.allocator_cache = device.GetAllocator();
    mesh.device_cache = device.GetDevice();
    mesh.vertex_count = header.vertex_count;
    mesh.attribute_flags = header.attribute_flags;
    mesh.attribute_stride = header.attribute_stride;
    mesh.index_type = IndexFormat(header.index_format);
    mesh.num_indices = header.index_count;
    for (int axis = 0; axis < 3; ++axis) {
        mesh.bbox_min[axis] = header.bbox_min[axis];
        mesh.bbox_max[axis] = header.bbox_max[axis];
    }
    mesh.default_material = header.default_material;

    const VkDevice vk_device = device.GetDevice();
    const VmaAllocator allocator = device.GetAllocator();

    auto get_buffer_address = [vk_device](VkBuffer buffer) -> VkDeviceAddress {
        VkBufferDeviceAddressInfo info{
            .sType = VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO,
            .buffer = buffer,
        };
        return vkGetBufferDeviceAddress(vk_device, &info);
    };

    VmaAllocationCreateInfo gpu_alloc_info{
        .usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE,
    };

    // 1. Позиции (Position Buffer)
    // ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY: the same positions feed the mesh's
    // ray-query BLAS, which is built in the same one-shot submit as the upload.
    VkBufferCreateInfo pos_buffer_info{
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = position_data.size_bytes(),
        .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT |
                 VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR |
                 VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };

    if (vmaCreateBuffer(allocator, &pos_buffer_info, &gpu_alloc_info, &mesh.position_buffer, &mesh.position_allocation,
                        nullptr) != VK_SUCCESS) {
        return LogAndMakeError("Failed to create position buffer");
    }
    mesh.position_buffer_addr = get_buffer_address(mesh.position_buffer);

    // 2. Атрибуты (Attribute Buffer)
    VkBufferCreateInfo attr_buffer_info{
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = attribute_data.size_bytes(),
        .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT |
                 VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };

    if (vmaCreateBuffer(allocator, &attr_buffer_info, &gpu_alloc_info, &mesh.attribute_buffer,
                        &mesh.attribute_allocation, nullptr) != VK_SUCCESS) {
        DestroyMeshBuffers(allocator, mesh);
        return LogAndMakeError("Failed to create attribute buffer");
    }
    mesh.attribute_buffer_addr = get_buffer_address(mesh.attribute_buffer);

    // 3. Индексы (Index Buffer)
    VkBufferCreateInfo index_buffer_info{
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = index_data.size_bytes(),
        .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT |
                 VK_BUFFER_USAGE_INDEX_BUFFER_BIT |
                 VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR |
                 VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };

    if (vmaCreateBuffer(allocator, &index_buffer_info, &gpu_alloc_info, &mesh.index_buffer, &mesh.index_allocation,
                        nullptr) != VK_SUCCESS) {
        DestroyMeshBuffers(allocator, mesh);
        return LogAndMakeError("Failed to create index buffer");
    }
    mesh.index_buffer_addr = get_buffer_address(mesh.index_buffer);

    // 4. Staging-буфер для загрузки CPU -> GPU
    const VkDeviceSize pos_size = position_data.size_bytes();
    const VkDeviceSize attr_size = attribute_data.size_bytes();
    const VkDeviceSize idx_size = index_data.size_bytes();
    const VkDeviceSize total_size = pos_size + attr_size + idx_size;

    VkBufferCreateInfo staging_buffer_info{
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = total_size,
        .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };

    VmaAllocationCreateInfo staging_alloc_info{
        .flags = VMA_ALLOCATION_CREATE_HOST_ACCESS_SEQUENTIAL_WRITE_BIT | VMA_ALLOCATION_CREATE_MAPPED_BIT,
        .usage = VMA_MEMORY_USAGE_AUTO,
    };

    VmaAllocationInfo staging_alloc_result{};
    if (vmaCreateBuffer(allocator, &staging_buffer_info, &staging_alloc_info, &out.staging_buffer,
                        &out.staging_allocation, &staging_alloc_result) != VK_SUCCESS) {
        DestroyMeshBuffers(allocator, mesh);
        return LogAndMakeError("Failed to create staging buffer");
    }

    auto* mapped_data = static_cast<uint8_t*>(staging_alloc_result.pMappedData);
    std::memcpy(mapped_data, position_data.data(), pos_size);
    std::memcpy(mapped_data + pos_size, attribute_data.data(), attr_size);
    std::memcpy(mapped_data + pos_size + attr_size, index_data.data(), idx_size);

    out.index_bytes.assign(index_data.data(), index_data.data() + index_data.size());
    return out;
}

Result<void> RecordMeshUpload(VulkanDevice& device, VkCommandBuffer cmd, Mesh& mesh, VkBuffer staging_buffer,
                              eastl::span<const uint8_t> index_bytes, MeshBlasBuildResources& out_resources) {
    const VkDevice vk_device = device.GetDevice();
    const VmaAllocator allocator = device.GetAllocator();

    const VkDeviceSize pos_size = static_cast<VkDeviceSize>(mesh.vertex_count) * resources::GetPositionStride();
    const VkDeviceSize attr_size = static_cast<VkDeviceSize>(mesh.vertex_count) * mesh.attribute_stride;
    const VkDeviceSize idx_size =
        static_cast<VkDeviceSize>(mesh.num_indices) * (mesh.index_type == VK_INDEX_TYPE_UINT16  ? 2u
                                                       : mesh.index_type == VK_INDEX_TYPE_UINT8 ? 1u
                                                                                                : 4u);

    VkBufferCopy2 copy_pos{
        .sType = VK_STRUCTURE_TYPE_BUFFER_COPY_2,
        .srcOffset = 0,
        .dstOffset = 0,
        .size = pos_size,
    };
    VkCopyBufferInfo2 copy_pos_info{
        .sType = VK_STRUCTURE_TYPE_COPY_BUFFER_INFO_2,
        .srcBuffer = staging_buffer,
        .dstBuffer = mesh.position_buffer,
        .regionCount = 1,
        .pRegions = &copy_pos,
    };
    vkCmdCopyBuffer2(cmd, &copy_pos_info);

    VkBufferCopy2 copy_attr{
        .sType = VK_STRUCTURE_TYPE_BUFFER_COPY_2,
        .srcOffset = pos_size,
        .dstOffset = 0,
        .size = attr_size,
    };
    VkCopyBufferInfo2 copy_attr_info{
        .sType = VK_STRUCTURE_TYPE_COPY_BUFFER_INFO_2,
        .srcBuffer = staging_buffer,
        .dstBuffer = mesh.attribute_buffer,
        .regionCount = 1,
        .pRegions = &copy_attr,
    };
    vkCmdCopyBuffer2(cmd, &copy_attr_info);

    VkBufferCopy2 copy_index{
        .sType = VK_STRUCTURE_TYPE_BUFFER_COPY_2,
        .srcOffset = pos_size + attr_size,
        .dstOffset = 0,
        .size = idx_size,
    };
    VkCopyBufferInfo2 copy_index_info{
        .sType = VK_STRUCTURE_TYPE_COPY_BUFFER_INFO_2,
        .srcBuffer = staging_buffer,
        .dstBuffer = mesh.index_buffer,
        .regionCount = 1,
        .pRegions = &copy_index,
    };
    vkCmdCopyBuffer2(cmd, &copy_index_info);

    // 5. Ускоренная структура для ray-query теней: строится тем же submit, что и загрузка,
    // поэтому меш либо резидентен вместе со своим BLAS, либо не резидентен вовсе. На
    // устройстве без VK_KHR_ray_query команд создания AS нет — меш грузится без BLAS, и
    // TLAS его просто не увидит.
    if (device.SupportsRayTracing()) {
        if (auto blas_result = RecordMeshBlasBuild(device, cmd, mesh, index_bytes, out_resources);
            !blas_result.has_value()) {
            LogError(LogCategory::Graphics, "{}", blas_result.error().Message());
            return LogAndMakeError("Failed to record the mesh BLAS build");
        }
    }

    // Запись в этом же командном буфере читают и TLAS, и вершинный/индексный вход
    // следующей отрисовки. BLAS-барьер внутри RecordMeshBlasBuild покрывает только пару
    // copy → AS-build, поэтому здесь закрываются обе межстадийные зависимости.
    VkMemoryBarrier2 barriers[2]{};
    barriers[0].sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2;
    barriers[0].srcStageMask = VK_PIPELINE_STAGE_2_COPY_BIT;
    barriers[0].srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT;
    barriers[0].dstStageMask = VK_PIPELINE_STAGE_2_ALL_GRAPHICS_BIT;
    barriers[0].dstAccessMask = VK_ACCESS_2_MEMORY_READ_BIT;
    barriers[1].sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2;
    barriers[1].srcStageMask = VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
    barriers[1].srcAccessMask = VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR;
    barriers[1].dstStageMask = VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
    barriers[1].dstAccessMask = VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR;
    VkDependencyInfo dependency{VK_STRUCTURE_TYPE_DEPENDENCY_INFO};
    dependency.memoryBarrierCount = 2;
    dependency.pMemoryBarriers = barriers;
    vkCmdPipelineBarrier2(cmd, &dependency);
    return {};
}

Result<Mesh> CreateMeshOnGpu(VulkanDevice& device, const MeshHeader& header, eastl::span<const uint8_t> position_data,
                             eastl::span<const uint8_t> attribute_data, eastl::span<const uint8_t> index_data) {
    auto staged_result = CreateMeshStaged(device, header, position_data, attribute_data, index_data);
    if (!staged_result.has_value())
        return LogAndMakeError("Failed to create mesh: {}", staged_result.error().Message());
    StagedMeshUpload staged = eastl::move(*staged_result);

    const VkDevice vk_device = device.GetDevice();
    const VmaAllocator allocator = device.GetAllocator();

    VkCommandPoolCreateInfo pool_info{
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .flags = VK_COMMAND_POOL_CREATE_TRANSIENT_BIT,
        .queueFamilyIndex = device.GetGraphicsQueueFamily(),
    };

    VkCommandPool cmd_pool = VK_NULL_HANDLE;
    vkCreateCommandPool(vk_device, &pool_info, nullptr, &cmd_pool);

    VkCommandBufferAllocateInfo alloc_info{
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = cmd_pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };

    VkCommandBuffer cmd = VK_NULL_HANDLE;
    vkAllocateCommandBuffers(vk_device, &alloc_info, &cmd);

    VkCommandBufferBeginInfo begin_info{
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    vkBeginCommandBuffer(cmd, &begin_info);

    MeshBlasBuildResources blas_resources{};
    auto recorded = RecordMeshUpload(device, cmd, staged.mesh, staged.staging_buffer,
                                     eastl::span<const uint8_t>(staged.index_bytes.data(), staged.index_bytes.size()),
                                     blas_resources);
    vkEndCommandBuffer(cmd);

    if (!recorded.has_value()) {
        FreeMeshBlasBuildResources(allocator, blas_resources);
        vmaDestroyBuffer(allocator, staged.staging_buffer, staged.staging_allocation);
        vkDestroyCommandPool(vk_device, cmd_pool, nullptr);
        return std::unexpected(eastl::move(recorded.error()));
    }

    VkCommandBufferSubmitInfo cmd_submit_info{
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
        .commandBuffer = cmd,
    };

    VkSubmitInfo2 submit_info{
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
        .commandBufferInfoCount = 1,
        .pCommandBufferInfos = &cmd_submit_info,
    };

    VkFenceCreateInfo fence_info{.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    VkFence fence = VK_NULL_HANDLE;
    vkCreateFence(vk_device, &fence_info, nullptr, &fence);

    vkQueueSubmit2(device.GetGraphicsQueue(), 1, &submit_info, fence);
    vkWaitForFences(vk_device, 1, &fence, VK_TRUE, UINT64_MAX);

    // Scratch и временный расширенный индексный буфер нужны были только на время сборки.
    FreeMeshBlasBuildResources(allocator, blas_resources);

    // Cleanup
    vkDestroyFence(vk_device, fence, nullptr);
    vkDestroyCommandPool(vk_device, cmd_pool, nullptr);
    vmaDestroyBuffer(allocator, staged.staging_buffer, staged.staging_allocation);

    return eastl::move(staged.mesh);
}

}  // namespace tryengine::graphics
