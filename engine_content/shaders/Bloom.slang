// Bloom: a bright pass and a wide blur in one draw, at a quarter of the scene resolution.
//
// The scene target is HDR, so a sunlit highlight is still a value above one when it reaches
// this pass. Everything below the threshold is dropped there and the rest is spread by a tent
// kernel; `Tonemap.slang` adds the result to the exposed radiance before the curve, which is
// what makes a highlight spill instead of ending at its edge.
//
// A quarter resolution and a three-texel stride are the whole cost model: the 3x3 tent reaches
// 12 full-resolution pixels around a sample, the bilinear sampler fills the gaps between taps,
// and the target is 1/16 of the frame. Bloom is the lowest frequency effect in the chain, so
// nothing below this resolution would be visible - and nine taps of it cost a third of the
// twenty-five a 5x5 kernel did on the integrated GPU.
//
// Fullscreen pass, not a mesh material.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

struct BloomPushConstants
{
    float2 targetSize;  // bloom target, in pixels: one texel step of the kernel
    float  threshold;   // in exposed units; below it a pixel does not glow
    float  intensity;   // 0 turns the effect off and the pass writes black
    float  exposure;    // the same multiplier the tonemap applies
    float3 _pad;
};

[vk::push_constant] BloomPushConstants pc;

// Set 0 comes in as a push descriptor: the image is a pass resource, not a material one.
[[vk::binding(0, 0)]]
Sampler2D hdr_map;

struct VSOutput
{
    float4 position : SV_Position;
    float2 uv;
};

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput o;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    o.uv = corner;
    // Same screen layout as `Tonemap.slang` and `Sky.slang`: clip Y runs down in this engine,
    // so the fullscreen triangle with `corner` as UV is the upright image.
    o.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

float Luminance(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

[shader("fragment")]
float4 fsMain(VSOutput input) : SV_Target
{
    if (pc.intensity <= 0.0)
        return float4(0.0, 0.0, 0.0, 1.0);

    float2 step_uv = 3.0 / pc.targetSize;

    // Tent over a 3x3 grid, three bloom texels apart. The weights are summed once here rather
    // than divided per tap: they do not depend on the sample.
    float3 sum = float3(0.0, 0.0, 0.0);
    for (int y = -1; y <= 1; ++y)
    {
        for (int x = -1; x <= 1; ++x)
        {
            float weight = float(2 - abs(x)) * float(2 - abs(y));
            float3 color = hdr_map.Sample(input.uv + float2(x, y) * step_uv).rgb * pc.exposure;
            // The bright pass keeps the energy above the threshold, not the whole pixel: a
            // bright surface with a small over-threshold excess must not glow as hard as a
            // small lamp. A pixel at or below the threshold contributes nothing at all.
            float brightness = Luminance(color);
            float glow = saturate((brightness - pc.threshold) / max(brightness, 1e-4));
            sum += color * glow * weight;
        }
    }

    return float4(sum * (pc.intensity * (1.0 / 16.0)), 1.0);
}
