#include "engine/graphics/RayTracing.hpp"

#include <algorithm>
#include <cstring>

#include "engine/core/Assert.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/MakeError.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace tryengine::graphics {

namespace {

// minAccelerationStructureScratchOffsetAlignment: scratch storage is addressed by device
// address, so VMA's own alignment is not enough to promise the spec's requirement.
VkDeviceSize ScratchAlignment(VkPhysicalDevice physical_device) {
    VkPhysicalDeviceAccelerationStructurePropertiesKHR as_props{
        VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_PROPERTIES_KHR};
    VkPhysicalDeviceProperties2 props{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2};
    props.pNext = &as_props;
    vkGetPhysicalDeviceProperties2(physical_device, &props);
    return as_props.minAccelerationStructureScratchOffsetAlignment > 0
               ? as_props.minAccelerationStructureScratchOffsetAlignment
               : 256;
}

VkDeviceAddress BufferAddress(VkDevice device, VkBuffer buffer) {
    VkBufferDeviceAddressInfo info{VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO};
    info.buffer = buffer;
    return vkGetBufferDeviceAddress(device, &info);
}

VkDeviceAddress AlignUp(VkDeviceAddress value, VkDeviceSize alignment) {
    const VkDeviceSize mask = alignment - 1;
    return (value + mask) & ~mask;
}

// Engine matrices are row-vector (translation in m[3]); VkTransformMatrixKHR is the
// column-vector 3x4 form used by the instance data, so it is the transpose.
VkTransformMatrixKHR ToVkTransform(const das::float4x4& matrix) {
    // das::float4x4 has no operator[], and its rows are the transformed basis vectors
    // (translation in row 3), so every row of the Vulkan matrix is one component of those.
    const das::float4& x = matrix.m[0];
    const das::float4& y = matrix.m[1];
    const das::float4& z = matrix.m[2];
    const das::float4& translation = matrix.m[3];

    VkTransformMatrixKHR transform{};
    transform.matrix[0][0] = x.x;
    transform.matrix[0][1] = y.x;
    transform.matrix[0][2] = z.x;
    transform.matrix[0][3] = translation.x;
    transform.matrix[1][0] = x.y;
    transform.matrix[1][1] = y.y;
    transform.matrix[1][2] = z.y;
    transform.matrix[1][3] = translation.y;
    transform.matrix[2][0] = x.z;
    transform.matrix[2][1] = y.z;
    transform.matrix[2][2] = z.z;
    transform.matrix[2][3] = translation.z;
    return transform;
}

}  // namespace

tryengine::Result<void> RecordMeshBlasBuild(VulkanDevice& device, VkCommandBuffer cmd, Mesh& mesh,
                                            eastl::span<const uint8_t> index_bytes,
                                            MeshBlasBuildResources& out_resources) {
    const VkDevice vk_device = device.GetDevice();
    const VmaAllocator allocator = device.GetAllocator();

    if (mesh.position_buffer_addr == 0 || mesh.vertex_count == 0 || mesh.num_indices < 3 || mesh.index_buffer == 0)
        return LogAndMakeError("Ray tracing: mesh has no geometry for a BLAS");

    VkDeviceAddress index_address = mesh.index_buffer_addr;
    VkIndexType index_type = mesh.index_type;

    // Acceleration structures accept only UInt16/UInt32 indices. Small meshes are imported with
    // UInt8 indices, so their indices are widened into a temporary buffer for the build.
    if (mesh.index_type == VK_INDEX_TYPE_UINT8) {
        const VkDeviceSize widened_size = static_cast<VkDeviceSize>(mesh.num_indices) * sizeof(uint16_t);
        if (index_bytes.size() < static_cast<size_t>(mesh.num_indices))
            return LogAndMakeError("Ray tracing: index data is shorter than the mesh index count");

        VkBufferCreateInfo widened_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        widened_info.size = widened_size;
        widened_info.usage = VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR |
                             VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        widened_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

        VmaAllocationCreateInfo gpu_alloc{};
        gpu_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

        if (vmaCreateBuffer(allocator, &widened_info, &gpu_alloc, &out_resources.widened_index_buffer,
                            &out_resources.widened_index_allocation, nullptr) != VK_SUCCESS)
            return LogAndMakeError("Ray tracing: failed to create the widened index buffer");

        VkBufferCreateInfo staging_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
        staging_info.size = widened_size;
        staging_info.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
        staging_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

        VmaAllocationCreateInfo staging_alloc{};
        staging_alloc.flags = VMA_ALLOCATION_CREATE_HOST_ACCESS_SEQUENTIAL_WRITE_BIT | VMA_ALLOCATION_CREATE_MAPPED_BIT;
        staging_alloc.usage = VMA_MEMORY_USAGE_AUTO;

        VmaAllocationInfo staging_info_result{};
        if (vmaCreateBuffer(allocator, &staging_info, &staging_alloc, &out_resources.staging_buffer,
                            &out_resources.staging_allocation, &staging_info_result) != VK_SUCCESS)
            return LogAndMakeError("Ray tracing: failed to create the index staging buffer");

        auto* widened = static_cast<uint16_t*>(staging_info_result.pMappedData);
        for (uint32_t i = 0; i < mesh.num_indices; ++i)
            widened[i] = static_cast<uint16_t>(index_bytes[i]);

        VkBufferCopy2 copy{VK_STRUCTURE_TYPE_BUFFER_COPY_2};
        copy.size = widened_size;
        VkCopyBufferInfo2 copy_info{VK_STRUCTURE_TYPE_COPY_BUFFER_INFO_2};
        copy_info.srcBuffer = out_resources.staging_buffer;
        copy_info.dstBuffer = out_resources.widened_index_buffer;
        copy_info.regionCount = 1;
        copy_info.pRegions = &copy;
        vkCmdCopyBuffer2(cmd, &copy_info);

        index_address = BufferAddress(vk_device, out_resources.widened_index_buffer);
        index_type = VK_INDEX_TYPE_UINT16;
    } else if (mesh.index_type != VK_INDEX_TYPE_UINT16 && mesh.index_type != VK_INDEX_TYPE_UINT32) {
        return LogAndMakeError("Ray tracing: unsupported index type for a BLAS");
    }

    VkAccelerationStructureGeometryTrianglesDataKHR triangles{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR};
    triangles.vertexFormat = VK_FORMAT_R32G32B32_SFLOAT;
    triangles.vertexData.deviceAddress = mesh.position_buffer_addr;
    triangles.vertexStride = sizeof(float) * 3;
    triangles.maxVertex = mesh.vertex_count - 1;
    triangles.indexType = index_type;
    triangles.indexData.deviceAddress = index_address;

    VkAccelerationStructureGeometryKHR geometry{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR};
    geometry.geometryType = VK_GEOMETRY_TYPE_TRIANGLES_KHR;
    geometry.flags = VK_GEOMETRY_OPAQUE_BIT_KHR;
    geometry.geometry.triangles = triangles;

    VkAccelerationStructureBuildGeometryInfoKHR build_info{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR};
    build_info.type = VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
    build_info.flags = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR;
    build_info.mode = VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    build_info.geometryCount = 1;
    build_info.pGeometries = &geometry;

    const uint32_t primitive_count = mesh.num_indices / 3;
    VkAccelerationStructureBuildSizesInfoKHR sizes{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR};
    vkGetAccelerationStructureBuildSizesKHR(vk_device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &build_info,
                                            &primitive_count, &sizes);

    VkBufferCreateInfo storage_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    storage_info.size = sizes.accelerationStructureSize;
    storage_info.usage =
        VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    storage_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VmaAllocationCreateInfo storage_alloc{};
    storage_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    if (vmaCreateBuffer(allocator, &storage_info, &storage_alloc, &mesh.blas.storage_buffer,
                        &mesh.blas.storage_allocation, nullptr) != VK_SUCCESS)
        return LogAndMakeError("Ray tracing: failed to create the BLAS storage buffer");

    VkAccelerationStructureCreateInfoKHR create_info{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR};
    create_info.buffer = mesh.blas.storage_buffer;
    create_info.offset = 0;
    create_info.size = sizes.accelerationStructureSize;
    create_info.type = VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;

    if (vkCreateAccelerationStructureKHR(vk_device, &create_info, nullptr, &mesh.blas.handle) != VK_SUCCESS)
        return LogAndMakeError("Ray tracing: failed to create the BLAS");

    VkAccelerationStructureDeviceAddressInfoKHR address_info{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR};
    address_info.accelerationStructure = mesh.blas.handle;
    mesh.blas.address = vkGetAccelerationStructureDeviceAddressKHR(vk_device, &address_info);

    // Scratch storage is released as soon as the build's command buffer finished, so it lives
    // apart from the BLAS. Its device address has to honour the device's scratch alignment.
    const VkDeviceSize scratch_alignment = ScratchAlignment(device.GetPhysicalDevice());
    VkBufferCreateInfo scratch_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    scratch_info.size = sizes.buildScratchSize + scratch_alignment - 1;
    scratch_info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    scratch_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VmaAllocationCreateInfo scratch_alloc{};
    scratch_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    if (vmaCreateBuffer(allocator, &scratch_info, &scratch_alloc, &out_resources.scratch_buffer,
                        &out_resources.scratch_allocation, nullptr) != VK_SUCCESS)
        return LogAndMakeError("Ray tracing: failed to create the BLAS scratch buffer");

    const VkDeviceAddress scratch_address =
        AlignUp(BufferAddress(vk_device, out_resources.scratch_buffer), scratch_alignment);

    build_info.dstAccelerationStructure = mesh.blas.handle;
    build_info.scratchData.deviceAddress = scratch_address;

    // The vertex/index data was written by the copies recorded earlier in this command buffer
    // (and, for UInt8 meshes, so was the widened index buffer).
    VkMemoryBarrier2 transfer_barrier{VK_STRUCTURE_TYPE_MEMORY_BARRIER_2};
    transfer_barrier.srcStageMask = VK_PIPELINE_STAGE_2_COPY_BIT;
    transfer_barrier.srcAccessMask = VK_ACCESS_2_TRANSFER_WRITE_BIT;
    transfer_barrier.dstStageMask = VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
    transfer_barrier.dstAccessMask = VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR;

    VkDependencyInfo transfer_dependency{VK_STRUCTURE_TYPE_DEPENDENCY_INFO};
    transfer_dependency.memoryBarrierCount = 1;
    transfer_dependency.pMemoryBarriers = &transfer_barrier;
    vkCmdPipelineBarrier2(cmd, &transfer_dependency);

    VkAccelerationStructureBuildRangeInfoKHR range{};
    range.primitiveCount = primitive_count;

    const VkAccelerationStructureBuildRangeInfoKHR* ranges[] = {&range};
    vkCmdBuildAccelerationStructuresKHR(cmd, 1, &build_info, ranges);

    return {};
}

void FreeMeshBlasBuildResources(VmaAllocator allocator, MeshBlasBuildResources& resources) {
    if (resources.scratch_buffer) {
        vmaDestroyBuffer(allocator, resources.scratch_buffer, resources.scratch_allocation);
        resources.scratch_buffer = VK_NULL_HANDLE;
        resources.scratch_allocation = VK_NULL_HANDLE;
    }
    if (resources.widened_index_buffer) {
        vmaDestroyBuffer(allocator, resources.widened_index_buffer, resources.widened_index_allocation);
        resources.widened_index_buffer = VK_NULL_HANDLE;
        resources.widened_index_allocation = VK_NULL_HANDLE;
    }
    if (resources.staging_buffer) {
        vmaDestroyBuffer(allocator, resources.staging_buffer, resources.staging_allocation);
        resources.staging_buffer = VK_NULL_HANDLE;
        resources.staging_allocation = VK_NULL_HANDLE;
    }
}

RayTracingScene::RayTracingScene(VulkanDevice& device) : device_(device), available_(device.SupportsRayTracing()) {}

RayTracingScene::~RayTracingScene() {
    for (Slot& slot : slots_)
        DestroySlot(slot);
}

void RayTracingScene::DestroySlot(Slot& slot) {
    const VkDevice vk_device = device_.GetDevice();
    const VmaAllocator allocator = device_.GetAllocator();

    for (uint32_t i = 0; i < kTlasCount; ++i) {
        if (slot.tlas[i] != VK_NULL_HANDLE) {
            vkDestroyAccelerationStructureKHR(vk_device, slot.tlas[i], nullptr);
            slot.tlas[i] = VK_NULL_HANDLE;
        }
        if (slot.tlas_buffer[i]) {
            vmaDestroyBuffer(allocator, slot.tlas_buffer[i], slot.tlas_allocation[i]);
            slot.tlas_buffer[i] = VK_NULL_HANDLE;
            slot.tlas_allocation[i] = VK_NULL_HANDLE;
        }
    }
    slot.current = 0;
    slot.instances_hash_valid = false;
    if (slot.instance_buffer) {
        vmaDestroyBuffer(allocator, slot.instance_buffer, slot.instance_allocation);
        slot.instance_buffer = VK_NULL_HANDLE;
        slot.instance_allocation = VK_NULL_HANDLE;
        slot.instance_mapped = nullptr;
        slot.instance_address = 0;
    }
    if (slot.scratch_buffer) {
        vmaDestroyBuffer(allocator, slot.scratch_buffer, slot.scratch_allocation);
        slot.scratch_buffer = VK_NULL_HANDLE;
        slot.scratch_allocation = VK_NULL_HANDLE;
        slot.scratch_address = 0;
    }
    slot.capacity = 0;
}

void RayTracingScene::EnsureCapacity(Slot& slot, uint32_t instance_count) {
    // The very first frame creates the structure even without instances: the Standard shader
    // always has the acceleration structure in its push descriptor, and an empty TLAS answers
    // every ray with "not committed", which is exactly "no shadow".
    const uint32_t wanted = std::max<uint32_t>(instance_count, 64);
    if (slot.capacity >= wanted && slot.tlas[0] != VK_NULL_HANDLE)
        return;

    // Recreating the slot's structure is safe here: FrameSync waited on this slot's fence in
    // BeginFrame, so the submission that last traced it has finished.
    TRY_PROFILE_SCOPE("RT.TlasResize");
    DestroySlot(slot);

    const VkDevice vk_device = device_.GetDevice();
    const VmaAllocator allocator = device_.GetAllocator();

    const VkDeviceSize instance_size = static_cast<VkDeviceSize>(wanted) * sizeof(VkAccelerationStructureInstanceKHR);

    VkBufferCreateInfo instance_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    instance_info.size = instance_size;
    instance_info.usage = VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR |
                          VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    instance_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    // The instance list is rewritten on the CPU every frame and read once by the build, so it
    // belongs in cached host memory. Two traps cost 6x each here, both measured on a 3050 with
    // resizable BAR: `AUTO` prefers device-local and lands in host-visible VRAM (~1.7 us per
    // instance — every store a PCIe write), and sequential-write access asks for write-combined
    // memory, which punishes the field-by-field fill of a 64-byte struct (~0.29 us per instance).
    // Random access is what this buffer actually is: VMA then picks host-cached memory.
    VmaAllocationCreateInfo instance_alloc{};
    instance_alloc.flags = VMA_ALLOCATION_CREATE_HOST_ACCESS_RANDOM_BIT | VMA_ALLOCATION_CREATE_MAPPED_BIT;
    instance_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_HOST;

    VmaAllocationInfo instance_alloc_info{};
    if (vmaCreateBuffer(allocator, &instance_info, &instance_alloc, &slot.instance_buffer, &slot.instance_allocation,
                        &instance_alloc_info) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Ray tracing: failed to create the TLAS instance buffer");
        return;
    }
    slot.instance_mapped = instance_alloc_info.pMappedData;
    slot.instance_address = BufferAddress(vk_device, slot.instance_buffer);

    VkAccelerationStructureGeometryInstancesDataKHR instances_data{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR};
    instances_data.arrayOfPointers = VK_FALSE;
    instances_data.data.deviceAddress = slot.instance_address;

    VkAccelerationStructureGeometryKHR geometry{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR};
    geometry.geometryType = VK_GEOMETRY_TYPE_INSTANCES_KHR;
    geometry.flags = VK_GEOMETRY_OPAQUE_BIT_KHR;
    geometry.geometry.instances = instances_data;

    VkAccelerationStructureBuildGeometryInfoKHR build_info{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR};
    build_info.type = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
    // The update bit is part of the structure's identity, not just of a build: the sizes below
    // and every later refit must agree with it.
    build_info.flags = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                       VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR;
    build_info.mode = VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    build_info.geometryCount = 1;
    build_info.pGeometries = &geometry;

    VkAccelerationStructureBuildSizesInfoKHR sizes{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR};
    vkGetAccelerationStructureBuildSizesKHR(vk_device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &build_info,
                                            &wanted, &sizes);

    VkBufferCreateInfo storage_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    storage_info.size = sizes.accelerationStructureSize;
    storage_info.usage =
        VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    storage_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VmaAllocationCreateInfo storage_alloc{};
    storage_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    for (uint32_t i = 0; i < kTlasCount; ++i) {
        if (vmaCreateBuffer(allocator, &storage_info, &storage_alloc, &slot.tlas_buffer[i], &slot.tlas_allocation[i],
                            nullptr) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "Ray tracing: failed to create the TLAS storage buffer");
            DestroySlot(slot);
            return;
        }

        VkAccelerationStructureCreateInfoKHR create_info{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR};
        create_info.buffer = slot.tlas_buffer[i];
        create_info.offset = 0;
        create_info.size = sizes.accelerationStructureSize;
        create_info.type = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;

        if (vkCreateAccelerationStructureKHR(vk_device, &create_info, nullptr, &slot.tlas[i]) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "Ray tracing: failed to create the TLAS");
            DestroySlot(slot);
            return;
        }
    }
    slot.current = 0;

    // The refit of a tree needs a scratch buffer of its own size, and that size is not the
    // build's: allocate for whichever is larger.
    const VkDeviceSize scratch_size = std::max(sizes.buildScratchSize, sizes.updateScratchSize);

    const VkDeviceSize scratch_alignment = ScratchAlignment(device_.GetPhysicalDevice());
    VkBufferCreateInfo scratch_info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    scratch_info.size = scratch_size + scratch_alignment - 1;
    scratch_info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    scratch_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VmaAllocationCreateInfo scratch_alloc{};
    scratch_alloc.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    if (vmaCreateBuffer(allocator, &scratch_info, &scratch_alloc, &slot.scratch_buffer, &slot.scratch_allocation,
                        nullptr) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Ray tracing: failed to create the TLAS scratch buffer");
        DestroySlot(slot);
        return;
    }
    slot.scratch_address = AlignUp(BufferAddress(vk_device, slot.scratch_buffer), scratch_alignment);

    slot.capacity = wanted;
}

void RayTracingScene::RecordBuild(VkCommandBuffer cmd, uint32_t frame_slot, eastl::span<const MeshDrawCall> draws) {
    if (!available_ || frame_slot >= kMaxFramesInFlight)
        return;

    // The editor renders the same world twice (editor camera, then game camera) from one
    // command buffer per frame. The top-level structure belongs to the frame, not to a scope,
    // so the first pass records the build and the second reuses it.
    if (cmd == last_build_cmd_)
        return;
    last_build_cmd_ = cmd;

    // The build is the frame's most expensive CPU command in a shadowed scene, so it is named
    // here rather than left inside the caller: whichever pass records it, this is the price.
    TRY_PROFILE_SCOPE("RT.TlasBuild");

    // Skinned meshes are skipped: a skinned mesh's device positions stay in the bind pose, and
    // a shadow that does not follow the animation is worse than no shadow.
    uint32_t instance_count = 0;
    for (const MeshDrawCall& draw : draws)
        if (draw.mesh && draw.mesh->blas.handle != VK_NULL_HANDLE && draw.joint_count == 0)
            ++instance_count;

    Slot& slot = slots_[frame_slot];
    EnsureCapacity(slot, instance_count);
    if (slot.tlas[0] == VK_NULL_HANDLE || slot.instance_mapped == nullptr)
        return;

    auto* instances = static_cast<VkAccelerationStructureInstanceKHR*>(slot.instance_mapped);
    uint32_t written = 0;
    // FNV over the bottom-level references in the order they are written. A refit is only
    // valid for the same instance list: the transforms may move (that is the point), but a
    // body spawning or dying changes which BLAS sits at which index and needs a full build.
    uint64_t hash = 1469598103934665603ull;
    {
        // Filling the instance list is the part that lives or dies by the buffer's memory type
        // (see the allocation below): field-by-field stores into the wrong heap cost more than
        // the build itself.
        TRY_PROFILE_SCOPE("RT.TlasFill");
        for (size_t draw_index = 0; draw_index < draws.size(); ++draw_index) {
            const MeshDrawCall& draw = draws[draw_index];
            if (!draw.mesh || draw.mesh->blas.handle == VK_NULL_HANDLE || draw.joint_count != 0)
                continue;

            VkAccelerationStructureInstanceKHR& instance = instances[written++];
            instance = VkAccelerationStructureInstanceKHR{};
            instance.transform = ToVkTransform(draw.model_matrix);
            // The slot in the frame's draw list, not the packed instance number: a pass that walks
            // the same list (the ray tracer) can address its per-draw table by the hit's custom
            // index without knowing which draws were skipped.
            instance.instanceCustomIndex = static_cast<uint32_t>(draw_index);
            instance.mask = 0xFF;
            instance.instanceShaderBindingTableRecordOffset = 0;
            // Face culling is disabled per instance: an occluder must block the shadow ray from
            // either side, otherwise a thin or inverted mesh leaks light under the surface.
            instance.flags =
                static_cast<VkGeometryInstanceFlagsKHR>(VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR);
            instance.accelerationStructureReference = draw.mesh->blas.address;

            hash = (hash ^ draw.mesh->blas.address) * 1099511628211ull;
        }
    }
    hash = (hash ^ written) * 1099511628211ull;

    // A rebuild only has to happen when the instance list itself changed; otherwise the tree
    // is refit against the new transforms. On the stress scene every body moves every frame,
    // so the refit is the path a real frame takes, and it is the cheaper half of the build.
    const bool refit = slot.instances_hash_valid && slot.instances_hash == hash;
    const uint32_t next = 1u - slot.current;
    slot.instances_hash = hash;
    slot.instances_hash_valid = true;

    VkAccelerationStructureGeometryInstancesDataKHR instances_data{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR};
    instances_data.arrayOfPointers = VK_FALSE;
    instances_data.data.deviceAddress = slot.instance_address;

    VkAccelerationStructureGeometryKHR geometry{VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR};
    geometry.geometryType = VK_GEOMETRY_TYPE_INSTANCES_KHR;
    geometry.flags = VK_GEOMETRY_OPAQUE_BIT_KHR;
    geometry.geometry.instances = instances_data;

    VkAccelerationStructureBuildGeometryInfoKHR build_info{
        VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR};
    build_info.type = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
    build_info.flags = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                       VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR;
    build_info.mode =
        refit ? VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR : VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    build_info.srcAccelerationStructure = refit ? slot.tlas[slot.current] : VK_NULL_HANDLE;
    build_info.dstAccelerationStructure = slot.tlas[next];
    build_info.geometryCount = 1;
    build_info.pGeometries = &geometry;
    build_info.scratchData.deviceAddress = slot.scratch_address;

    VkAccelerationStructureBuildRangeInfoKHR range{};
    range.primitiveCount = written;

    const VkAccelerationStructureBuildRangeInfoKHR* ranges[] = {&range};
    {
        TRY_PROFILE_SCOPE("RT.TlasRecord");
        vkCmdBuildAccelerationStructuresKHR(cmd, 1, &build_info, ranges);
    }
    // The frame traces the structure it just wrote: the previous one becomes the source of the
    // next refit, and `Tlas()` starts handing out this one.
    slot.current = next;

    // Shadow rays read the structure from the fragment stage of the draws that follow.
    VkMemoryBarrier2 barrier{VK_STRUCTURE_TYPE_MEMORY_BARRIER_2};
    barrier.srcStageMask = VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
    barrier.srcAccessMask = VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR;
    barrier.dstStageMask = VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
    barrier.dstAccessMask = VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR;

    VkDependencyInfo dependency{VK_STRUCTURE_TYPE_DEPENDENCY_INFO};
    dependency.memoryBarrierCount = 1;
    dependency.pMemoryBarriers = &barrier;
    vkCmdPipelineBarrier2(cmd, &dependency);
}

}  // namespace tryengine::graphics
