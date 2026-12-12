// Bilateral blur of the half-resolution SSAO, over the raw result of `Ssao.slang`.
//
// The 16-sample hemisphere leaves per-pixel noise; the blur kernel is small and weighted by
// the linear view depth stored next to the occlusion, so a sample from the other side of a
// silhouette is rejected instead of smeared over it. The depth rides in the raw AO target, so
// this pass reads one texture, not two. The opaque pass then samples the result with a linear
// sampler, which is the upsample: AO has no edges sharp enough to need more.
//
// Fullscreen pass, not a mesh material.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

struct BlurPushConstants
{
    float2 targetSize;      // half-resolution target, in pixels
    float  depthThreshold;  // meters of view depth a neighbor may differ by
    float  _pad;
};

[vk::push_constant] BlurPushConstants pc;

// r = occlusion, g = linear view depth. The background was written as (1, 1e4).
[[vk::binding(0, 0)]]
Sampler2D aoMap;

struct VSOutput
{
    float4 position : SV_Position;
};

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return output;
}

[shader("fragment")]
float4 fsMain(VSOutput input) : SV_Target
{
    float2 uv = input.position.xy / pc.targetSize;
    float2 center = aoMap.SampleLevel(uv, 0).rg;

    // Background: keep it unoccluded and let the material's AO fetch stay white.
    if (center.g >= 1.0e3)
        return float4(1.0, 1.0, 1.0, 1.0);

    float sum = 0.0;
    float weight = 0.0;
    // 4x4 box: the kernel period is half the hemisphere pattern, so one pass is enough and
    // the bilinear upsample in the material finishes the job.
    for (int y = -2; y <= 1; y++)
    {
        for (int x = -2; x <= 1; x++)
        {
            float2 sampleUv = uv + float2(x, y) / pc.targetSize;
            float2 sampleValue = aoMap.SampleLevel(sampleUv, 0).rg;

            float neighbor =
                (sampleValue.g < 1.0e3 && abs(sampleValue.g - center.g) <= pc.depthThreshold) ? 1.0 : 0.0;
            sum += sampleValue.r * neighbor;
            weight += neighbor;
        }
    }

    float ao = weight > 0.0 ? sum / weight : center.r;
    return float4(ao, ao, ao, 1.0);
}
