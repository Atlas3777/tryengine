#pragma once

#include <cstddef>
#include <daScript/misc/vectypes.h>
#include <daScript/simulate/runtime_matrices.h>

#ifndef VK_NO_PROTOTYPES
#define VK_NO_PROTOTYPES
#endif
#include <volk.h>

#include "engine/graphics/RenderCommon.hpp"

// GPU blocks of the scene-draw pipeline. They are shared by every pass that draws the opaque
// object list (`DepthPrepass` fills depth and normals from the same table), so the layout has
// one owner instead of one copy per pass.
//
// Mirrors of the Slang side: `ObjectData` and `GeometryPointers` in
// engine_content/shader_modules/engine/geometry.slang, `FragmentData` in engine/opaque.slang
// and `DrawPushConstants` in engine/opaque.slang.
namespace tryengine::graphics {

struct GeometryPointers {
    VkDeviceAddress positions;   // BDA: array of float3, 12 bytes per vertex
    VkDeviceAddress attributes;  // BDA: packed attribute words
    uint32_t attribute_flags;    // MeshAttributeFlags bit mask
    uint32_t attribute_stride;   // full attribute block size per vertex, in bytes
};

struct alignas(16) GPUObjectData {
    das::float4x4 model;
    das::float4x4 prev_model;
    das::float4x4 normal_matrix;
    GeometryPointers pointers;
    VkDeviceAddress palette;  // BDA: skin palette, 0 for a rigid mesh
    VkDeviceAddress prev_palette;
    uint32_t joint_count;
    uint32_t _pad;
};

// Both pointer fields align the struct to 8, while `GeometryPointers` is 24 bytes rather than
// 16: two addresses and two uint32. The offsets below are the Slang ones, so the layout
// matches in full and not only up to the first mismatch.
static_assert(sizeof(GPUObjectData) == 240, "GPUObjectData size must match ObjectData in engine/geometry.slang");
static_assert(offsetof(GPUObjectData, prev_model) == 64);
static_assert(offsetof(GPUObjectData, normal_matrix) == 128);
static_assert(offsetof(GPUObjectData, pointers) == 192);
static_assert(offsetof(GPUObjectData, palette) == 216);
static_assert(offsetof(GPUObjectData, prev_palette) == 224);
static_assert(offsetof(GPUObjectData, joint_count) == 232);

struct alignas(16) FragmentDataGPU {
    VkDeviceAddress camera;  // BDA to CameraGPU
    VkDeviceAddress lights;  // BDA to the PointLightGPU array
    uint32_t light_count;
    uint32_t _pad[3];
    das::float4 ambient_color;
    das::float4 view_pos;
    DirectionalLightGPU sun;
    //! Negative mip bias while the scene is rendered below the target resolution. It sits at
    //! the tail past `sun` (offset 92), so its addition did not move any field a shader
    //! already reads.
    float mip_bias = 0.0f;
    //! Resolution of the render target in pixels. Screen-space effects of the material
    //! (ambient occlusion) address their textures by normalized screen coordinates.
    das::float2 screen_size;
    //! Padding that keeps `shadow` at the offset Slang gives it: `ShadowDataGPU` is 16-byte
    //! aligned here, and without these two floats the compiler would insert the gap anyway.
    float _tail[2] = {0.0f, 0.0f};
    //! Cascades of the sun's shadow map, filled by `OpaquePass` from what `CsmPass` fitted
    //! this frame. Zero `count` is the "no cascaded shadows" path of the material.
    ShadowDataGPU shadow;
    //! Atmosphere, weather and night sky of this frame, the same block the sky pass and the
    //! ray tracer read. A pointer keeps this block independent of the 52-byte sky layout; the
    //! tail padding is what makes the C++ size 16-byte aligned like the Slang one.
    SkySettings* sky = nullptr;
    das::float2 _sky_tail;
};

static_assert(sizeof(FragmentDataGPU) == 464, "FragmentDataGPU must match FragmentData in engine/opaque.slang");
static_assert(offsetof(FragmentDataGPU, mip_bias) == 92);
static_assert(offsetof(FragmentDataGPU, screen_size) == 96);
static_assert(offsetof(FragmentDataGPU, shadow) == 112);
static_assert(offsetof(FragmentDataGPU, sky) == 448);

struct PushConstants {
    VkDeviceAddress objects;   // BDA to the frame's GPUObjectData array
    VkDeviceAddress fragment;  // BDA to this frame's FragmentData
};

static_assert(sizeof(PushConstants) == 16, "PushConstants must match DrawPushConstants in engine/opaque.slang");

}  // namespace tryengine::graphics
