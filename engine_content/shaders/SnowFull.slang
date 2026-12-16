// SnowFull: the snow-cover look-dev material.
//
// The engine's PBR material plus the three things that make a snow surface read as snow:
// multiple scattering, forward scattering and sparkle. On top of the base `Snow` material it
// adds the expensive surface layers: parallax occlusion through the Snow005 displacement map,
// height-field micro-shadowing for the sun and the ice-grain glints. Those are separate shader
// programs from the base snow so a terrain chunk does not pay for them; both import the shared
// surface helpers from `engine.snow` and keep the same look.
//
// The surface has two scales. The broad wind-shaped relief is a procedural height field sampled
// in world space, so any snow mesh gets the same sastrugi regardless of UVs. On top of it sits
// the Snow005 detail set: Color, Roughness, the OpenGL normal map and the displacement height.
// The normal map carries the fine grain that the procedural field cannot, while the displacement
// map adds its low-frequency massing and is what the parallax search walks through.

import engine.common;
import engine.color;
import engine.environment;
import engine.geometry;
import engine.lighting;
import engine.opaque;
import engine.sky;
import engine.frame;
import engine.snow;

// The snow field is sampled in world space, so the mesh needs only its normal.
public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL;

[[vk::binding(0, 1)]]
cbuffer SnowFullUBO
{
    [color]
    uint  albedo_color;
    [range(0.0, 1.0)]
    float roughness;
    //! Strength of the multiple/forward scattering; 0 is a plain Lambert snow.
    [range(0.0, 2.0)]
    float scatter;
    //! Strength of the glitter layer; 0 turns the grains off.
    [range(0.0, 2.0)]
    float sparkle;
    //! Grain cells per metre. A cell is one crystal-like micro-facet.
    [range(1.0, 128.0)]
    float sparkle_scale;
    //! Multiplier of the procedural relief height.
    [range(0.0, 2.0)]
    float detail;
    //! Base frequency of the relief, cycles per metre.
    [range(0.1, 4.0)]
    float detail_scale;
    //! Horizontal wind direction, x/y in world space. Stretches the sastrugi along the wind.
    float2 wind;
    //! Tiles of the detail maps per metre of world X/Y.
    [range(0.0, 4.0)]
    float uv_scale;
    //! Strength of the Snow005 normal map. Zero keeps only the procedural relief.
    [range(0.0, 2.0)]
    float normal_strength;
    //! Height amplitude of the displacement map in metres, used as the broad shape now.
    [range(0.0, 2.0)]
    float displacement_scale;
    //! Strength of the parallax occlusion layer; 0 keeps the old normal-only detail.
    [range(0.0, 1.0)]
    float parallax;
    //! Maps the mid-grey Snow005 albedo scan to fresh-snow reflectance.
    [range(0.0, 8.0)]
    float color_gain;
};

// The Snow005 detail maps. They are sampled through a world-space X/Y projection scaled by
// `uv_scale`; an unbound sampler reads the engine's white default, which every consumer here
// treats as neutral.
[[vk::binding(1, 1)]]
Sampler2D color_map;

[[vk::binding(2, 1)]]
Sampler2D roughness_map;

[[vk::binding(3, 1)]]
Sampler2D normal_map;

[[vk::binding(4, 1)]]
Sampler2D displacement_map;

// ============================================================================
// ENTRY POINTS
// ============================================================================

[shader("vertex")]
PBRVSOutput mainVS(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

struct SnowFragOutput
{
    float4 color  : SV_Target0;
    float2 motion : SV_Target1;
};

[shader("fragment")]
#if !defined(TRY_NO_RAY_TRACING)
[require(spirv, spvRayQueryKHR)]
#endif
SnowFragOutput fsMain(PBRVSOutput input)
{
    // ---- 1. Surface ----
    // The detail maps are projected from world X/Y, not from the mesh UV: the vertex stream
    // stores UVs as half floats, and a tiled coordinate (80 tiles across the valley) would lose
    // most of its precision before the sampler sees it. World coordinates are full float and
    // make neighbouring terrain chunks meet without a UV seam.
    float2 uvBase = input.outFragPos.xy * uv_scale;
    float3 N = normalize(input.outNormal);
    float3 V = normalize(pc.fragment->viewPos.xyz - input.outFragPos);
    float2 uv = SnowParallaxUV(displacement_map, uvBase, input.outFragPos, N, V, displacement_scale * uv_scale,
                               parallax, pc.fragment->mipBias);
    float3 tint = UnpackColor(albedo_color).rgb;
    float3 color_sample = color_map.SampleBias(uv, pc.fragment->mipBias).rgb;
    // White is the engine's unbound sampler default, not a colour the scan can contain, so an
    // absent map falls back to the tint without the snow-brightness multiplier.
    bool hasColorMap = !(color_sample.r > 0.999 && color_sample.g > 0.999 && color_sample.b > 0.999);
    float3 albedo = color_sample * tint * (hasColorMap ? color_gain : 1.0);
    float surfaceRoughness = roughness * roughness_map.SampleBias(uv, pc.fragment->mipBias).r;
    Surface surface = MakeSurface(albedo, surfaceRoughness, 0.0, 0.0, 1.0);

    float3 Nrelief = SnowNormal(input.outFragPos, N, wind, detail_scale, detail,
                                SnowDisplacement(displacement_map, uv, pc.fragment->mipBias, displacement_scale));
    float3 Nmap = SnowNormalMap(normal_map, input.outFragPos, uvBase, uv, N, normal_strength,
                                pc.fragment->mipBias);
    float3 Ndetail = normalize(Nrelief + (Nmap - N));

    // ---- 2. Sky light ----
    SkySettings sky = *pc.fragment->sky;
    DirectionalLight sunLight = pc.fragment->sun;
    bool hasSun = sunLight.direction.w > 0.5;
    float3 toLight = hasSun ? normalize(sunLight.direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = UnpackColorRgb(sunLight.color) * sunLight.intensity;
    float3 sun = SkySunLight(sky, toLight, sunRadiance);

    float2 screenUv = input.position.xy / pc.fragment->screenSize;
    float ao = ao_map.Sample(screenUv).r;
    // The sky is sampled from the environment map the pass rendered this frame, not evaluated
    // here: the per-pixel sky model (clouds, stars, aurora) was the bulk of the shading cost.
    float3 skyIrradiance = SkyAmbient(sky, Ndetail, toLight, sunRadiance);
    float3 ambient = AmbientDiffuse(surface, skyIrradiance) +
                     AmbientSpecularRadiance(surface, Ndetail, V, SampleEnvironment(reflect(-V, Ndetail)),
                                             skyIrradiance);
    float3 color = ambient * ao;

    // ---- 3. Point lights ----
    DirectTerms terms = MakeDirectTerms(surface, Ndetail, V);
    for (uint i = 0; i < pc.fragment->lightCount; i++)
    {
        PointLight light = pc.fragment->lights[i];
        float3 toPoint = light.position_inv_radius2.xyz - input.outFragPos;
        float dist2 = max(dot(toPoint, toPoint), 1e-8);
        float q = dist2 * light.position_inv_radius2.w;
        if (q >= 1.0)
            continue;

        float invDist = rsqrt(dist2);
        float3 L = toPoint * invDist;
        if (dot(Ndetail, L) <= 0.0)
            continue;

        float window = 1.0 - q * q;
        float attenuation = window * window * invDist * invDist;
        color += EvaluateDirect(terms, L, light.radiance.rgb * attenuation, 1.0);
    }

    // ---- 4. The sun, with the snow's scattering ----
    if (hasSun)
    {
        float3 L = toLight;
        float ndl = dot(Ndetail, L);
        float ndlClamped = saturate(ndl);
        // The wrap reaches below the geometric terminator; the rays there still run, because a
        // crest lit from behind is the snow's brightest edge rather than a black one. Beyond
        // the wrap the surface is unlit and neither the scatter nor the glitter can fire.
        const float wrap = 0.45;
        bool needsShadow = ndl > 0.0 || (scatter > 0.0 && ndl > -wrap);
        float visibility = needsShadow ? sunShadow(input.outFragPos, N, L) : 0.0;
        if (visibility > 0.0)
            visibility *= SnowMicroShadow(displacement_map, uv, uvBase, input.outFragPos, N, L,
                                          displacement_scale * uv_scale, pc.fragment->mipBias);

        color += EvaluateDirect(terms, L, sun, ndl > 0.0 ? visibility : 0.0);

        if (scatter > 0.0)
        {
            float wrapped = saturate((ndl + wrap) / (1.0 + wrap));
            // Only the energy Lambert does not already give: the wrapped lobe replaces the
            // terminator, it does not double the lit face.
            float wrapGlow = max(wrapped - ndlClamped, 0.0);
            // Light entering the surface behind the line of sight and leaving toward the eye.
            // The phase is strongest when the view and the sun are on opposite sides of the
            // surface normal, which is the backlit field.
            float forward = pow(saturate(dot(-L, V)), 4.0);
            float phase = wrapGlow + forward * wrapped * 0.35;
            color += albedo * sun * (phase * scatter / PI_VALUE) * visibility;
        }

        if (sparkle > 0.0)
        {
            float3 H = normalize(L + V);
            float glints = SnowSparkleLayer(input.outFragPos, Ndetail, H, sparkle_scale, visibility) +
                           SnowSparkleLayer(input.outFragPos + float3(0.37, 0.19, 0.53), Ndetail, H,
                                            sparkle_scale * 0.63, visibility);
            // A grain is a mirror: its highlight is white and far above the diffuse snow, so
            // it lands in the bloom without moving the average brightness of the field.
            color += sun * glints * sparkle * 5.0;
        }
    }

    SnowFragOutput output;
    output.color = float4(color, 1.0);
    output.motion = screenMotion(input.outCurClip, input.outPrevClip);
    return output;
}
