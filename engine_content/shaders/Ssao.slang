// Half-resolution SSAO over the depth prepass, as a compute dispatch.
//
// The scene has not been shaded yet: `DepthPrepass` wrote world normals and linear view depth
// into `SceneNormal`, and `SceneDepth` holds the hardware depth the tap comparison needs. The
// pass runs between the prepass and `Opaque`, so the material can take AO as an input instead
// of dimming an already lit image.
//
// A compute dispatch, not a fullscreen triangle, for two reasons:
//
//  * the output is written with `RWTexture2D` instead of being a colour attachment, so the
//    pass has no raster state and the graph sees exactly one storage write;
//  * the taps read `SceneDepth` (4 bytes) instead of the packed normal/depth target (8 bytes).
//    This is the whole cost model of the pass: 16 taps were 128 bytes of a G-buffer per
//    half-res pixel, and the depth target is already there for the depth test. The normal is
//    still read once per pixel from `SceneNormal`, so the hemisphere never points into empty
//    space at a silhouette.
//
// The result is (occlusion, linear view depth); the blur pass uses the depth to keep from
// bleeding across silhouettes.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// Mirrors SsaoParamsGPU in SsaoPass.cpp. A BDA pointer, not push constants: two matrices do
// not fit into the 128-byte push range, and the block is per frame, not per draw.
struct SsaoParams
{
    float4x4 proj;        // view -> clip, for projecting the sample back to screen
    float4x4 view;        // world normal -> view normal
    float2   targetSize;  // half-resolution target, in pixels
    float    radius;      // hemisphere radius, world units
    float    intensity;   // 0 = no AO, 1 = the full hemisphere count
    float    bias;        // metres a sample must be in front of the point to count
    float    power;       // contrast curve applied to the result
    float2   _pad;
};

struct SsaoPushConstants
{
    SsaoParams* params;
};

[vk::push_constant] SsaoPushConstants pc;

// World normal in rgb, linear view depth in meters in a. Point sampled: filtering across a
// silhouette would mix two surfaces, which is exactly what the pair is meant to avoid.
[[vk::binding(0, 0)]]
Sampler2D gbuffer;

// Hardware depth of the same frame. Only the tap comparison reads it, so every tap pays four
// bytes instead of eight.
[[vk::binding(1, 0)]]
Sampler2D scene_depth;

// r = occlusion, g = linear view depth (meters) for the bilateral blur.
[[vk::binding(2, 0)]]
RWTexture2D<float2> out_ao;

// 8 samples of a unit hemisphere with a distribution pulled toward the center, so most of the
// samples land in the short range where contact shadows live. Generated once, fixed, and
// rotated per pixel below — the pattern is what the eye recognizes as noise, not the points.
//
// The pass is bandwidth-bound on depth taps, not arithmetic: halving the count halves the
// bytes it reads, and the 4x4 bilateral blur that follows already removes the sampling
// pattern. 16 taps were the right number for a fullscreen fragment pass; a compute pass that
// pays for every tap in a single wavefront notices them.
static const float3 kKernel[8] =
{
    float3( 0.2487,  0.0000, 0.0250),
    float3( 0.0225, -0.2563, 0.0562),
    float3(-0.2823, -0.0499, 0.0991),
    float3(-0.0863,  0.3209, 0.1628),
    float3( 0.3625,  0.1324, 0.2564),
    float3( 0.1843, -0.3938, 0.3889),
    float3(-0.3952, -0.2291, 0.5694),
    float3(-0.2335,  0.3321, 0.8070),
};

float Hash(float2 p)
{
    return frac(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

// View-space position from the same texel's depth and the projection's x/y scales. The
// projection has clip Y down, so `ndc.y * linear / proj[1][1]` carries the sign correctly.
float3 ViewPosition(float2 uv, float linearDepth)
{
    float2 ndc = uv * 2.0 - 1.0;
    float2 scale = float2(pc.params->proj[0][0], pc.params->proj[1][1]);
    return float3(ndc.x * linearDepth / scale.x, ndc.y * linearDepth / scale.y, -linearDepth);
}

// Linear view depth of a hardware depth sample. The projection is the same one the material
// uses, so the tap compares in the units the hemisphere was built in.
float LinearDepth(float raw)
{
    return pc.params->proj[3][2] / (raw + pc.params->proj[2][2]);
}

[numthreads(8, 8, 1)]
[shader("compute")]
void csMain(uint3 tid : SV_DispatchThreadID)
{
    const int2 pixel = int2(tid.xy);
    const int2 target = int2(pc.params->targetSize);
    if (pixel.x >= target.x || pixel.y >= target.y)
        return;

    const float2 uv = (float2(pixel) + 0.5) / pc.params->targetSize;
    const float4 g = gbuffer.SampleLevel(uv, 0);

    // The background is never drawn by the prepass: its alpha stays at the clear value 0.
    const float linearDepth = g.w;
    if (linearDepth <= 0.0)
    {
        out_ao[pixel] = float2(1.0, 1.0e4);
        return;
    }

    const float len2 = dot(g.xyz, g.xyz);
    if (len2 < 1e-12)
    {
        out_ao[pixel] = float2(1.0, 1.0e4);
        return;
    }

    const float3 worldNormal = g.xyz * rsqrt(len2);
    const float3 viewNormal = normalize(mul(float4(worldNormal, 0.0), pc.params->view).xyz);
    const float3 viewPos = ViewPosition(uv, linearDepth);

    // Per-pixel rotation around the normal: without it the 16 samples project to the same
    // screen pattern at every pixel and read as banding instead of noise. The basis is built
    // from a fixed axis, not by projecting a random vector onto the normal: the projection is
    // near zero for a normal that happens to be parallel to that vector, and normalizing it
    // put NaN into the sample positions — isolated dark specks that read as shadows in air.
    const float3 up = abs(viewNormal.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    const float3 tangent = normalize(cross(up, viewNormal));
    const float3 bitangent = cross(viewNormal, tangent);
    const float angle = Hash(float2(pixel)) * 6.28318530718;
    const float angleSin = sin(angle);
    const float angleCos = cos(angle);
    const float3 rotatedTangent = tangent * angleCos + bitangent * angleSin;
    const float3 rotatedBitangent = bitangent * angleCos - tangent * angleSin;
    const float3x3 tbn = float3x3(rotatedTangent, rotatedBitangent, viewNormal);

    float occlusion = 0.0;
    // The projection is a plain perspective matrix: no skew, no translation, and `w` of a
    // view-space point is its own depth. Clipping a sample is therefore two multiplies and a
    // divide instead of a 4x4 multiply, which is what 16 samples per pixel used to cost.
    const float2 projScale = float2(pc.params->proj[0][0], pc.params->proj[1][1]);
    for (uint i = 0; i < 8; i++)
    {
        const float3 samplePos = viewPos + mul(kKernel[i], tbn) * pc.params->radius;

        const float clipW = -samplePos.z;
        if (clipW <= 1.0e-6)
            continue;

        const float2 sampleUv = float2(samplePos.x * projScale.x, samplePos.y * projScale.y) / clipW * 0.5 + 0.5;
        if (any(sampleUv < 0.0) || any(sampleUv > 1.0))
            continue;

        const float sampleRaw = scene_depth.SampleLevel(sampleUv, 0).r;
        // Depth 1 is the cleared background: there is no surface behind this sample.
        if (sampleRaw >= 1.0)
            continue;
        const float sampleLinear = LinearDepth(sampleRaw);

        // The occluder has to be in front of the sample point, and close enough to it to be
        // the same pocket: a mountain range behind the surface should not darken it. Both
        // numbers are positive linear depths, so "in front" is the smaller one.
        //
        // The range weight reaches zero AT the radius. A `radius / diff` smoothstep (the
        // common formulation) is still 0.5 at twice the radius and ~0.25 at four, so a body
        // hanging meters above a floor kept painting a phantom dark patch on it.
        const float difference = abs(linearDepth - sampleLinear);
        const float samplePointLinear = -samplePos.z;
        const float rangeCheck = 1.0 - smoothstep(0.0, pc.params->radius, difference);
        const float occluded = sampleLinear <= samplePointLinear - pc.params->bias ? 1.0 : 0.0;
        occlusion += occluded * rangeCheck;
    }

    occlusion /= 8.0;
    const float ao = pow(saturate(1.0 - occlusion * pc.params->intensity), pc.params->power);

    out_ao[pixel] = float2(ao, linearDepth);
}
