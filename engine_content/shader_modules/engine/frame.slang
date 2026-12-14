// Pass resources of the opaque frame and the sun shadow test every material shader uses.
//
// The bindings and their indexes live here so a material that imports this module reads the
// frame through the same set-0 slots as `Standard`: OpaquePass pushes the resources by the
// reflected binding name, and the node order of the pass describes the same three images.
// A material that does not import the module simply gets no AO and no sun shadow, which is
// what `GridMaterial` does.

import engine.common;
import engine.geometry;
import engine.lighting;
import engine.opaque;

// TRY_NO_RAY_TRACING_SUPPORTED: the artifact also carries a variant compiled without
// VK_KHR_ray_query, for devices that cannot trace. The importer compiles the shader twice; the
// variant below removes the acceleration structure and turns the shadow ray into "lit".
#if !defined(TRY_NO_RAY_TRACING)
// The scene's triangle acceleration structure, used for the sun's shadow ray. It is a pass
// resource (set 0) pushed by OpaquePass every draw: the structure is rebuilt each frame, so
// it cannot live in the per-material set.
[[vk::binding(0, 0)]]
public RaytracingAccelerationStructure tlas;
#endif

// Screen-space ambient occlusion of the frame, resolved at half resolution by `SsaoPass` and
// `SsaoBlurPass` before any opaque draw. It attenuates the sky term only: direct light is
// already a shadowed quantity, and multiplying it by AO would darken a lamp-lit wall for no
// reason. A pass resource (set 0) pushed once per shader, like the TLAS.
[[vk::binding(1, 0)]]
public Sampler2D ao_map;

// The sun's cascaded shadow map: one array layer per cascade, filled by `CsmPass` before the
// opaque draws. Depth only, so the sample is a plain depth compare; the shader selects the
// cascade by camera distance and filters nine texels around the point.
//
// Point sampled on purpose: a linear filter over depth would average two surfaces into a
// depth neither of them has, and the compare would then be against a surface in mid-air.
[[vk::binding(2, 0)]]
public Sampler2DArray shadow_map;

// Percentage-closer filtering inside one cascade.
//
// The sample is moved along the surface normal by two texels before it is compared: that is
// what removes the acne a pure depth bias has to trade against peter-panning, because it
// changes where the depth is read rather than how much is subtracted from it. The remaining
// slope-scaled bias covers the flat surfaces the offset does not reach.
public float cascadeShadow(uint layer, float3 worldPos, float3 normal, float3 toLight)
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
public float sunShadow(float3 worldPos, float3 normal, float3 toLight)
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
