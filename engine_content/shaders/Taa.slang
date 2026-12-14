// Temporal anti-aliasing in HDR, before the tone map.
//
// The scene is already jittered for DLSS: every frame moves the projection by a sub-pixel
// Halton offset, the standard material writes unjittered motion vectors, and the sky writes
// its own. Those are exactly the inputs a temporal resolve needs, so this pass costs no
// model and no upscale: it reads linear radiance, reprojects its history through the motion
// field and writes `TaaColor`, which `TonemapPass` reads instead of `SceneColor`.
//
// The jitter is what this pass integrates, so the history lookup must not undo it: the
// previous colour is fetched with the unjittered motion vector only, at the same pixel grid
// the jittered samples are accumulating into. Correcting that fetch by the difference of sub-
// pixel shifts moves the history to another pixel every frame and turns the resolve into a
// blurred, tracking filter.
//
// The history colour and the current colour are compared in the current 3x3 neighbourhood and
// the history is clamped into that box. The clamp is the only rejection: a previous depth
// sample is a different sub-pixel point of the same surface, so a depth test rejected half of
// a moving camera's frame and left the raw jitter visible. Depth from the reprojected surface
// is not what this pass consumes.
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
Sampler2D scene_motion;
[[vk::binding(2, 0)]]
Sampler2D history_color;

// Mirrors TaaPushConstants in TaaPass.cpp. All members are 4-byte scalars so std430 offsets
// are the same numbers on both sides.
struct TaaPushConstants
{
    float renderWidth;
    float renderHeight;
    // Share of the new frame in the blend; the C++ side derives it from the frame time.
    float alpha;
    uint  historyValid;
};

[vk::push_constant] TaaPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    float4 color : SV_Target0;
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

    // Neighborhood box in YCoCg of the compressed colour: the clamp belongs in a perceptual
    // luma / chroma space so a moving edge cannot drag the history along. The box is the
    // plain 3x3 min/max; a variance box was tighter than the edge itself and made the
    // converged history follow every jitter phase.
    float3 lo = RgbToYCoCg(EncodeStat(current));
    float3 hi = lo;
    [unroll]
    for (int y = -1; y <= 1; ++y) {
        [unroll]
        for (int x = -1; x <= 1; ++x) {
            float3 tap = RgbToYCoCg(EncodeStat(scene_color.Sample(uv + float2(x, y) * texel).rgb));
            lo = min(lo, tap);
            hi = max(hi, tap);
        }
    }

    // The history is the resolved image of the previous frame on the same pixel grid. The
    // unjittered motion vector is the only reprojection: the jitter itself is the sub-pixel
    // sample this resolve accumulates, so subtracting a jitter delta would drag the history
    // across the grid and blur the picture.
    float2 motionUv = scene_motion.Sample(uv).xy * 0.5;
    float2 historyUv = uv + motionUv;

    bool valid = pc.historyValid != 0;
    valid = valid && all(historyUv >= 0.0) && all(historyUv <= 1.0);
    // A cut, a teleport or a very fast pan produces a vector that no clamp should trust.
    valid = valid && length(motionUv) < 0.1;

    float3 history = current;
    if (valid) {
        float3 h = RgbToYCoCg(EncodeStat(history_color.Sample(historyUv).rgb));
        history = DecodeStat(YCoCgToRgb(clamp(h, lo, hi)));
    }

    float alpha = valid ? pc.alpha : 1.0;
    float3 blended = lerp(history, current, alpha);

    output.color = float4(blended, 1.0);
    return output;
}
