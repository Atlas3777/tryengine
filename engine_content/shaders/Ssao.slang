// Half-resolution SSAO over the depth/normal prepass.
//
// The scene has not been shaded yet: `DepthPrepass` wrote world normals and linear view depth
// into one target, and this pass reads that pair instead of the color buffer. AO is ambient
// only — `Standard.slang` multiplies the sky term by it — so the pass does not need the lit
// image and can run before the opaque pass.
//
// Normal and depth come from the SAME texel on purpose. Reading them from two targets is how
// a silhouette gets a normal from one surface and a depth from another, and the hemisphere
// then points into empty space: that was the source of halos that looked like shadows hanging
// in the air. It also removes one full-resolution depth tap per sample.
//
// Half resolution with a 16-sample hemisphere: AO is low frequency, and the upsample in the
// material hides the resolution. The result is (occlusion, linear view depth); the blur pass
// uses the depth to keep from bleeding across silhouettes.
//
// Fullscreen pass, not a mesh material.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// Mirrors SsaoParamsGPU in SsaoPass.cpp. A BDA pointer, not push constants: two matrices do
// not fit into the 128-byte push range, and the block is per frame, not per draw.
struct SsaoParams
{
    float4x4 proj;         // view -> clip, for projecting the sample back to screen
    float4x4 view;         // world normal -> view normal
    float2   targetSize;   // half-resolution target, in pixels
    float    radius;       // hemisphere radius, world units
    float    intensity;    // 0 = no AO, 1 = the full hemisphere count
    float    bias;         // metres a sample must be in front of the point to count
    float    power;        // contrast curve applied to the result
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

// 16 samples of a unit hemisphere with a distribution pulled toward the center, so most of
// the samples land in the short range where contact shadows live. Generated once, fixed, and
// rotated per pixel below — the pattern is what the eye recognizes as noise, not the points.
static const float3 kKernel[16] =
{
    float3( 0.2487,  0.0000, 0.0250),
    float3(-0.1845,  0.1690, 0.0397),
    float3( 0.0225, -0.2563, 0.0562),
    float3( 0.1640,  0.2140, 0.0756),
    float3(-0.2823, -0.0499, 0.0991),
    float3( 0.2598, -0.1652, 0.1278),
    float3(-0.0863,  0.3209, 0.1628),
    float3(-0.1653, -0.3184, 0.2053),
    float3( 0.3625,  0.1324, 0.2564),
    float3(-0.3809,  0.1572, 0.3172),
    float3( 0.1843, -0.3938, 0.3889),
    float3( 0.1350,  0.4304, 0.4726),
    float3(-0.3952, -0.2291, 0.5694),
    float3( 0.4351, -0.0957, 0.6805),
    float3(-0.2335,  0.3321, 0.8070),
    float3(-0.0401, -0.3097, 0.9500),
};

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    // r = occlusion, g = linear view depth (meters) for the bilateral blur.
    float2 aoDepth : SV_Target0;
};

float Hash(float2 p)
{
    return frac(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

float2 ScreenUv(float4 svPosition)
{
    return svPosition.xy / pc.params->targetSize;
}

// View-space position from the same texel's depth and the projection's x/y scales. The
// projection has clip Y down, so `ndc.y * linear / proj[1][1]` carries the sign correctly.
float3 ViewPosition(float2 uv, float linearDepth)
{
    float2 ndc = uv * 2.0 - 1.0;
    float2 scale = float2(pc.params->proj[0][0], pc.params->proj[1][1]);
    return float3(ndc.x * linearDepth / scale.x, ndc.y * linearDepth / scale.y, -linearDepth);
}

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return output;
}

[shader("fragment")]
FSOutput fsMain(VSOutput input)
{
    FSOutput output;

    float2 uv = ScreenUv(input.position);
    float4 g = gbuffer.SampleLevel(uv, 0);

    // The background is never drawn by the prepass: its alpha stays at the clear value 0.
    float linearDepth = g.w;
    if (linearDepth <= 0.0)
    {
        output.aoDepth = float2(1.0, 1.0e4);
        return output;
    }

    float len2 = dot(g.xyz, g.xyz);
    if (len2 < 1e-12)
    {
        output.aoDepth = float2(1.0, 1.0e4);
        return output;
    }

    float3 worldNormal = g.xyz * rsqrt(len2);
    float3 viewNormal = normalize(mul(float4(worldNormal, 0.0), pc.params->view).xyz);
    float3 viewPos = ViewPosition(uv, linearDepth);

    // Per-pixel rotation around the normal: without it the 16 samples project to the same
    // screen pattern at every pixel and read as banding instead of noise. The basis is built
    // from a fixed axis, not by projecting a random vector onto the normal: the projection is
    // near zero for a normal that happens to be parallel to that vector, and normalizing it
    // put NaN into the sample positions — isolated dark specks that read as shadows in air.
    float3 up = abs(viewNormal.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 tangent = normalize(cross(up, viewNormal));
    float3 bitangent = cross(viewNormal, tangent);
    float angle = Hash(input.position.xy) * 6.28318530718;
    float angleSin = sin(angle);
    float angleCos = cos(angle);
    float3 rotatedTangent = tangent * angleCos + bitangent * angleSin;
    float3 rotatedBitangent = bitangent * angleCos - tangent * angleSin;
    float3x3 tbn = float3x3(rotatedTangent, rotatedBitangent, viewNormal);

    float occlusion = 0.0;
    for (uint i = 0; i < 16; i++)
    {
        float3 samplePos = viewPos + mul(kKernel[i], tbn) * pc.params->radius;

        float4 clip = mul(float4(samplePos, 1.0), pc.params->proj);
        if (clip.w <= 1.0e-6)
            continue;

        float2 sampleUv = clip.xy / clip.w * 0.5 + 0.5;
        if (any(sampleUv < 0.0) || any(sampleUv > 1.0))
            continue;

        float sampleLinear = gbuffer.SampleLevel(sampleUv, 0).w;
        if (sampleLinear <= 0.0)
            continue;

        // The occluder has to be in front of the sample point, and close enough to it to be
        // the same pocket: a mountain range behind the surface should not darken it. Both
        // numbers are positive linear depths, so "in front" is the smaller one.
        //
        // The range weight reaches zero AT the radius. A `radius / diff` smoothstep (the
        // common formulation) is still 0.5 at twice the radius and ~0.25 at four, so a body
        // hanging meters above a floor kept painting a phantom dark patch on it.
        float difference = abs(linearDepth - sampleLinear);
        float samplePointLinear = -samplePos.z;
        float rangeCheck = 1.0 - smoothstep(0.0, pc.params->radius, difference);
        float occluded = sampleLinear <= samplePointLinear - pc.params->bias ? 1.0 : 0.0;
        occlusion += occluded * rangeCheck;
    }

    occlusion /= 16.0;
    float ao = pow(saturate(1.0 - occlusion * pc.params->intensity), pc.params->power);

    output.aoDepth = float2(ao, linearDepth);
    return output;
}
