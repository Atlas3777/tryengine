#pragma once

#include <daScript/misc/vectypes.h>
#include <daScript/simulate/runtime_matrices.h>

#include "RuntimeTypes.hpp"

namespace tryengine::graphics {

struct CameraData {
    das::float4x4 view;
    das::float4x4 proj;
    das::float3 position;
};

struct alignas(16) CameraGPU {
    das::float4x4 view;
    das::float4x4 proj;
};

struct AmbientSettings {
    das::float4 ambient_color{0.05f, 0.05f, 0.08f, 1.0f};
    das::float4 clear_color{0.1f, 0.1f, 0.12f, 1.0f};
};

//! The scene's directional light (the sun). Mirrors [cpp_layout] DirectionalLightC in
//! tryengine/render/Render.das. `direction.xyz` points from the surface toward the light, so
//! it is the shading vector L itself; `direction.w == 0` means the scene has no sun and both
//! the shading and the sky skip it.
struct alignas(16) DirectionalLightGPU {
    das::float4 direction;        // xyz = unit vector toward the light, w = present
    das::float4 color_intensity;  // rgb = colour, w = intensity
    das::float4 params;           // x = cast shadows, rest unused
};

static_assert(sizeof(DirectionalLightGPU) == 48, "DirectionalLightGPU must match DirectionalLightC");

struct GlobalLight {
    das::float4 ambient_color;
    das::float4 view_pos;
};

}  // namespace tryengine::graphics
