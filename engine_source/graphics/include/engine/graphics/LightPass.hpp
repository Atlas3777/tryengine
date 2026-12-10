#pragma once

#include <EASTL/vector.h>
#include <cstddef>
#include <daScript/daScript.h>

#include "engine/core/Engine.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

struct PointLightGPU {
    das::float4 position_radius;   // xyz = position, w = radius
    uint32_t color = 0xFFFFFFFFu;  // packed sRGB RGBA8
    float intensity = 0.0f;
};

// The lights live in a BDA array, so the C++ stride must equal Slang's natural struct size
// (24), not a padded 32.
static_assert(sizeof(PointLightGPU) == 24, "PointLightGPU must match PointLight");
static_assert(offsetof(PointLightGPU, color) == 16, "PointLight.color offset");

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
    PointLightGPU* points = reinterpret_cast<PointLightGPU*>(array->data);

    return eastl::vector<PointLightGPU>(points, points + array->size);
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