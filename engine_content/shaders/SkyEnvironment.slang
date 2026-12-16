// Precomputes the sky radiance the raster material shaders sample for their ambient specular.
//
// It is the same `SkyRadiance` the materials used to call per pixel, evaluated at the pixels of
// a small equirectangular map once per frame. The visible sky keeps its own shader: this pass
// only feeds the environment lookup, so the picture does not depend on it being drawn.
//
// Fullscreen pass, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

import engine.color;
import engine.common;
import engine.sky;

// Mirrors SkyEnvironmentPushConstants in SkyEnvironmentPass.cpp.
struct SkyEnvironmentPushConstants
{
    SkySettings* sky;
    DirectionalLight* sun;
    float2 size;
};

[vk::push_constant] SkyEnvironmentPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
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
float4 fsMain(float4 position : SV_Position) : SV_Target0
{
    float2 uv = position.xy / pc.size;
    float azimuth = (uv.x - 0.5) * 2.0 * 3.14159265358979;
    float elevation = (0.5 - uv.y) * 3.14159265358979;
    float cosElevation = cos(elevation);
    float3 direction = float3(cosElevation * sin(azimuth), cosElevation * cos(azimuth), sin(elevation));

    SkySettings sky = *pc.sky;
    bool hasSun = pc.sun->direction.w > 0.5;
    float3 toLight = hasSun ? normalize(pc.sun->direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = UnpackColorRgb(pc.sun->color) * pc.sun->intensity;

    // The same single-layer cloud proxy and atmosphere step count the material's ambient
    // specular used: the look stays the same, only the number of pixels evaluating it changes.
    return float4(SkyRadiance(sky, direction, toLight, sunRadiance, 3), 1.0);
}
