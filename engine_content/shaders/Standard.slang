// Default opaque PBR material (Cook-Torrance GGX, metallic/roughness workflow).
//
// Vertex data, the object table, the fragment block and the push-constant root come from
// engine.opaque / engine.geometry. The material owns its parameters; the shading terms come
// from engine.lighting, the same module the ray tracer uses.

import engine.common;
import engine.color;
import engine.environment;
import engine.geometry;
import engine.lighting;
import engine.opaque;
import engine.sky;
import engine.frame;

// The fragment stage samples albedo_map with the mesh UV and lights with the mesh normal.
// The material picker only offers this shader for meshes that have both.
public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL | ATTR_BIT_TEXCOORD0;

// ============================================================================
// MATERIAL
// ============================================================================

[[vk::binding(0, 1)]]
cbuffer MaterialUBO
{
    [color]
    uint   albedo_color;   // packed sRGB RGBA8: tint (rgb) + opacity (a)
    [range(0.0, 1.0, 2.0)]
    float  roughness;      // 0 = mirror, 1 = fully rough; the widget travels as roughness²
    [range(0.0, 1.0)]
    float  metallic;       // 0 = dielectric, 1 = metal
    [range(0.0, 1.0)]
    float  transmission;   // 0 = opaque, 1 = fully refractive; the ray tracer reads it
    [range(1.0, 3.0)]
    float  ior;            // index of refraction; 0 means "use the glass default" (1.5)
};

[[vk::binding(1, 1)]]
Sampler2D albedo_map;

// glTF metallic-roughness texture: G = roughness, B = metallic, R unused. Sampling it is
// what makes the factors mean something: exporters leave the factors absent (spec default
// 1.0) and put the real values here, so a material without it is fully rough metal and
// receives no diffuse light at all. An unbound sampler reads the engine default (white),
// which leaves the factors as authored.
[[vk::binding(2, 1)]]
Sampler2D metallic_roughness_map;

// ============================================================================
// ENTRY POINTS
// ============================================================================

[shader("vertex")]
PBRVSOutput mainVS(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

// Two targets out of one pass: the shaded colour and the screen motion of the surface. The
// upscaler reads both, and a second pass over the object table to produce the vectors would
// cost the whole opaque draw again.
struct PBRFragOutput
{
    float4 color  : SV_Target0;
    // Previous minus current clip position, in NDC: NGX scales it to render pixels itself.
    float2 motion : SV_Target1;
};

[shader("fragment")]
#if !defined(TRY_NO_RAY_TRACING)
// The shadow ray needs the SPIR-V ray-query capability. Without an explicit requirement Slang
// upgrades the profile on its own and logs a warning on every import; requiring it makes the
// target explicit and the import log quiet.
[require(spirv, spvRayQueryKHR)]
#endif
PBRFragOutput fsMain(PBRVSOutput input)
{
    // ---- 1. Material ----
    // The albedo texture is imported through an sRGB format, so the sampler already returned
    // linear values; the packed tint is decoded here. Both are multiplied in linear space.
    float4 texel = albedo_map.SampleBias(input.outTexCoord, pc.fragment->mipBias);
    float4 tint = UnpackColor(albedo_color);
    float3 albedo = texel.rgb * tint.rgb;

    float4 mr = metallic_roughness_map.SampleBias(input.outTexCoord, pc.fragment->mipBias);
    Surface surface = MakeSurface(albedo, roughness * mr.g, metallic * mr.b, transmission, ior);

    float3 N = normalize(input.outNormal);
    float3 V = normalize(pc.fragment->viewPos.xyz - input.outFragPos);

    // ---- 2. Sky light ----
    // The sun's diffuse and specular lobes are the same BRDF the point lights use; only the
    // radiance is occluded by a shadow ray. The ambient term is where the screen-space AO
    // belongs: it stands for the sky that the prepass showed is not reachable from here.
    // `screenSize` is the scene render target, so this addresses the AO target even when the
    // frame is rendered below the display resolution.
    //
    // The sky block is shared with the background and the ray tracer, so ambient, reflections
    // and the visible sky agree on the same atmosphere, sun elevation and weather.
    SkySettings sky = *pc.fragment->sky;
    DirectionalLight sunLight = pc.fragment->sun;
    bool hasSun = sunLight.direction.w > 0.5;
    float3 toLight = hasSun ? normalize(sunLight.direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = UnpackColorRgb(sunLight.color) * sunLight.intensity;

    float2 screenUv = input.position.xy / pc.fragment->screenSize;
    float ao = ao_map.Sample(screenUv).r;
    // The sky is sampled from the environment map the pass rendered this frame, not evaluated
    // here: the per-pixel sky model (clouds, stars, aurora) was the bulk of the shading cost.
    float3 skyIrradiance = SkyAmbient(sky, N, toLight, sunRadiance);
    float3 ambient = AmbientDiffuse(surface, skyIrradiance) +
                     AmbientSpecularRadiance(surface, N, V, SampleEnvironment(reflect(-V, N)), skyIrradiance);
    float3 color = ambient * ao;

    // ---- 3. Point lights ----
    // The loop is what a lit frame costs: the stress scene has 24 lights, while a pixel is
    // inside the reach of a handful of them. The reach test is exact rather than an
    // approximation - the attenuation window is zero at `dist >= radius` - so skipping here
    // changes what the frame costs, not what it shows.
    //
    // The radius arrives inverted and squared (`1/r^2`, packed by `CollectLight`), which turns
    // the reach test into one multiply and the falloff into the reciprocal square the distance
    // already needs. Both lobes share the per-pixel `DirectTerms`, so this loop pays one
    // reciprocal and one rsqrt per light that reaches the fragment.
    DirectTerms terms = MakeDirectTerms(surface, N, V);
    for (uint i = 0; i < pc.fragment->lightCount; i++)
    {
        PointLight light = pc.fragment->lights[i];

        float3 toLight = light.position_inv_radius2.xyz - input.outFragPos;
        float  dist2   = max(dot(toLight, toLight), 1e-8);
        float  q       = dist2 * light.position_inv_radius2.w;  // (distance / radius)^2
        if (q >= 1.0)
            continue;

        float invDist = rsqrt(dist2);
        float3 L = toLight * invDist;
        if (dot(N, L) <= 0.0)
            continue;

        // Inverse square with a window that reaches exactly zero at the authored radius:
        // `(1 - q^2)^2 / d^2`. Linear falloff (`1 - d/r`) is what the engine used before; it
        // made a light's reach a straight line and its brightness depend on the radius.
        float window = 1.0 - q * q;
        float attenuation = window * window * invDist * invDist;
        color += EvaluateDirect(terms, L, light.radiance.rgb * attenuation, 1.0);
    }

    // ---- 4. The scene's directional light (the sun) ----
    if (hasSun)
    {
        float3 L = toLight;
        // A surface facing away from the sun is unlit, not shadowed: its ray would be traced
        // only to multiply the result by zero. On the stress scene the room's back faces are a
        // third of the frame, and the trace is the most expensive thing per pixel.
        float shadow = dot(N, L) > 0.0 ? sunShadow(input.outFragPos, N, L) : 0.0;
        // Weather dims the direct sun; the sky block is where the weather lives, so the
        // raster path, the traced path and the background all agree on it.
        color += EvaluateDirect(terms, L, SkySunLight(sky, L, sunRadiance), shadow);
    }

    PBRFragOutput output;
    output.color  = float4(color, texel.a * tint.a);  // alpha = albedo tint * texture alpha
    output.motion = screenMotion(input.outCurClip, input.outPrevClip);
    return output;
}
