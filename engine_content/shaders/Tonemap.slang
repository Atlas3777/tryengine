// HDR -> display. The scene target carries linear radiance and keeps values above one, so a
// sun on snow is still a highlight here; this pass scales it by the authored exposure, adds the
// cinematic light (bloom, lens flare, sun shafts and the temporal afterimage), puts the result
// through a filmic curve and encodes sRGB, which is the form a monitor shows and the form a
// temporal upscaler was trained on.
//
// Fullscreen pass, not a mesh material. All inputs are pass images pushed as set 0 bindings:
// the scene colour, the bloom target, the depth buffer (used to tell sky from geometry when the
// sun is hidden) and the previous frame's exposed history. The history is a separate HDR target
// written as target 1, so the afterimage never feeds UI or affects the next pass through the
// display image.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[[vk::binding(0, 0)]]
Sampler2D color_map;
[[vk::binding(1, 0)]]
Sampler2D bloom_map;
[[vk::binding(2, 0)]]
Sampler2D depth_map;
[[vk::binding(3, 0)]]
Sampler2D history_map;

struct TonemapCamera
{
    float4x4 view;
    float4x4 proj;
    float4x4 viewInverse;
    // Inverse of the frame's projection, with the sub-pixel jitter folded in when a temporal
    // upscaler is active. The history is reprojected from the depth buffer through these
    // matrices, so a turning camera cannot leave the previous frame behind in screen space.
    float4x4 projInverse;
    float4x4 prevViewProj;
    // The previous frame's sub-pixel shift, in pixels: the history image lives in that frame's
    // jittered pixel grid, so the reprojected position has to add it back.
    float2 prevJitter;
    float2 _pad;
};

struct TonemapSun
{
    float4 direction;  // xyz points toward the sun, w = 1 when the scene has one
    float4 radiance;   // linear colour * intensity, rgb
};

struct TonemapPushConstants
{
    float exposure;
    float bloom;
    float afterimage;
    float lensFlare;
    float volumetricLight;
    float screenWidth;
    float screenHeight;
    float historyValid;
    TonemapCamera* camera;
    TonemapSun* sun;
};

[vk::push_constant] TonemapPushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
    float2 uv;
};

struct FSOutput
{
    float4 color   : SV_Target0;
    // Exposed HDR of this frame, kept for the next frame's afterimage.
    float4 history : SV_Target1;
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

float Luma(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// Cinematic lens flare: a warm veil, an anamorphic streak and a chain of circular ghost discs
// along the sun-to-centre axis. The discs are analytic, so they stay crisp at any resolution and
// cost no extra texture; each one has a faint chromatic rim like a coated lens element.
float3 LensFlare(float2 uv, float2 sunUv, float2 size)
{
    float aspect = size.x / max(size.y, 1.0);
    float2 delta = uv - sunUv;
    float2 p = float2(delta.x * aspect, delta.y);
    float r = length(p);

    float3 result = float3(0.0, 0.0, 0.0);
    result += float3(1.00, 0.72, 0.42) * exp(-r * 3.5) * 0.035;
    result += float3(1.00, 0.86, 0.64) * exp(-r * 16.0) * 0.18;

    float streak = exp(-abs(p.y) * 260.0) * exp(-abs(p.x) * 12.0);
    result += float3(0.42, 0.65, 1.00) * streak * 0.38;
    // A second, tighter streak gives the hot core a little iris-like spike.
    float core = exp(-abs(p.y) * 700.0) * exp(-abs(p.x) * 12.0);
    result += float3(1.0, 0.83, 0.60) * core * 0.35;

    for (int i = 0; i < 6; ++i)
    {
        float position = 0.32 + 0.31 * float(i);
        float radius = 0.015 + 0.007 * float(i % 3);
        float2 center = sunUv + (float2(0.5, 0.5) - sunUv) * position;
        float2 d = uv - center;
        d.x *= aspect;
        float distance = length(d) / radius;
        float disc = smoothstep(1.0, 0.82, distance);
        float rim = smoothstep(1.0, 0.90, distance) * (1.0 - smoothstep(0.76, 0.58, distance));
        float3 tint = 0.5 + 0.5 * cos(float3(0.0, 2.1, 4.2) + float(i) * 1.7);
        float weight = 0.038 / (1.0 + 0.40 * float(i));
        result += tint * (disc * 0.40 + rim * 0.68) * weight;
    }
    return result;
}

// Screen-space crepuscular rays: march from the pixel toward the sun and keep only the sky's
// bright samples, so the cloud gaps and the sun's aureole become shafts over the whole frame.
// Geometry in the depth buffer blocks the sample: a wall in front of the sun does not turn
// into a light source. This is the cheap beauty-pass version; a half-resolution temporal
// version is the optimization to do later.
float3 SunShafts(float2 uv, float2 sunUv)
{
    if (pc.volumetricLight <= 0.0)
        return float3(0.0, 0.0, 0.0);

    const int steps = 20;
    float2 delta = (sunUv - uv) * 0.85;
    float2 p = uv;
    float3 accum = float3(0.0, 0.0, 0.0);
    float weight = 1.0;
    float weightSum = 0.0;
    for (int i = 0; i < steps; ++i)
    {
        p += delta / float(steps);
        if (any(p < 0.0) || any(p > 1.0))
            break;
        float rawDepth = depth_map.Sample(p).r;
        float3 sampleColor = color_map.Sample(p).rgb * pc.exposure;
        float sky = smoothstep(0.9995, 0.99995, rawDepth);
        float bright = smoothstep(0.20, 1.10, Luma(sampleColor));
        accum += min(sampleColor, float3(3.0, 3.0, 3.0)) * sky * bright * weight;
        weightSum += weight;
        weight *= 0.93;
    }
    return accum / max(weightSum, 1.0) * 0.10 * pc.volumetricLight;
}

[shader("fragment")]
FSOutput fsMain(VSOutput input)
{
    FSOutput output;

    float2 uv = input.uv;
    float2 size = float2(pc.screenWidth, pc.screenHeight);
    // The scene radiance and the screen-space beauty effects stay apart: the afterimage is
    // temporal history of the scene, while bloom, lens flare and sun shafts are recomputed
    // from the current frame. Letting those into the history leaves their halo behind when
    // the camera or a bright object moves, which reads as bloom smearing across the screen.
    float3 sceneHdr = color_map.Sample(uv).rgb * pc.exposure;
    float3 beauty = bloom_map.Sample(uv).rgb * pc.bloom;

    bool hasSun = pc.sun->direction.w > 0.5 && pc.sun->direction.z > -0.02;
    float2 sunUv = float2(-1.0, -1.0);
    float3 sunColor = float3(0.0, 0.0, 0.0);
    float sunVisibility = 0.0;
    if (hasSun)
    {
        // Same two multiplications as `VertexContext.getClipPosition`: a direction with w = 0
        // drops the translation and lands at the sun's screen position.
        float4 clip = mul(mul(float4(pc.sun->direction.xyz, 0.0), pc.camera->view), pc.camera->proj);
        if (clip.w > 1.0e-4)
        {
            sunUv = clip.xy / clip.w * 0.5 + 0.5;
            if (all(sunUv >= 0.0) && all(sunUv <= 1.0))
            {
                // The sun is at infinity, so any depth below the far plane in front of it is
                // geometry. A visible disc or a bright piece of cloud on that pixel is the
                // signal that the atmosphere is actually transparent there.
                float rawDepth = depth_map.Sample(sunUv).r;
                float geometry = smoothstep(0.9995, 0.99995, rawDepth);
                float3 sunSample = color_map.Sample(sunUv).rgb * pc.exposure;
                float brightness = saturate(Luma(sunSample) / 0.8);
                sunVisibility = geometry * brightness;
                sunColor = pc.sun->radiance.rgb * sunVisibility;
            }
        }
    }

    if (hasSun && sunVisibility > 0.0)
    {
        beauty += LensFlare(uv, sunUv, size) * pc.sun->radiance.rgb * sunVisibility * pc.lensFlare;
        beauty += SunShafts(uv, sunUv) * pc.sun->radiance.rgb * sunVisibility;
    }

    // Afterimage: the bright frame stays for a few frames while the new one is drawn over it.
    // Taking the per-channel maximum keeps a static frame from accumulating into white: only
    // where the past is brighter than the present does the trail show.
    //
    // The history is a display image from the previous frame, so it is in that frame's screen
    // space. Sampling it at the same pixel would leave a bright silhouette behind whenever the
    // camera turns; unprojecting this pixel through the depth buffer and projecting it with
    // the previous view-projection moves the history with the surface it belongs to.
    float3 previous = float3(0.0, 0.0, 0.0);
    if (pc.historyValid != 0.0)
    {
        float2 ndc = uv * 2.0 - 1.0;
        float rawDepth = depth_map.Sample(uv).r;
        float4 prevClip;
        if (rawDepth >= 0.999999)
        {
            // The sky is at infinity: only the camera rotation moves it, so the translation
            // part of the previous view-projection must not contribute.
            float4 farView = mul(float4(ndc, 1.0, 1.0), pc.camera->projInverse);
            float3 viewDirection = farView.xyz / farView.w;
            float3 worldDirection = mul(float4(viewDirection, 0.0), pc.camera->viewInverse).xyz;
            prevClip = mul(float4(worldDirection, 0.0), pc.camera->prevViewProj);
        }
        else
        {
            float4 viewH = mul(float4(ndc, rawDepth, 1.0), pc.camera->projInverse);
            float3 viewPosition = viewH.xyz / viewH.w;
            float4 worldPosition = mul(float4(viewPosition, 1.0), pc.camera->viewInverse);
            prevClip = mul(worldPosition, pc.camera->prevViewProj);
        }
        if (abs(prevClip.w) > 1.0e-6)
        {
            float2 historyUv = prevClip.xy / prevClip.w * 0.5 + 0.5 + pc.camera->prevJitter / size;
            if (all(historyUv >= 0.0) && all(historyUv <= 1.0))
                previous = history_map.Sample(historyUv).rgb;
        }
    }
    float3 afterimage = max(sceneHdr, previous * pc.afterimage);
    afterimage = min(afterimage, float3(64.0, 64.0, 64.0));

    output.history = float4(afterimage, 1.0);
    output.color = float4(EncodeSrgb(AcesFilmic(min(afterimage + beauty, float3(64.0, 64.0, 64.0)))), 1.0);
    return output;
}
