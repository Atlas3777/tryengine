// Bloom in two compute dispatches: a bright-pass downsample to a quarter of the frame, then
// a wide blur at that quarter resolution.
//
// One fragment pass used to do both at once, which meant nine full-resolution taps per quarter
// pixel: the whole HDR frame was read through the texture cache one 3x3 tent at a time. Split
// in two, the first dispatch reads four full-resolution texels per output pixel (a 4x4 box
// through the bilinear sampler), and the second reads only the quarter target it just built.
// The image is the same size and the glow is wider, because the blur step can now stride in
// the quarter image without stretching the source fetch.
//
// Both dispatches use this one shader object: `pc.stage` selects the pass, and the two RG
// nodes give the graph the barrier between them. There is no raster state and no attachment;
// the output is a storage image.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

struct BloomPushConstants
{
    float2 targetSize;  // output, in pixels: one texel step of the blur
    float2 sourceSize;  // input, in pixels: one texel step of the downsample
    float  threshold;   // in exposed units; below it a pixel does not glow
    float  intensity;   // 0 turns the glow off and the blur writes black
    float  exposure;    // the same multiplier the tonemap applies
    uint   stage;       // 0 = bright-pass downsample, 1 = blur
    float2 _pad;
};

[vk::push_constant] BloomPushConstants pc;

// Set 0 is a push descriptor: the image is a pass resource, not a material one.
[[vk::binding(0, 0)]]
Sampler2D source_map;

[[vk::binding(1, 0)]]
RWTexture2D<float4> out_texture;

float Luminance(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// The bright pass keeps the energy above the threshold, not the whole pixel: a bright surface
// with a small over-threshold excess must not glow as hard as a small lamp. A pixel at or
// below the threshold contributes nothing at all.
float3 Bright(float3 color)
{
    float brightness = Luminance(color);
    float glow = saturate((brightness - pc.threshold) / max(brightness, 1e-4));
    return color * glow;
}

[numthreads(8, 8, 1)]
[shader("compute")]
void csMain(uint3 tid : SV_DispatchThreadID)
{
    const int2 pixel = int2(tid.xy);
    const int2 target = int2(pc.targetSize);
    if (pixel.x >= target.x || pixel.y >= target.y)
        return;

    const float2 uv = (float2(pixel) + 0.5) / pc.targetSize;

    float3 sum = float3(0.0, 0.0, 0.0);
    if (pc.stage == 0)
    {
        // Four bilinear taps cover the 4x4 source footprint of one quarter-res pixel. The
        // half-texel offset puts each tap between four source texels, which is what makes the
        // bilinear fetch average them.
        const float2 texel = 1.0 / pc.sourceSize;
        for (int y = -1; y <= 1; y += 2)
        {
            for (int x = -1; x <= 1; x += 2)
            {
                float3 color = source_map.Sample(uv + float2(x, y) * texel).rgb * pc.exposure;
                sum += Bright(color);
            }
        }
        out_texture[pixel] = float4(sum * 0.25, 1.0);
        return;
    }

    // Two scales in one dispatch: a wide Gaussian makes the cinematic halo, and a tight
    // 3x3 keeps a bright core so a single sun pixel does not dissolve into a uniform haze.
    // The old 3x3 tent alone had no halo to speak of and made highlights read as a square
    // smudge; the wide term is 13x13 at 1.75 quarter-res texels per tap (about 84 pixels of
    // reach at 1080p), and the tight term is the old tent at 1.5 texels. Both are normalized
    // before the intensity, so changing the kernel does not silently change exposure.
    const float2 wide_step = 1.75 / pc.targetSize;
    float3 wide = float3(0.0, 0.0, 0.0);
    float wide_weight = 0.0;
    for (int y = -6; y <= 6; ++y)
    {
        for (int x = -6; x <= 6; ++x)
        {
            float radius2 = float(x * x + y * y);
            float weight = exp(-radius2 / (2.0 * 4.0 * 4.0));
            wide += source_map.Sample(uv + float2(x, y) * wide_step).rgb * weight;
            wide_weight += weight;
        }
    }
    wide /= max(wide_weight, 1.0e-4);

    const float2 tight_step = 1.5 / pc.targetSize;
    float3 tight = float3(0.0, 0.0, 0.0);
    for (int y = -1; y <= 1; ++y)
    {
        for (int x = -1; x <= 1; ++x)
        {
            float weight = float(2 - abs(x)) * float(2 - abs(y));
            tight += source_map.Sample(uv + float2(x, y) * tight_step).rgb * weight;
        }
    }
    tight *= 1.0 / 16.0;

    out_texture[pixel] = float4((wide * 0.65 + tight * 0.35) * pc.intensity, 1.0);
}
