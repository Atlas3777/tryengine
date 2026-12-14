// Procedural skybox: a full-screen triangle that reconstructs the view ray per pixel and
// shades the shared atmosphere from `engine.sky`, with its sun disc. There is no texture asset
// behind it — the sky follows the scene's directional light, so moving the sun moves the disc.
//
// The pass draws after the opaque pass with the depth test on: a fragment writes the far
// depth, so every pixel that already holds geometry fails the test and the sky only reaches
// the background. Nothing here is a mesh material.

import engine.color;
import engine.common;
import engine.sky;

// Fullscreen pass, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// Mirrors SkyCameraGPU in SkyPass.cpp. The inverses are precomputed because every pixel needs
// them and a 4x4 inverse per fragment is pure waste.
struct SkyCamera
{
    float4x4 view;
    // Projection with this frame's sub-pixel jitter: the ray direction comes from its inverse,
    // so the background moves with the geometry instead of sitting still under it.
    float4x4 proj;
    float4x4 viewInverse;
    float4x4 projInverse;
    // The same projection without the jitter, for the motion vector: NGX adds the jitter back
    // itself, so a vector that already contains it is counted twice.
    float4x4 viewProj;
    // Projection of the previous frame, for the sky's own motion vectors. The sky is the
    // background of the same colour target the upscaler reads, and without a vector of its
    // own it would stay where it was while the camera turns.
    float4x4 prevViewProj;
    float3   position;
    float    _pad;
};

//! Atmosphere, weather, night sky and aurora of the scene, mirrored by `SkySettings` in
//! RenderSettings.hpp. A pointer rather than an inline block: the same layout is read by the
//! material and the ray tracer, and one pointer keeps all three shaders out of its way.
struct SkyPushConstants
{
    SkyCamera*        camera;
    DirectionalLight* sun;
    SkySettings*      sky;
    float2            screenSize;
};

[vk::push_constant] SkyPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    float4 color  : SV_Target0;
    // Previous minus current clip position of the same direction, in NDC (see screenMotion).
    float2 motion : SV_Target1;
};

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    // One triangle covering the screen: (0,0) -> (-1,-1), (2,0) -> (3,-1), (0,2) -> (-1,3).
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 1.0, 1.0);
    return output;
}

[shader("fragment")]
FSOutput fsMain(float4 position : SV_Position)
{
    FSOutput output;

    float2 ndc = position.xy / pc.screenSize * 2.0 - 1.0;
    float4 farView = mul(float4(ndc, 1.0, 1.0), pc.camera->projInverse);
    float4 farWorld = mul(farView / farView.w, pc.camera->viewInverse);

    float3 origin = pc.camera->position;
    float3 direction = normalize(farWorld.xyz / farWorld.w - origin);

    SkySettings sky = *pc.sky;
    // `direction.xyz` points toward the light. Without a directional light the scene is a
    // night sky: no sun disc, but stars, the moon and the aurora are still there.
    bool hasSun = pc.sun->direction.w > 0.5f;
    float3 toLight = hasSun ? normalize(pc.sun->direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = UnpackColorRgb(pc.sun->color) * pc.sun->intensity;

    float3 color = SkyRadianceClear(sky, direction, toLight, sunRadiance, 12);
    if (hasSun)
        color += SkyDisc(sky, direction, toLight, sunRadiance);

    output.color = float4(color, 1.0f);
    // A point at infinity: w = 0 drops the camera translation out and leaves only rotation,
    // which is the whole motion of the sky.
    float4 directionH = float4(direction, 0.0);
    float4 curClip = mul(directionH, pc.camera->viewProj);
    output.motion = screenMotion(curClip, mul(directionH, pc.camera->prevViewProj));
    // No SV_Depth write: the vertex stage already emits `z == w` (the far plane), so the
    // hardware depth test keeps the sky only where the opaque pass left the buffer at 1.0.
    // Emitting SV_Depth would be the same value, but a shader that writes depth disables
    // early-Z — every covered pixel would run this shader, including the geometry in front of
    // it, and the sky pass cost the whole frame instead of the background.
    return output;
}
