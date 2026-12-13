#pragma once

#ifndef VK_NO_PROTOTYPES
#define VK_NO_PROTOTYPES
#endif

#include <EASTL/span.h>
#include <EASTL/vector.h>
#include <vk_mem_alloc.h>
#include <volk.h>

#include "engine/core/Result.hpp"
#include "engine/graphics/FrameConfig.hpp"
#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/RuntimeTypes.hpp"

namespace tryengine::graphics {

class VulkanDevice;

//! Resources the caller must keep alive until the command buffer that built the BLAS finished,
//! then release through FreeMeshBlasBuildResources. The acceleration structure itself is owned
//! by the Mesh (`Mesh::blas`) and destroyed with it.
struct MeshBlasBuildResources {
    VkBuffer scratch_buffer = VK_NULL_HANDLE;
    VmaAllocation scratch_allocation = VK_NULL_HANDLE;
    //! Set when the source index buffer is UInt8: acceleration structures only accept UInt16
    //! and UInt32 indices, so the mesh's indices are widened into this temporary buffer.
    VkBuffer widened_index_buffer = VK_NULL_HANDLE;
    VmaAllocation widened_index_allocation = VK_NULL_HANDLE;
    VkBuffer staging_buffer = VK_NULL_HANDLE;
    VmaAllocation staging_allocation = VK_NULL_HANDLE;
};

//! Records a bottom-level acceleration structure build for one mesh into `cmd` and fills
//! `mesh.blas`. Positions are read through their BDA and the mesh's index buffer is used as
//! is; `mesh.vertex_count` bounds the BLAS's vertex range. `index_bytes` is the authored index
//! data on the CPU and is only touched for UInt8 meshes.
tryengine::Result<void> RecordMeshBlasBuild(VulkanDevice& device, VkCommandBuffer cmd, Mesh& mesh,
                                            eastl::span<const uint8_t> index_bytes,
                                            MeshBlasBuildResources& out_resources);

//! Releases the scratch/widened-index/staging buffers of a build. Call after the GPU finished
//! the command buffer that recorded it (the mesh loader waits on its fence before this).
void FreeMeshBlasBuildResources(VmaAllocator allocator, MeshBlasBuildResources& resources);

//! The frame's triangle scene for VK_KHR_ray_query, and the one place that rebuilds it.
//!
//! One top-level acceleration structure exists per frame in flight: the instance list changes
//! every frame, and a structure that the GPU is still tracing cannot be rebuilt. Meshes bring
//! their own bottom-level structure (built once when the mesh loads); this system only gathers
//! their device addresses and world transforms. Only rigid meshes are instanced — a skinned
//! mesh's positions live in its bind pose, so its shadow would not follow the animation.
class RayTracingScene {
public:
    explicit RayTracingScene(VulkanDevice& device);
    ~RayTracingScene();

    RayTracingScene(const RayTracingScene&) = delete;
    RayTracingScene& operator=(const RayTracingScene&) = delete;

    //! False on a device without VK_KHR_ray_query: the pass and the editor tracer must not ask
    //! for a structure, because the build would call acceleration-structure entry points that
    //! were never enabled.
    [[nodiscard]] bool Available() const {
        return available_;
    }

    //! Records the top-level build for this command buffer. Both render scopes of the editor
    //! share one command buffer per frame and one scene, so the build is recorded by the first
    //! pass that asks for it and skipped for the second (`cmd` is the frame's command buffer).
    void RecordBuild(VkCommandBuffer cmd, uint32_t frame_slot, eastl::span<const MeshDrawCall> draws);

    //! The structure to bind as a push descriptor for `frame_slot`, or VK_NULL_HANDLE before
    //! the first build.
    [[nodiscard]] VkAccelerationStructureKHR Tlas(uint32_t frame_slot) const {
        return frame_slot < kMaxFramesInFlight ? slots_[frame_slot].tlas[slots_[frame_slot].current] : VK_NULL_HANDLE;
    }

private:
    //! Two structures, because an update cannot be recorded in place: the frame that refits
    //! reads the previous one and writes the other, then the slot swaps which is current.
    static constexpr uint32_t kTlasCount = 2;

    struct Slot {
        VkAccelerationStructureKHR tlas[kTlasCount] = {VK_NULL_HANDLE, VK_NULL_HANDLE};
        VkBuffer tlas_buffer[kTlasCount] = {VK_NULL_HANDLE, VK_NULL_HANDLE};
        VmaAllocation tlas_allocation[kTlasCount] = {VK_NULL_HANDLE, VK_NULL_HANDLE};
        uint32_t current = 0;

        VkBuffer instance_buffer = VK_NULL_HANDLE;
        VmaAllocation instance_allocation = VK_NULL_HANDLE;
        VkDeviceAddress instance_address = 0;
        void* instance_mapped = nullptr;

        VkBuffer scratch_buffer = VK_NULL_HANDLE;
        VmaAllocation scratch_allocation = VK_NULL_HANDLE;
        VkDeviceAddress scratch_address = 0;

        //! Which draws the current structure was built from: the same list in the same order
        //! means the update mode can refit it instead of rebuilding. The transform of an
        //! instance is free to change — that is exactly what a refit is for.
        uint64_t instances_hash = 0;
        bool instances_hash_valid = false;

        uint32_t capacity = 0;
    };

    void EnsureCapacity(Slot& slot, uint32_t instance_count);
    void DestroySlot(Slot& slot);

    VulkanDevice& device_;
    bool available_ = false;
    Slot slots_[kMaxFramesInFlight];
    VkCommandBuffer last_build_cmd_ = VK_NULL_HANDLE;
};

}  // namespace tryengine::graphics
