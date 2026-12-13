#pragma once

#include <EASTL/vector.h>
#include <algorithm>
#include <cstddef>
#include <daScript/daScript.h>

#include "engine/core/Engine.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/PackedColor.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

//! One point light as the script authors it (mirrors `PointLightGPU` in `Render.das`): 24 bytes,
//! no padding. `position_radius.w` is the reach in meters.
struct ScriptPointLight {
    das::float4 position_radius;   // xyz = position, w = radius
    uint32_t color = 0xFFFFFFFFu;  // packed sRGB RGBA8
    float intensity = 0.0f;
};

//! One point light as the shading reads it.
//!
//! Two things are precomputed because they do not depend on the fragment: the reach is stored
//! inverted and squared (the shader's only use of it is the `(d/r)^2` window), and the colour
//! is decoded from sRGB and multiplied by the intensity (the shader's loop would otherwise run
//! three `pow` calls per light per pixel).
struct PointLightGPU {
    das::float4 position_inv_radius2;  // xyz = position, w = 1 / max(radius, 0.05)^2
    das::float4 radiance;              // linear colour * intensity, rgb
};

static_assert(sizeof(PointLightGPU) == 32, "PointLightGPU must match PointLight in engine/opaque.slang");

// The script-side struct keeps its own 24-byte stride (it is mirrored by `Render.das`); the
// GPU struct above is built from it, so the two are free to differ.
static_assert(sizeof(ScriptPointLight) == 24, "ScriptPointLight must match PointLightGPU in Render.das");
static_assert(offsetof(ScriptPointLight, color) == 16, "PointLight.color offset");

struct LightPass {
    RGResourceHandle buffer;
    eastl::span<const PointLightGPU> point_lights_queue;
};

inline eastl::vector<PointLightGPU> CollectLight(core::Engine& engine) {
    auto result = engine.Get<core::ScriptSystem>().SimpleReturnUnsafe<"get_lights", das::Array*>();
    // No script context (loading / failed first load) is not an error worth a log line per
    // frame: the frame simply has no point lights.
    if (!result.has_value() || *result == nullptr)
        return {};

    const auto array = *result;
    const auto* points = reinterpret_cast<const ScriptPointLight*>(array->data);

    eastl::vector<PointLightGPU> lights;
    lights.reserve(array->size);
    for (size_t i = 0; i < array->size; ++i) {
        // The floor is the shader's old `max(radius, 0.05)`: baked in here, it keeps a light
        // authored with a zero reach from dividing by zero.
        const float radius = std::max(points[i].position_radius.w, 0.05f);
        const auto linear = UnpackColorSrgb(points[i].color);
        lights.push_back(
            PointLightGPU{.position_inv_radius2 = das::float4(points[i].position_radius.x, points[i].position_radius.y,
                                                              points[i].position_radius.z, 1.0f / (radius * radius)),
                          .radiance = das::float4(linear[0] * points[i].intensity, linear[1] * points[i].intensity,
                                                  linear[2] * points[i].intensity, 1.0f)});
    }
    return lights;
}

//! The scene's one directional light. No script context or no component is a zeroed block,
//! which both the shading and the sky treat as "no sun".
inline DirectionalLightGPU CollectDirectionalLight(core::Engine& engine) {
    auto result = engine.Get<core::ScriptSystem>().SimpleReturnUnsafe<"get_directional_light", DirectionalLightGPU*>();
    if (!result.has_value() || *result == nullptr) {
        DirectionalLightGPU none{};
        none.direction = das::float4(0.0f, 0.0f, 0.0f, 0.0f);
        none.color = 0u;
        none.intensity = 0.0f;
        none.cast_shadows = 0.0f;
        return none;
    }
    return **result;
}

}  // namespace tryengine::graphics