// Procedural skybox: a full-screen triangle that reconstructs the view ray per pixel and
// shades a gradient plus the sun disc. There is no texture asset behind it — the sky follows
// the scene's directional light, so moving the sun moves the disc.
//
// The pass draws after the opaque pass with the depth test on: a fragment writes the far
// depth, so every pixel that already holds geometry fails the test and the sky only reaches
// the background. Nothing here is a mesh material.

import engine.common;

// Fullscreen pass, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// Mirrors SkyCameraGPU in SkyPass.cpp. The inverses are precomputed because every pixel needs
// them and a 4x4 inverse per fragment is pure waste.
struct SkyCamera
{
    float4x4 view;
    float4x4 proj;
    float4x4 viewInverse;
    float4x4 projInverse;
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
    float4 color : SV_Target;
    float  depth : SV_Depth;
};

// Zenith and horizon of a clear day. The ground colour only shows through when no geometry
// covers the lower half of the view, which is what an empty level looks like.
static const float3 ZENITH_COLOR  = float3(0.10f, 0.28f, 0.66f);
static const float3 HORIZON_COLOR = float3(0.62f, 0.73f, 0.88f);
static const float3 GROUND_COLOR  = float3(0.16f, 0.15f, 0.14f);

// Angular radii of the sun's disc: the inner one is the visible disc, the outer one feathers
// its edge.
static const float SUN_INNER_ANGLE = 0.008f;
static const float SUN_OUTER_ANGLE = 0.022f;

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

    // Gradient: the zenith is deepest, the horizon is pale, and the transition is compressed
    // near the horizon the way the atmosphere does it.
    float up = saturate(direction.z);
    float3 sky = lerp(HORIZON_COLOR, ZENITH_COLOR, pow(up, 0.45f));

    // The lower hemisphere is a haze that darkens toward the ground.
    if (direction.z < 0.0f)
        sky = lerp(HORIZON_COLOR, GROUND_COLOR, saturate(-direction.z * 5.0f));

    // The sun. `direction.xyz` points toward the light; without a directional light the disc
    // is simply not drawn.
    if (pc.sun->direction.w > 0.5f) {
        float3 toLight = normalize(pc.sun->direction.xyz);
        float  cosAngle = dot(direction, toLight);

        // smoothstep on a decreasing cos: the outer angle gives the smaller cosine, so it is
        // edge0 and the soft core stays at the centre.
        float disc = smoothstep(cos(SUN_OUTER_ANGLE), cos(SUN_INNER_ANGLE), cosAngle);
        // A wide halo, so the disc does not look pasted on.
        float halo = pow(saturate(cosAngle), 96.0f);

        float  intensity = saturate(pc.sun->colorIntensity.w);
        float3 radiance = pc.sun->colorIntensity.rgb * intensity;
        sky += radiance * (disc * 2.0f + halo * 0.3f);
    }

    output.color = float4(sky, 1.0f);
    // The far depth: fragments where geometry was drawn are behind their own depth and are
    // rejected by the depth test, so the sky never paints over an object.
    output.depth = 1.0f;
    return output;
}
