// Ray-traced preview of the current scene: one fragment per pixel traces camera rays through
// the frame's TLAS (the same one the shadow pass uses), follows reflection and refraction
// bounces, and writes the result over the raster image.
//
// The pass is a laboratory / reference renderer, not the game path: it costs one full-screen
// trace, so it runs at a low sample count and is meant to be switched on from the View menu.
// Materials come from the standard material UBO (`albedo_color`, `roughness`, `metallic`,
// `transmission`, `ior`), so the coefficients are edited in the material Inspector.

import engine.color;
import engine.common;
import engine.geometry;
import engine.lighting;
import engine.sky;

// Full-screen pass, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[[vk::binding(0, 0)]]
RaytracingAccelerationStructure tlas;

// Mirrors TraceMaterial in RayTracePass.cpp.
public struct TraceMaterial
{
    public uint   color;        // packed sRGB RGBA8, see engine/color.slang
    public float  roughness;
    public float  metallic;
    public float  ior;
    public float  transmission;
};

// Mirrors TraceInstance in RayTracePass.cpp: the per-draw object record plus the index stream.
// `indices16` and `indices32` point at the same buffer; `indexWidth` says which view to use.
public struct TraceInstance
{
    public float4x4 model;
    public float4x4 normalMatrix;
    public float3*  positions;
    public uint*    attributes;
    public uint8_t* indices8;
    public uint16_t* indices16;
    public uint*    indices32;
    public uint     attributeFlags;
    public uint     attributeStride;
    public uint     indexWidth;
    public uint     material;
    public uint     valid;
    public uint     _pad0;
};

// Mirrors TraceSceneGPU in RayTracePass.cpp.
public struct TraceScene
{
    public float4x4 viewInverse;
    public float4x4 projInverse;
    public float3   cameraPosition;
    public float    _pad0;
    public float3   sunDirection;   // points from the surface toward the light
    public float    _pad1;
    public uint     sunColor;       // packed sRGB RGBA8
    public float    sunIntensity;
    public float    screenWidth;
    public float    screenHeight;
    public uint     samples;
    public uint     maxBounces;
    public uint     instanceCount;
    public uint     materialCount;
    public uint     sunShadows;
    public uint     seed;
    public uint     historySample;  // 0 = the history is ignored (a reset frame)
    public float4*  history;        // one linear radiance value per pixel, accumulated across frames
    public TraceInstance* instances;
    public TraceMaterial* materials;
    public uint     historyEnabled;  // 0 = no buffer this frame: do not touch `history`
};

struct RayTracePushConstants
{
    TraceScene* scene;
};

[vk::push_constant] RayTracePushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

// ============================================================================
// RANDOM
// ============================================================================

uint pcgHash(uint value)
{
    uint state = value * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float rand01(inout uint state)
{
    state = pcgHash(state);
    return float(state) * (1.0 / 4294967295.0);
}


// ============================================================================
// SCENE QUERIES
// ============================================================================

struct Hit
{
    bool   hit;
    float  t;
    float3 position;
    float3 normal;      //! interpolated (smooth) normal, for shading only
    float3 geometric;   //! the hit triangle's face normal, for ray offsets and the medium side
    uint   instance;
};

float3 FetchVertex(TraceInstance inst, uint vertex)
{
    return inst.positions[vertex];
}

uint FetchIndex(TraceInstance inst, uint at)
{
    if (inst.indexWidth == 1u)
        return uint(inst.indices8[at]);
    if (inst.indexWidth == 2u)
        return uint(inst.indices16[at]);
    return inst.indices32[at];
}

float3 FetchWorldNormal(TraceInstance inst, uint vertex)
{
    uint dwordOffset = getAttributeDwordOffset(inst.attributeFlags, ATTR_BIT_NORMAL);
    uint word = inst.attributes[vertex * (inst.attributeStride >> 2u) + dwordOffset];
    float3 local = normalize(unpackSnorm4x8(word).xyz);
    return normalize(mul(local, (float3x3)inst.normalMatrix));
}

Hit Trace(float3 origin, float3 direction)
{
    Hit result;
    result.hit = false;
    result.t = 0.0;
    result.position = origin;
    result.normal = float3(0.0, 0.0, 1.0);
    result.instance = 0u;

    RayDesc ray;
    ray.Origin = origin;
    ray.Direction = direction;
    ray.TMin = 0.0;
    ray.TMax = 1.0e6;

    RayQuery<RAY_FLAG_NONE> query;
    query.TraceRayInline(tlas, RAY_FLAG_NONE, 0xFF, ray);
    query.Proceed();

    if (query.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
        return result;

    uint instanceIndex = query.CommittedInstanceIndex();
    if (instanceIndex >= pc.scene->instanceCount)
        return result;

    TraceInstance inst = pc.scene->instances[instanceIndex];
    if (inst.valid == 0u)
        return result;

    uint primitive = query.CommittedPrimitiveIndex();
    uint i0 = FetchIndex(inst, primitive * 3u + 0u);
    uint i1 = FetchIndex(inst, primitive * 3u + 1u);
    uint i2 = FetchIndex(inst, primitive * 3u + 2u);

    float2 bary = query.CommittedTriangleBarycentrics();
    float3 n0 = FetchWorldNormal(inst, i0);
    float3 n1 = FetchWorldNormal(inst, i1);
    float3 n2 = FetchWorldNormal(inst, i2);
    float3 normal = n0 * (1.0 - bary.x - bary.y) + n1 * bary.x + n2 * bary.y;

    // The real face normal, independent of the interpolated one. The mesh winding is outward,
    // so this is the outward normal the ray offset and the entering/leaving test need: a
    // smoothed normal at a sharp corner points into the neighbouring face, and offsetting a
    // ray along it starts the reflection inside the solid (a black edge).
    float3 a = FetchVertex(inst, i0);
    float3 b = FetchVertex(inst, i1);
    float3 c = FetchVertex(inst, i2);
    float3 geometric = cross(b - a, c - a);
    if (dot(geometric, geometric) < 1.0e-16)
        geometric = float3(0.0, 0.0, 1.0);
    else
        geometric = normalize(geometric);

    // A mesh without normals falls back to the geometric normal.
    if (dot(normal, normal) < 1.0e-8)
        normal = geometric;
    else
        normal = normalize(normal);

    result.hit = true;
    result.t = query.CommittedRayT();
    result.position = origin + direction * result.t;
    result.instance = instanceIndex;
    result.normal = normal;
    result.geometric = geometric;
    return result;
}

bool Occluded(float3 origin, float3 direction)
{
    RayDesc ray;
    ray.Origin = origin;
    ray.Direction = direction;
    ray.TMin = 0.0;
    ray.TMax = 1.0e5;

    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
    query.TraceRayInline(tlas, RAY_FLAG_NONE, 0xFF, ray);
    query.Proceed();
    return query.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
}

// ============================================================================
// SHADING
// ============================================================================

//! Radiance an escaping ray sees: the shared sky gradient plus the sun's halo. The visible
//! disc belongs to the sky pass; a reflection only needs the glow.
float3 SkyRadiance(float3 direction, float3 toLight, float3 sunRadiance)
{
    return SkyGradient(direction) + SkyGlow(direction, toLight, sunRadiance);
}

//! Roughness up to which a reflection is a ray and not a lobe. GGX uses `roughness` squared
//! as its width, so 0.15 is a few degrees: narrower than that the mirror ray is the lobe.
static const float MIRROR_ROUGHNESS = 0.15;

float3 TracePath(float3 origin, float3 direction, float footprint, inout uint state)
{
    float3 radiance = float3(0.0, 0.0, 0.0);
    float3 throughput = float3(1.0, 1.0, 1.0);

    const float3 L = pc.scene->sunDirection;
    const float3 sunRadiance = UnpackColorRgb(pc.scene->sunColor) * pc.scene->sunIntensity;

    for (uint bounce = 0u; bounce < pc.scene->maxBounces; ++bounce)
    {
        Hit hit = Trace(origin, direction);
        if (!hit.hit)
        {
            radiance += throughput * SkyRadiance(direction, L, sunRadiance);
            break;
        }

        TraceMaterial material = pc.scene->materials[pc.scene->instances[hit.instance].material];

        // The face normal points out of the surface (the TLAS culls no faces) and tells whether
        // the ray enters or leaves a refractive medium. Shading uses the interpolated normal
        // flipped to the ray's side; a bounce ray is offset along the face, because a smoothed
        // normal at a sharp corner leans into the neighbouring face and starts the ray inside
        // the solid.
        bool front = dot(hit.geometric, direction) < 0.0;
        // Shading is oriented by the interpolated normal itself: the hit's face can disagree
        // with it at a grazing angle, and flipping the smooth normal by the face turns that
        // disagreement into per-pixel dark speckles.
        float3 normal = dot(hit.normal, direction) > 0.0 ? -hit.normal : hit.normal;
        float3 V      = -direction;

        Surface surface = MakeSurface(UnpackColorRgb(material.color), material.roughness, material.metallic,
                                      material.transmission, material.ior, footprint);

        // Direct sun with a hard shadow ray, through the same BRDF the raster path uses.
        // `sunDirection` already points from the surface toward the light, so it is L itself.
        // The origin is offset along the shading normal by the same `SHADOW_BIAS` the raster
        // path uses: the shadow ray is grazing exactly where the smooth normal and the facets
        // disagree, and the shorter face-normal offset let it hit its own triangle.
        float shadow = 1.0;
        if (dot(normal, L) > 0.0 && pc.scene->sunShadows != 0u &&
            Occluded(hit.position + normal * SHADOW_BIAS, L))
            shadow = 0.0;
        radiance += throughput * EvaluateDirect(surface, normal, V, L, sunRadiance, shadow, SUN_DISC_EDGE);

        // Diffuse sky light. The specular half is the traced reflection below, not a separate
        // term, so it is not added twice.
        radiance += throughput * AmbientDiffuse(surface, SkyAmbient(normal));

        // A lobe wide enough to blur the room is not something four rays can integrate: a
        // stochastic sample of a high-contrast room lands either on the bright side or on the
        // dark one, so the reflection collapses into the five levels k/4 and follows the
        // scene's edges as rings on walls and streaks along floors. It also flickers while
        // the camera moves. The raster path answers the same question analytically
        // (`AmbientSpecular`), so a surface past the mirror roughness takes that stand-in and
        // the path ends there, while a mirror keeps one sharp ray. Nothing in the reflection
        // is stochastic any more.
        float3 reflected = reflect(direction, normal);
        float3 f_amb = FresnelSchlickRoughness(max(dot(normal, V), 1e-4), surface.f0, surface.roughness);

        if (surface.transmissive)
        {
            // Glass reflects the environment at the Fresnel rate and passes the rest through,
            // so a sheet in the sun keeps a sheen instead of turning into white plastic. An
            // inside hit sees no sky, so only the entering surface adds the reflection.
            if (front)
                radiance += throughput * f_amb * SkyRadiance(reflected, L, sunRadiance);

            float eta = front ? (1.0 / surface.ior) : surface.ior;
            float cosI = max(dot(-direction, normal), 1e-4);
            float k = 1.0 - eta * eta * (1.0 - cosI * cosI);
            if (k < 0.0)
            {
                // Total internal reflection: the refracted branch collapses to a mirror.
                direction = reflected;
                throughput *= surface.albedo;
            }
            else
            {
                direction = normalize(eta * direction + (eta * cosI - sqrt(k)) * normal);
                throughput *= surface.transmission * (1.0 - f_amb) * surface.albedo;
            }
        }
        else if (surface.roughness < MIRROR_ROUGHNESS)
        {
            // The weight is `f0`, not the Fresnel of a sampled half-vector: at the roughness
            // that fills a room `V·H` sits near zero most of the time and that Fresnel sits
            // near one, which washed every surface out with a grazing sheen.
            direction = reflected;
            throughput *= surface.f0;
        }
        else
        {
            radiance += throughput * AmbientSpecular(surface, normal, V);
            break;
        }

        // Start the next ray on the side it is actually travelling to: a refracted ray that
        // leaves the glass must not start inside it, and a total-internal-reflection ray stays
        // inside. The face normal decides the side, so a smooth normal cannot push the origin
        // into the solid.
        float side = dot(direction, hit.geometric) >= 0.0 ? 1.0 : -1.0;
        origin = hit.position + hit.geometric * side * 2.0e-3;

        // Early out once the remaining energy cannot change the pixel.
        if (max(throughput.x, max(throughput.y, throughput.z)) < 0.01)
            break;
    }

    return radiance;
}

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 1.0, 1.0);
    return output;
}

//! The primary ray through a pixel, for the pixel `position.xy` and for the probe rays that
//! measure how far the surface turns from one pixel to the next.
float3 PrimaryDirection(float2 pixel)
{
    float2 ndc = pixel / float2(pc.scene->screenWidth, pc.scene->screenHeight) * 2.0 - 1.0;
    float4 farView = mul(float4(ndc, 1.0, 1.0), pc.scene->projInverse);
    float4 farWorld = mul(farView / farView.w, pc.scene->viewInverse);
    return normalize(farWorld.xyz / farWorld.w - pc.scene->cameraPosition);
}

// How far the surface may turn across a pixel before the pixel stops being a point. A hit on
// another object gives a huge difference, so the measurement is capped.
static const float MAX_FOOTPRINT = 0.3;

// The ray-query capability is used unconditionally, so require it on the entry point: without
// it Slang silently raises the target profile and warns on every import.
[require(spirv, spvRayQueryKHR)]
[shader("fragment")]
float4 fsMain(float4 position : SV_Position) : SV_Target
{
    uint state = pcgHash(uint(position.y) * uint(pc.scene->screenWidth) + uint(position.x) + pc.scene->seed);

    // How far the normal turns across a pixel, measured by tracing the pixel to the right and
    // the pixel above. A traced hit carries no derivatives, and a highlight narrower than a
    // pixel is exactly the dotted line this is here to remove. Two extra primary rays cost far
    // less than the four paths below, and they run once per pixel rather than per sample.
    float footprint = 0.0;
    Hit centre = Trace(pc.scene->cameraPosition, PrimaryDirection(position.xy));
    if (centre.hit)
    {
        Hit right = Trace(pc.scene->cameraPosition, PrimaryDirection(position.xy + float2(1.0, 0.0)));
        Hit up = Trace(pc.scene->cameraPosition, PrimaryDirection(position.xy + float2(0.0, 1.0)));
        if (right.hit)
            footprint = length(right.normal - centre.normal);
        if (up.hit)
            footprint = max(footprint, length(up.normal - centre.normal));
        footprint = min(footprint, MAX_FOOTPRINT);
    }

    float3 color = float3(0.0, 0.0, 0.0);
    for (uint sample = 0u; sample < pc.scene->samples; ++sample)
    {
        // Sample inside the pixel, so the image is anti-aliased instead of stepping along edges.
        float2 jitter = float2(rand01(state), rand01(state)) - 0.5;
        float3 direction = PrimaryDirection(position.xy + jitter);

        color += TracePath(pc.scene->cameraPosition, direction, footprint, state);
    }
    color /= float(max(pc.scene->samples, 1u));

    // The tracer is stochastic: four samples per pixel would flicker forever. Each frame
    // blends into a history buffer instead, and the pass resets the sample index when the
    // camera or the scene changes; while the camera moves the image is just the current
    // frame, and a still image converges.
    // The buffer exists only in accumulate mode. The flag guards the write as well as the read:
    // the pass does not allocate a buffer otherwise, and writing through the null pointer took
    // the whole device down.
    uint2 pixel = uint2(position.xy);
    uint width = uint(pc.scene->screenWidth);
    uint height = uint(pc.scene->screenHeight);
    if (pc.scene->historyEnabled != 0u && pixel.x < width && pixel.y < height)
    {
        uint index = pixel.y * width + pixel.x;
        // Sample 0 writes the first value; reading it before would mix in uninitialised
        // memory (and a NaN there would poison the whole history through the lerp).
        if (pc.scene->historySample > 0u)
            color = lerp(pc.scene->history[index].rgb, color, 1.0 / float(pc.scene->historySample + 1u));
        pc.scene->history[index] = float4(color, 1.0);
    }

    // Written as linear radiance, exactly like the raster path writes Standard.slang's output:
    // SceneColor is the same 8-bit target and the viewport converts it once on display. Tone
    // mapping here would convert it a second time, which washed the traced image out and
    // squeezed the gradients into so few of the 255 levels that they stepped into bands.
    return float4(color, 1.0);
}
