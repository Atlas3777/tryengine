#pragma once

#include "engine/graphics/RenderCommon.hpp"

namespace tryengine::graphics {

struct Mesh;
struct Material;

struct MeshDrawCall {
    das::float4x4 model_matrix;
    const Mesh* mesh = nullptr;
    const Material* material = nullptr;
    uint64_t sorting_key = 0;
    uint64_t entity_id;

    // Skin palette in world space: `joint_count` matrices that already place the vertices,
    // so a skinned draw carries an identity model matrix. Empty for a rigid mesh.
    const das::float4x4* palette = nullptr;
    uint32_t joint_count = 0;
};

}  // namespace tryengine::graphics
