#pragma once

#include <EASTL/span.h>

#include "engine/graphics/RenderCommon.hpp"

namespace tryengine::graphics {

struct Mesh;
struct Material;

struct MeshDrawCall {
    das::float4x4 model_matrix;
    //! Где этот объект был в предыдущем кадре. Разница двух матриц и есть то, что видит
    //! кадр-апскейлер: поза, которую глаз видел, а не предыдущий логический шаг.
    das::float4x4 prev_model_matrix;
    const Mesh* mesh = nullptr;
    const Material* material = nullptr;
    uint64_t sorting_key = 0;
    uint64_t entity_id;

    // Skin palette in world space: `joint_count` matrices that already place the vertices,
    // so a skinned draw carries an identity model matrix. Empty for a rigid mesh.
    const das::float4x4* palette = nullptr;
    //! Та же палитра, какой её нарисовал прошлый кадр; null, если истории ещё нет.
    const das::float4x4* prev_palette = nullptr;
    uint32_t joint_count = 0;
    //! Generated terrain chunk: drawn by the same opaque pass, but its own GPU-time segment
    //! ("Terrain") so the profiler separates its cost from the rest of the scene.
    bool terrain = false;
};

//! What the frame's top-level acceleration structure is built from, published by the pass that
//! collects the scene (`OpaquePass::Collect`) for the pass that builds the structure.
//!
//! `needed` says whether anything will actually trace a ray this frame: the sun's shadow ray
//! is traced per fragment only while `cast_shadows` is set, and the editor's tracer asks for it
//! on its own. Without a consumer the structure is not rebuilt — a stale (or, on the first
//! frames, still unavailable) handle is enough for the draws that merely bind it.
struct TlasBuildRequest {
    eastl::span<const MeshDrawCall> draws;
    bool needed = false;
};

//! The subset of the frame's draws that intersects the camera frustum. The depth prepass and
//! the opaque pass rasterize this list; the TLAS keeps the full one because a shadow caster
//! behind the camera can still shadow something it sees.
struct RasterDrawRequest {
    eastl::span<const MeshDrawCall> draws;
};

}  // namespace tryengine::graphics
