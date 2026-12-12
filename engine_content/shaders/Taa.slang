// Temporal anti-aliasing in HDR, before the tone map.
//
// The scene is already jittered for DLSS: every frame moves the projection by a sub-pixel
// Halton offset, the standard material writes unjittered motion vectors, and the sky writes
// its own. Those are exactly the inputs a temporal resolve needs, so this pass costs no
// model and no upscale: it reads linear radiance, reprojects its history through the motion
// field and writes `TaaColor`, which `TonemapPass` reads instead of `SceneColor`.
//
// Resolving before ACES is what keeps the highlights: the display-referred path had already
// clipped a sunlit snow edge to 255 before an upscaler ever saw it, and a clipped edge cannot
// be antialiased. Here the history carries radiance above 1.0, so the edge survives the blend
// and the tone map compresses it afterwards.
//
// Fullscreen pass, not a mesh material.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[[vk::binding(0, 0)]]
Sampler2D scene_color;
[[vk::binding(1, 0)]]
Sampler2D scene_depth;
[[vk::binding(2, 0)]]
Sampler2D scene_motion;
[[vk::binding(3, 0)]]
Sampler2D history_color;
[[vk::binding(4, 0)]]
Sampler2D history_depth;

// Mirrors TaaPushConstants in TaaPass.cpp. All members are 4-byte scalars so std430 offsets
// are the same numbers on both sides.
struct TaaPushConstants
{
    float renderWidth;
    float renderHeight;
    float jitterX;
    float jitterY;
    float prevJitterX;
    float prevJitterY;
    // Linear-depth reconstruction from the projection: z_linear = m32 / (ndc_z + m22).
    float depthM22;
    float depthM32;
    // Share of the new frame in the blend; 0.1 is a ten-frame window.
    float alpha;
    uint  historyValid;
    uint  _pad0;
    uint  _pad1;
};

[vk::push_constant] TaaPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    float4 color : SV_Target0;
    // Linear depth of this frame, kept for the next frame's disocclusion test.
    float  depth : SV_Target1;
};

// Neighborhood statistics live in a compressed luma: linear radiance has no useful scale,
// and snow next to a deep shadow would otherwise have a clipping box wide enough to let a
// ghost straight through. log2(1 + x) is monotonic and invertible, so the clamp is still a
// clamp of the real colour.
float3 EncodeStat(float3 c)
{
    return log2(1.0 + max(c, float3(0.0)));
}

float3 DecodeStat(float3 s)
{
    return max(exp2(s) - 1.0, float3(0.0));
}

float3 RgbToYCoCg(float3 c)
{
    return float3(0.25 * c.r + 0.5 * c.g + 0.25 * c.b,
                  0.5 * c.r - 0.5 * c.b,
                  -0.25 * c.r + 0.5 * c.g - 0.25 * c.b);
}

float3 YCoCgToRgb(float3 c)
{
    float t = c.x - c.z;
    return float3(t + c.y, c.x + c.z, t - c.y);
}

float LinearDepth(float raw)
{
    return pc.depthM32 / (raw + pc.depthM22);
}

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    // Same screen layout as Tonemap.slang and Sky.slang: clip Y points down in this engine.
    output.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return output;
}

[shader("fragment")]
FSOutput fsMain(VSOutput input)
{
    FSOutput output;

    float2 size = float2(pc.renderWidth, pc.renderHeight);
    float2 uv = input.position.xy / size;
    float2 texel = 1.0 / size;

    float3 current = scene_color.Sample(uv).rgb;
    float rawDepth = scene_depth.Sample(uv).r;
    float currentLinearDepth = LinearDepth(rawDepth);

    // Neighborhood statistics in YCoCg of the compressed colour: clamping in a perceptual
    // luma / chroma space keeps moving edges from being dragged along by the history.
    float3 mean = 0.0;
    float3 meanSq = 0.0;
    float3 lo = RgbToYCoCg(EncodeStat(current));
    float3 hi = lo;
    [unroll]
    for (int y = -1; y <= 1; ++y) {
        [unroll]
        for (int x = -1; x <= 1; ++x) {
            float3 tap = RgbToYCoCg(EncodeStat(scene_color.Sample(uv + float2(x, y) * texel).rgb));
            mean += tap;
            meanSq += tap * tap;
            lo = min(lo, tap);
            hi = max(hi, tap);
        }
    }
    mean /= 9.0;
    meanSq /= 9.0;
    float3 sigma = sqrt(max(meanSq - mean * mean, float3(0.0)));

    float2 motion = scene_motion.Sample(uv).xy;
    // The scene is drawn with the projection shifted by `jitter` pixels (OpaquePass reports the
    // shift NGX expects), so a pixel centre here shows the point that sat at `uv - jitter` in an
    // unjittered frame. The history was rendered at `uv + motion + prev_jitter`, hence the sign:
    // undoing this frame's shift and applying the previous one is `prev - cur`. The opposite
    // sign doubles the error and makes every edge crawl.
    float2 jitterDelta = float2(pc.prevJitterX - pc.jitterX, pc.prevJitterY - pc.jitterY) * texel;
    float2 historyUv = uv + motion * 0.5 + jitterDelta;

    bool valid = pc.historyValid != 0;
    valid = valid && all(historyUv >= 0.0) && all(historyUv <= 1.0);
    // A cut, a teleport or a very fast pan produces a vector that no clamp should trust.
    valid = valid && length(motion * 0.5) < 0.1;

    float historyLinearDepth = currentLinearDepth;
    if (valid) {
        historyLinearDepth = history_depth.Sample(historyUv).r;
        // Relative tolerance: a quarter of the surface distance is a different surface, while
        // the same sloped plane stays within it under sub-pixel reprojection.
        valid = abs(historyLinearDepth - currentLinearDepth) <= 0.05 * max(currentLinearDepth, 0.001);
    }

    float3 history = current;
    if (valid) {
        float3 h = RgbToYCoCg(EncodeStat(history_color.Sample(historyUv).rgb));
        // Variance clipping rather than a hard min/max: a hard box kills anti-aliasing on
        // geometry edges, because there the neighborhood itself is the edge.
        float3 clipLo = max(lo, mean - 1.25 * sigma);
        float3 clipHi = min(hi, mean + 1.25 * sigma);
        history = DecodeStat(YCoCgToRgb(clamp(h, clipLo, clipHi)));
    }

    float alpha = valid ? pc.alpha : 1.0;
    float3 blended = lerp(history, current, alpha);

    output.color = float4(blended, 1.0);
    output.depth = currentLinearDepth;
    return output;
}
