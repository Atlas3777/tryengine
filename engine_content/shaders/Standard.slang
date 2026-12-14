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

// The sun's cascaded shadow map: one array layer per cascade, filled by `CsmPass` before this
// draw. Depth only, so the sample is a plain depth compare; the shader selects the cascade by
// camera distance and filters nine texels around the point.
//
// Point sampled on purpose: a linear filter over depth would average two surfaces into a
// depth neither of them has, and the compare would then be against a surface in mid-air.
[[vk::binding(2, 0)]]
Sampler2DArray shadow_map;

// Percentage-closer filtering inside one cascade.
//
// The sample is moved along the surface normal by two texels before it is compared: that is
// what removes the acne a pure depth bias has to trade against peter-panning, because it
// changes where the depth is read rather than how much is subtracted from it. The remaining
// slope-scaled bias covers the flat surfaces the offset does not reach.
float cascadeShadow(uint layer, float3 worldPos, float3 normal, float3 toLight)
{
    ShadowCascade cascade = pc.fragment->shadow.cascades[layer];
    float texelWorld = cascade.params.x;
    float depthRange = max(cascade.params.y, 0.001);

    float4 clip = mul(float4(worldPos + normal * (texelWorld * 2.0), 1.0), cascade.viewProj);
    // Clip space goes to texels the same way for the pass and for this sample: `CsmPass` draws
    // with exactly this `viewProj`, and Vulkan NDC +Y runs down the framebuffer, so the map's V
    // grows with `clip.y` and no axis is flipped. Inverting V here mirrors the sample: the map
    // still holds the scene, the compare then touches a texel of *another* surface and the
    // shadows land away from their casters instead of disappearing.
    float2 uv = clip.xy * 0.5 + 0.5;
    // Outside the cascade's box the depth means nothing: the point is not covered by this
    // slice, and it is lit rather than shadowed by whatever the clamped edge holds.
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0)
        return 1.0;

    float ndotl = saturate(dot(normal, toLight));
    // In meters, then divided by the cascade's depth span: the bias has to follow the surface
    // tilt, not the range, so it moves with `params.y` instead of being a fixed normalized
    // epsilon. That epsilon used to hide the shadow entirely once the range grew.
    float bias = max(0.004, 0.02 + 0.08 * (1.0 - ndotl)) / depthRange;
    float reference = clip.z - bias;

    float2 texel = float2(1.0 / float(pc.fragment->shadow.mapWidth), 1.0 / float(pc.fragment->shadow.mapHeight));
    float lit = 0.0;
    for (int y = -1; y <= 1; ++y)
    {
        for (int x = -1; x <= 1; ++x)
        {
            float stored = shadow_map.Sample(float3(uv + float2(x, y) * texel, float(layer))).r;
            lit += reference <= stored ? 1.0 : 0.0;
        }
    }
    return lit * (1.0 / 9.0);
}

// One shadow test for the sun: cascaded shadow maps when the frame fitted them, otherwise a
// ray query against the scene's TLAS. `CsmPass` publishes zero cascades when the feature is
// off, when the sun is authored without shadows, or when its own shader is missing — so a
// device without ray tracing still gets raster shadows, and one with it can compare the two
// paths from the same build.
float sunShadow(float3 worldPos, float3 normal, float3 toLight)
{
    uint cascadeCount = pc.fragment->shadow.count;
    if (cascadeCount > 0u)
    {
        float viewDepth = -mul(float4(worldPos, 1.0), pc.fragment->camera->view).z;
        for (uint i = 0; i < cascadeCount; ++i)
        {
            if (viewDepth <= pc.fragment->shadow.cascades[i].params.w)
                return cascadeShadow(i, worldPos, normal, toLight);
        }
        // Beyond the last split the sun is not shadowed: cheaper than a clipmap, and the cut
        // sits far enough away to be invisible on the scene this engine targets.
        return 1.0;
    }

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
    float3 ambient = AmbientDiffuse(surface, SkyAmbient(sky, N, toLight, sunRadiance)) +
                     AmbientSpecular(surface, N, V, sky, toLight, sunRadiance);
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
