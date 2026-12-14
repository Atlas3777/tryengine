// Procedural volumetric cloud deck: a fullscreen pass that ray-marches the slab in
// `engine.sky` at half the render resolution and writes premultiplied light plus transmittance
// for `Sky.slang` to composite over the atmosphere.
//
// The pass is deliberately independent of scene depth: it shades every pixel, including the
// ones covered by geometry, so a sky pixel can bilinearly sample the deck without bleeding the
// silhouette of the foreground into the cloud. The sky pass is still depth-tested and only
// reads this map where the background survived.

import engine.common;
import engine.color;
import engine.sky;

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// The previous frame's cloud map at the same half resolution: rgb is premultiplied light, a is
// transmittance. It is the accumulation target that turns the per-frame jitter of the march
// into a smooth result without borrowing the noisy TAA path.
[[vk::binding(0, 0)]]
Sampler2D cloud_history;

struct CloudCamera
{
    float4x4 view;
    float4x4 viewInverse;
    float4x4 projInverse;
    float4x4 viewProj;
    float4x4 prevViewProj;
    float3   position;
    float    _pad;
};

struct CloudPushConstants
{
    CloudCamera*      camera;
    DirectionalLight* sun;
    SkySettings*      sky;
    float2            screenSize;
    float             frameIndex;
    float             historyValid;
};

[vk::push_constant] CloudPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    // rgb = light scattered by the deck, a = transmittance through it.
    float4 color : SV_Target0;
    // Linear view depth of the first visible cloud, compared against the scene depth by the
    // composite pass so a mountain or an object in front still occludes the deck.
    float  depth : SV_Target1;
};

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 1.0, 1.0);
    return output;
}

[shader("fragment")]
FSOutput fsMain(float4 position : SV_Position)
{
    // Build the view ray exactly as `Sky.slang` does; the two passes reconstruct the same
    // direction at different resolutions, which is what lets the sky sample this map by UV.
    float2 ndc = position.xy / pc.screenSize * 2.0 - 1.0;
    float4 farView = mul(float4(ndc, 1.0, 1.0), pc.camera->projInverse);
    float4 farWorld = mul(farView / farView.w, pc.camera->viewInverse);
    float3 origin = pc.camera->position;
    float3 direction = normalize(farWorld.xyz / farWorld.w - origin);

    SkySettings sky = *pc.sky;
    bool hasSun = pc.sun->direction.w > 0.5;
    float3 toLight = hasSun ? normalize(pc.sun->direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = hasSun ? UnpackColorRgb(pc.sun->color) * pc.sun->intensity : float3(0.0, 0.0, 0.0);

    // The march offset moves every frame; the history resolves it into a clean deck. On the
    // first frame there is nothing to accumulate yet, so a centred offset starts from the
    // smooth (slightly banded) image instead of a noisy one.
    float seed = 0.5;
    if (pc.historyValid > 0.5)
    {
        float noise = frac(52.9829189 * frac(dot(position.xy, float2(0.06711056, 0.00583715))));
        seed = frac(noise + float(pc.frameIndex) * 0.61803398875);
    }

    SkyCloudSample cloud =
        SkyCloudVolume(sky, origin, direction, toLight, sunRadiance, pc.camera->view, 40, seed);

    float4 current = float4(cloud.color, cloud.transmittance);
    if (pc.historyValid > 0.5)
    {
        // Clouds live at a finite height, but rotation dominates the motion; the sky-style
        // direction reprojection is what keeps the history registered while the camera turns.
        float4 prevClip = mul(float4(direction, 0.0), pc.camera->prevViewProj);
        if (abs(prevClip.w) > 1.0e-6)
        {
            float2 prevUv = prevClip.xy / prevClip.w * 0.5 + 0.5;
            if (prevUv.x >= 0.0 && prevUv.x <= 1.0 && prevUv.y >= 0.0 && prevUv.y <= 1.0)
            {
                float4 history = cloud_history.Sample(prevUv);
                current = lerp(history, current, 0.10);
            }
        }
    }

    FSOutput output;
    output.color = current;
    output.depth = cloud.depth;
    return output;
}
