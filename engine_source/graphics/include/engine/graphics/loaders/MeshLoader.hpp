#pragma once

#include <EASTL/span.h>
#include <EASTL/vector.h>
#include <cstring>
#include <vk_mem_alloc.h>
#include <volk.h>

#include "../../../../../resources/include/engine/resources/binary/MeshBinary.hpp"
#include "engine/async/GlobalExecutors.hpp"
#include "engine/async/Task.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace tryengine::graphics {

TRY_INLINE VkIndexType IndexFormat(const resources::IndexFormat format) {
    if (format == resources::IndexFormat::UInt16)
        return VK_INDEX_TYPE_UINT16;
    if (format == resources::IndexFormat::UInt32)
        return VK_INDEX_TYPE_UINT32;
    if (format == resources::IndexFormat::UInt8)
        return VK_INDEX_TYPE_UINT8;
    TRY_ASSERT(false, "Invalid index format");
    return VK_INDEX_TYPE_NONE_KHR;
}

//! Uploads parsed geometry into a new mesh: buffers, the staging copy and the ray-query BLAS,
//! all in one submit that is waited on before returning. Main thread only.
//!
//! This is the single synchronous upload path: `MeshLoader` feeds it artifact bytes and
//! `ProceduralMeshCache` feeds it generator output, so a runtime mesh is exactly as resident
//! (and as traceable) as an imported one.
Result<Mesh> CreateMeshOnGpu(VulkanDevice& device, const resources::MeshHeader& header,
                             eastl::span<const uint8_t> position_data, eastl::span<const uint8_t> attribute_data,
                             eastl::span<const uint8_t> index_data);

//! The CPU half of an upload: GPU buffers allocated, vertex/index bytes copied into a mapped
//! staging buffer. The GPU half is `RecordMeshUpload`, which records the copies and the BLAS
//! build into a command buffer the caller already owns. This split is what lets a rebuilt
//! terrain chunk join the frame command buffer instead of submitting and waiting on its own
//! (a wait would drain the previous frame and stall the main thread for milliseconds).
struct StagedMeshUpload {
    Mesh mesh;
    VkBuffer staging_buffer = VK_NULL_HANDLE;
    VmaAllocation staging_allocation = VK_NULL_HANDLE;
    //! Kept for the BLAS build: small meshes have UInt8 indices, which the AS builder widens.
    eastl::vector<uint8_t> index_bytes;
};

Result<StagedMeshUpload> CreateMeshStaged(VulkanDevice& device, const resources::MeshHeader& header,
                                          eastl::span<const uint8_t> position_data,
                                          eastl::span<const uint8_t> attribute_data,
                                          eastl::span<const uint8_t> index_data);

//! Records the staging copies and the BLAS build for a mesh already created by
//! `CreateMeshStaged`. The caller keeps the staging buffer and the returned BLAS resources
//! alive until the command buffer has finished.
Result<void> RecordMeshUpload(VulkanDevice& device, VkCommandBuffer cmd, Mesh& mesh, VkBuffer staging_buffer,
                              eastl::span<const uint8_t> index_bytes, MeshBlasBuildResources& out_resources);

class MeshLoader {
public:
    explicit MeshLoader(VulkanDevice& device) : device_(device) {}

    async::Task<Mesh> Parse(eastl::span<const uint8_t> raw_bytes) {
        auto unpack_res = resources::MeshBinary::Unpack(raw_bytes);
        if (!unpack_res.has_value())
            co_return LogAndMakeError("Failed to load mesh: {}", unpack_res.error().Message());

        const auto& [header, position_data, attribute_data, index_data] = *unpack_res;

        // GPU buffers, the staging copy and the BLAS are built on the main thread; only the
        // byte parsing above is allowed to run on a worker.
        co_await async::ExecutorSwitch{async::MainThread()};

        auto mesh = CreateMeshOnGpu(device_, header, position_data, attribute_data, index_data);
        if (!mesh.has_value())
            co_return LogAndMakeError("Failed to create mesh: {}", mesh.error().Message());

        co_return eastl::move(*mesh);
    }

private:
    VulkanDevice& device_;
};

}  // namespace tryengine::graphics
