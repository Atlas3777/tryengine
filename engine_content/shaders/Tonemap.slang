// HDR -> display. The scene target carries linear radiance and keeps values above one, so a
// sun on snow is still a highlight here; this pass scales it by the authored exposure, puts it
// through a filmic curve and encodes sRGB, which is the form a monitor shows and the form a
// temporal upscaler was trained on.
//
// The input is sampled through the material set (binding 1, 1) so the pass can reuse the
// material machinery for the image view and sampler instead of owning a descriptor set.
//
// Fullscreen pass, not a mesh material.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

struct TonemapPushConstants
{
    float exposure;
    // 1 when `bloom_map` holds this frame's glow, 0 when the frame has none. The material
    // always binds a descriptor (the default white texture fills the gap), so the multiply is
    // what turns that placeholder into "no glow".
    float bloom;
    float2 _pad;
};

[vk::push_constant] TonemapPushConstants pc;

[[vk::binding(1, 1)]]
Sampler2D albedo_map;

// Already-blurred glow of this frame, in the same exposed units as the scene below. The bloom
// pass multiplies its own intensity, so this is a plain add before the curve: a highlight that
// spills has to be part of what the curve compresses, not a layer on top of the encoded image.
[[vk::binding(2, 1)]]
Sampler2D bloom_map;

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
    // Та же раскладка экрана, что у `Sky.slang`: в этом движке ось Y клипа смотрит вниз,
    // поэтому переворот `1 - y` переворачивал весь кадр (небо оказывалось внизу, а
    // ray-trace выглядел правильно, потому что он пишет мимо этого прохода).
    o.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

// ACES, fitted (Narkowicz): the curve every filmic look is compared against, and it keeps the
// shoulder that makes a clipped highlight read as bright instead of flat.
float3 AcesFilmic(float3 x)
{
    const float a = 2.51;
    const float b = 0.03;
    const float c = 2.43;
    const float d = 0.59;
    const float e = 0.14;
    return saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

// Exact sRGB transfer function, not a 2.2 power: the target is an 8-bit UNORM image that the
// compositor and the monitor treat as sRGB, so this is the curve that has to be undone there.
float3 EncodeSrgb(float3 c)
{
    float3 low = c * 12.92;
    float3 high = 1.055 * pow(max(c, float3(0.0)), float3(1.0 / 2.4)) - 0.055;
    return lerp(high, low, step(c, float3(0.0031308)));
}

[shader("fragment")]
float4 fsMain(VSOutput input) : SV_Target
{
    float3 hdr = albedo_map.Sample(input.uv).rgb * pc.exposure + bloom_map.Sample(input.uv).rgb * pc.bloom;
    return float4(EncodeSrgb(AcesFilmic(hdr)), 1.0);
}
