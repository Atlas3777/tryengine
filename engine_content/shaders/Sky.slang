// Procedural skybox: a full-screen triangle that reconstructs the view ray per pixel and
// shades a gradient plus the sun disc. There is no texture asset behind it — the sky follows
// the scene's directional light, so moving the sun moves the disc.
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

struct SkyPushConstants
{
    SkyCamera*        camera;
    DirectionalLight* sun;
    float2            screenSize;
    float2            _pad;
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

// The gradient constants and the sun disc come from engine.sky: the standard material takes
// the same model as ambient light and the ray tracer evaluates it for escaping rays.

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

    // Gradient plus the visible disc; the halo keeps the disc from looking pasted on.
    float3 sky = SkyGradient(direction);

    // `direction.xyz` points toward the light; without a directional light the disc is simply
    // not drawn.
    if (pc.sun->direction.w > 0.5f) {
        float3 toLight = normalize(pc.sun->direction.xyz);
        float3 radiance = UnpackColorRgb(pc.sun->color) * saturate(pc.sun->intensity);
        sky += SkyDisc(direction, toLight, radiance) + SkyGlow(direction, toLight, radiance);
    }

    output.color = float4(sky, 1.0f);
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
