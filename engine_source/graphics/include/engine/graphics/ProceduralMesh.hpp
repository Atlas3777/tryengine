#pragma once

#include <EASTL/hash_map.h>
#include <EASTL/memory.h>
#include <EASTL/span.h>
#include <cstdint>
#include <daScript/misc/vectypes.h>

#include "engine/graphics/RuntimeTypes.hpp"

namespace tryengine::graphics {

class VulkanDevice;

//! CPU input of one runtime-generated mesh. Every generator produces this shape, so the
//! upload path is the same for a primitive, a cable and (later) a terrain chunk.
struct ProceduralMeshData {
    eastl::span<const das::float3> positions;
    eastl::span<const das::float3> normals;
    eastl::span<const das::float2> uvs;
    eastl::span<const uint32_t> indices;
};

//! Meshes generated at runtime, keyed by the generator's parameter hash.
//!
//! The cache is their only owner: `Get` uploads on first use, `Touch` marks a mesh as drawn
//! this frame, and `Purge` frees whatever nothing drew for a few frames. Entities carry only
//! the raw `Mesh*` in the runtime `MeshRef`, and the draw collection visits every entity each
//! frame, so "not drawn for a while" means "no one refers to it any more". This is the same
//! lifetime rule the render graph uses for its transient resources — no destroy hook needed,
//! and an edited mesh (a new key) is replaced by the next `Get` and collected here.
class ProceduralMeshCache {
public:
    explicit ProceduralMeshCache(VulkanDevice& device);
    ~ProceduralMeshCache();

    ProceduralMeshCache(const ProceduralMeshCache&) = delete;
    ProceduralMeshCache& operator=(const ProceduralMeshCache&) = delete;

    //! The mesh registered under `key`; uploaded from `data` the first time the key is seen.
    //! `data` is ignored for a hit. Synchronous: the call submits and waits, so it is for load
    //! time and editor-only geometry, not for a chunk rebuilt while the game runs.
    Mesh* Get(uint64_t key, const ProceduralMeshData& data);

    //! Same cache and key, but a miss only allocates and stages the mesh. The copies and the
    //! BLAS build join the next frame's command buffer via `RecordPendingUploads`, so a terrain
    //! LOD change never waits for the GPU and never drains the previous frame. The returned
    //! pointer must not be drawn before that call recorded the upload (the terrain does that
    //! before the render graph runs).
    Mesh* GetDeferred(uint64_t key, const ProceduralMeshData& data);

    //! Records every deferred upload into the frame command buffer, before its passes.
    void RecordPendingUploads(VkCommandBuffer cmd);

    //! Marks `mesh` as drawn in `frame`. Null is ignored.
    void Touch(const Mesh* mesh, uint64_t frame);

    //! Frees meshes not touched for `kMaxFramesInFlight + 1` frames. Idempotent per frame.
    void Purge(uint64_t frame);

    //! Key a cached mesh was uploaded with; 0 for a mesh that lives outside the cache.
    [[nodiscard]] uint64_t KeyOf(const Mesh* mesh) const;

private:
    struct Entry {
        eastl::unique_ptr<Mesh> mesh;
        uint64_t last_used_frame = 0;
    };

    struct PendingUpload {
        Mesh* mesh = nullptr;
        VkBuffer staging_buffer = VK_NULL_HANDLE;
        VmaAllocation staging_allocation = VK_NULL_HANDLE;
        eastl::vector<uint8_t> index_bytes;
    };

    VulkanDevice& device_;
    eastl::hash_map<uint64_t, Entry> by_key_;
    eastl::hash_map<const Mesh*, uint64_t> key_by_mesh_;
    eastl::vector<PendingUpload> pending_;
    uint64_t last_purge_frame_ = ~uint64_t{0};
};

}  // namespace tryengine::graphics
