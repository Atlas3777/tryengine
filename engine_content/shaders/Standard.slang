// Default opaque PBR material (Cook-Torrance GGX, metallic/roughness workflow).
//
// Vertex data, the object table, the fragment block and the push-constant root come from
// engine.opaque / engine.geometry. The material owns its parameters; the shading terms come
// from engine.lighting, the same module the ray tracer uses.

import engine.common;
import engine.color;
import engine.geometry;
import engine.lighting;
import engine.opaque;
import engine.sky;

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

// TRY_NO_RAY_TRACING_SUPPORTED: the artifact also carries a variant compiled without
// VK_KHR_ray_query, for devices that cannot trace. The importer compiles this file twice; the
// variant below removes the acceleration structure and turns the shadow ray into "lit".
#if !defined(TRY_NO_RAY_TRACING)
// The scene's triangle acceleration structure, used for the sun's shadow ray. It is a pass
// resource (set 0) pushed by OpaquePass every draw: the structure is rebuilt each frame, so
// it cannot live in the per-material set.
[[vk::binding(0, 0)]]
RaytracingAccelerationStructure tlas;
#endif

// Screen-space ambient occlusion of the frame, resolved at half resolution by `SsaoPass` and
// `SsaoBlurPass` before this draw. It attenuates the sky term only: direct light is already
// a shadowed quantity, and multiplying it by AO would darken a lamp-lit wall for no reason.
// This is a pass resource (set 0) pushed once per shader, like the TLAS; a shader without
// the binding simply gets no AO.
[[vk::binding(1, 0)]]
Sampler2D ao_map;

// One shadow ray from the shaded point toward the sun. The instances in the TLAS are built
// without face culling, so a closed mesh blocks the ray from every side; the surface offset
// keeps the ray from immediately hitting the triangle it starts on.
float sunShadow(float3 worldPos, float3 normal, float3 toLight)
{
#if defined(TRY_NO_RAY_TRACING)
    return 1.0;
#else
    if (pc.fragment->sun.castShadows < 0.5)
        return 1.0;

    RayDesc ray;
    ray.Origin    = worldPos + normal * SHADOW_BIAS;
    ray.Direction = toLight;
    ray.TMin      = 0.0;
    ray.TMax      = 1.0e4;

    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
    query.TraceRayInline(tlas, RAY_FLAG_NONE, 0xFF, ray);
    query.Proceed();

    return query.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0.0 : 1.0;
#endif
}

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
    float2 screenUv = input.position.xy / pc.fragment->screenSize;
    float ao = ao_map.Sample(screenUv).r;
    float3 ambient = AmbientDiffuse(surface, SkyAmbient(N)) + AmbientSpecular(surface, N, V);
    float3 color = ambient * ao;

    // ---- 3. Point lights ----
    for (uint i = 0; i < pc.fragment->lightCount; i++)
    {
        PointLight light = pc.fragment->lights[i];

        float3 lightVec = light.position_radius.xyz - input.outFragPos;
        float  dist     = length(lightVec);
        float  radius   = max(light.position_radius.w, 0.0001);
        float3 L        = lightVec / max(dist, 0.0001);

        float3 radiance = UnpackColorRgb(light.color) * light.intensity * PointLightAttenuation(dist, radius);
        color += EvaluateDirect(surface, N, V, L, radiance, 1.0);
    }

    // ---- 4. The scene's directional light (the sun) ----
    DirectionalLight sunLight = pc.fragment->sun;
    if (sunLight.direction.w > 0.5)
    {
        float3 L = normalize(sunLight.direction.xyz);
        float  shadow = sunShadow(input.outFragPos, N, L);
        float3 radiance = UnpackColorRgb(sunLight.color) * sunLight.intensity;
        color += EvaluateDirect(surface, N, V, L, radiance, shadow);
    }

    PBRFragOutput output;
    output.color  = float4(color, texel.a * tint.a);  // alpha = albedo tint * texture alpha
    output.motion = screenMotion(input.outCurClip, input.outPrevClip);
    return output;
}
