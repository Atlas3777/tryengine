#include "engine/graphics/ProceduralMesh.hpp"

#include <cmath>
#include <cstring>

#include "engine/core/Log.hpp"
#include "engine/graphics/DeferredGpuDelete.hpp"
#include "engine/graphics/FrameConfig.hpp"
#include "engine/graphics/MeshPacking.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/graphics/loaders/MeshLoader.hpp"

namespace tryengine::graphics {

namespace {

using resources::IndexFormat;
using resources::MeshAttributeFlags;
using resources::MeshHeader;

//! How long a mesh may go undrawn before it is freed. The GPU may still be executing the
//! command buffers of the previous frames, so one frame of slack is not enough.
constexpr uint64_t kGraceFrames = kMaxFramesInFlight + 1;

struct PackedMesh {
    MeshHeader header{};
    eastl::vector<uint8_t> position_bytes;
    eastl::vector<uint8_t> attribute_bytes;
    eastl::vector<uint8_t> index_bytes;
};

PackedMesh PackMesh(const ProceduralMeshData& data) {
    PackedMesh packed;
    MeshHeader& header = packed.header;
    header.vertex_count = static_cast<uint32_t>(data.positions.size());
    header.index_count = static_cast<uint32_t>(data.indices.size());
    header.attribute_flags = static_cast<MeshAttributeFlags>(static_cast<uint32_t>(MeshAttributeFlags::Normal) |
                                                             static_cast<uint32_t>(MeshAttributeFlags::TexCoord0));
    header.attribute_stride = static_cast<uint16_t>(CalculateAttributeBufferStride(header.attribute_flags));
    // The BLAS only accepts 16- and 32-bit indices, so there is no UInt8 case here.
    header.index_format = data.positions.size() <= 0xFFFFu ? IndexFormat::UInt16 : IndexFormat::UInt32;

    packed.position_bytes.resize(header.vertex_count * resources::GetPositionStride());
    packed.attribute_bytes.resize(header.vertex_count * header.attribute_stride);
    packed.index_bytes.resize(data.indices.size() * resources::GetIndexStride(header.index_format));

    for (uint32_t v = 0; v < header.vertex_count; ++v) {
        const das::float3& position = data.positions[v];
        float floats[3] = {position.x, position.y, position.z};
        std::memcpy(packed.position_bytes.data() + v * resources::GetPositionStride(), floats, sizeof(floats));

        for (int axis = 0; axis < 3; ++axis) {
            header.bbox_min[axis] = v == 0 ? floats[axis] : std::fmin(header.bbox_min[axis], floats[axis]);
            header.bbox_max[axis] = v == 0 ? floats[axis] : std::fmax(header.bbox_max[axis], floats[axis]);
        }

        uint8_t* dst = packed.attribute_bytes.data() + v * header.attribute_stride;
        if (!data.normals.empty()) {
            const das::float3& normal = data.normals[v];
            const float normal_floats[3] = {normal.x, normal.y, normal.z};
            PackNormalSNorm8x4(normal_floats, reinterpret_cast<int8_t*>(dst));
            dst += 4;
        }
        if (!data.uvs.empty()) {
            const das::float2& uv = data.uvs[v];
            const float uv_floats[2] = {uv.x, uv.y};
            PackUVHalf2(uv_floats, reinterpret_cast<uint16_t*>(dst));
        }
    }

    if (header.index_format == IndexFormat::UInt16) {
        auto* out = reinterpret_cast<uint16_t*>(packed.index_bytes.data());
        for (size_t i = 0; i < data.indices.size(); ++i)
            out[i] = static_cast<uint16_t>(data.indices[i]);
    } else {
        std::memcpy(packed.index_bytes.data(), data.indices.data(), packed.index_bytes.size());
    }
    return packed;
}

}  // namespace

ProceduralMeshCache::ProceduralMeshCache(VulkanDevice& device) : device_(device) {}

ProceduralMeshCache::~ProceduralMeshCache() {
    const VmaAllocator allocator = device_.GetAllocator();
    for (PendingUpload& pending : pending_)
        if (pending.staging_buffer != VK_NULL_HANDLE)
            vmaDestroyBuffer(allocator, pending.staging_buffer, pending.staging_allocation);
}

Mesh* ProceduralMeshCache::Get(uint64_t key, const ProceduralMeshData& data) {
    if (key == 0 || data.positions.empty() || data.indices.empty())
        return nullptr;

    if (auto it = by_key_.find(key); it != by_key_.end())
        return it->second.mesh.get();

    const PackedMesh packed = PackMesh(data);
    auto mesh = CreateMeshOnGpu(
        device_, packed.header, eastl::span<const uint8_t>(packed.position_bytes.data(), packed.position_bytes.size()),
        eastl::span<const uint8_t>(packed.attribute_bytes.data(), packed.attribute_bytes.size()),
        eastl::span<const uint8_t>(packed.index_bytes.data(), packed.index_bytes.size()));
    if (!mesh.has_value()) {
        LogError(LogCategory::Graphics, "Procedural mesh {}: {}", key, mesh.error().Message());
        return nullptr;
    }

    // A fresh entry counts as used now: the entity that asked for it draws it this frame.
    Entry entry{eastl::make_unique<Mesh>(eastl::move(*mesh)), last_purge_frame_};
    Mesh* raw = entry.mesh.get();
    by_key_.emplace(key, eastl::move(entry));
    key_by_mesh_.emplace(raw, key);
    return raw;
}

Mesh* ProceduralMeshCache::GetDeferred(uint64_t key, const ProceduralMeshData& data) {
    if (key == 0 || data.positions.empty() || data.indices.empty())
        return nullptr;

    if (auto it = by_key_.find(key); it != by_key_.end())
        return it->second.mesh.get();

    const PackedMesh packed = PackMesh(data);
    auto staged_result = CreateMeshStaged(
        device_, packed.header, eastl::span<const uint8_t>(packed.position_bytes.data(), packed.position_bytes.size()),
        eastl::span<const uint8_t>(packed.attribute_bytes.data(), packed.attribute_bytes.size()),
        eastl::span<const uint8_t>(packed.index_bytes.data(), packed.index_bytes.size()));
    if (!staged_result.has_value()) {
        LogError(LogCategory::Graphics, "Procedural mesh {}: {}", key, staged_result.error().Message());
        return nullptr;
    }
    StagedMeshUpload staged = eastl::move(*staged_result);

    Entry entry{eastl::make_unique<Mesh>(eastl::move(staged.mesh)), last_purge_frame_};
    Mesh* raw = entry.mesh.get();
    by_key_.emplace(key, eastl::move(entry));
    key_by_mesh_.emplace(raw, key);
    pending_.push_back(PendingUpload{.mesh = raw,
                                     .staging_buffer = staged.staging_buffer,
                                     .staging_allocation = staged.staging_allocation,
                                     .index_bytes = eastl::move(staged.index_bytes)});
    return raw;
}

void ProceduralMeshCache::RecordPendingUploads(VkCommandBuffer cmd) {
    if (pending_.empty())
        return;
    const VmaAllocator allocator = device_.GetAllocator();
    for (PendingUpload& pending : pending_) {
        MeshBlasBuildResources blas{};
        auto recorded =
            RecordMeshUpload(device_, cmd, *pending.mesh, pending.staging_buffer,
                             eastl::span<const uint8_t>(pending.index_bytes.data(), pending.index_bytes.size()), blas);
        if (!recorded.has_value())
            LogError(LogCategory::Graphics, "Procedural mesh upload failed: {}", recorded.error().Message());
        // The frame command buffer owns these now; they can go once its fence is signalled.
        DeferredGpuDelete::Instance().RetireMeshBuffer(allocator, pending.staging_buffer, pending.staging_allocation);
        DeferredGpuDelete::Instance().RetireMeshBuffer(allocator, blas.scratch_buffer, blas.scratch_allocation);
        DeferredGpuDelete::Instance().RetireMeshBuffer(allocator, blas.widened_index_buffer,
                                                       blas.widened_index_allocation);
        DeferredGpuDelete::Instance().RetireMeshBuffer(allocator, blas.staging_buffer, blas.staging_allocation);
        pending.staging_buffer = VK_NULL_HANDLE;
        pending.staging_allocation = VK_NULL_HANDLE;
    }
    pending_.clear();
}

void ProceduralMeshCache::Touch(const Mesh* mesh, uint64_t frame) {
    if (!mesh)
        return;
    const uint64_t key = KeyOf(mesh);
    if (key == 0)
        return;
    if (auto it = by_key_.find(key); it != by_key_.end())
        it->second.last_used_frame = frame;
}

void ProceduralMeshCache::Purge(uint64_t frame) {
    if (frame == last_purge_frame_)
        return;
    last_purge_frame_ = frame;

    eastl::vector<uint64_t> dead;
    for (auto& entry : by_key_)
        if (entry.second.last_used_frame + kGraceFrames < frame)
            dead.push_back(entry.first);
    for (const uint64_t key : dead) {
        auto it = by_key_.find(key);
        if (it == by_key_.end())
            continue;
        key_by_mesh_.erase(it->second.mesh.get());
        by_key_.erase(it);
    }
}

uint64_t ProceduralMeshCache::KeyOf(const Mesh* mesh) const {
    if (!mesh)
        return 0;
    auto it = key_by_mesh_.find(mesh);
    return it != key_by_mesh_.end() ? it->second : 0;
}

}  // namespace tryengine::graphics
