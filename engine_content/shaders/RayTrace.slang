// Ray-traced preview of the current scene: one fragment per pixel traces camera rays through
// the frame's TLAS (the same one the shadow pass uses), follows reflection and refraction
// bounces, and writes the result over the raster image.
//
// The pass is a laboratory / reference renderer, not the game path: it costs one full-screen
// trace, so it runs at a low sample count and is meant to be switched on from the View menu.
// Materials come from the standard material UBO (`albedo_color`, `roughness`, `metallic`,
// `transmission`, `ior`), so the coefficients are edited in the material Inspector.

import engine.common;
import engine.geometry;

// Full-screen pass, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[[vk::binding(0, 0)]]
RaytracingAccelerationStructure tlas;

// Mirrors TraceMaterial in RayTracePass.cpp.
public struct TraceMaterial
{
    public float4 albedo;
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
    public float3   sunColor;
    public float    sunIntensity;
    public float3   ambient;
    public float    _pad2;
    public float    screenWidth;
    public float    screenHeight;
    public uint     samples;
    public uint     maxBounces;
    public uint     instanceCount;
    public uint     materialCount;
    public uint     sunShadows;
    public uint     seed;
    public TraceInstance* instances;
    public TraceMaterial* materials;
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

float3 randUnitVector(inout uint state)
{
    float z = rand01(state) * 2.0 - 1.0;
    float a = rand01(state) * 6.28318530718;
    float r = sqrt(max(0.0, 1.0 - z * z));
    return float3(r * cos(a), r * sin(a), z);
}

// ============================================================================
// SCENE QUERIES
// ============================================================================

struct Hit
{
    bool   hit;
    float  t;
    float3 position;
    float3 normal;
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

    // A mesh without normals falls back to the geometric normal of the hit triangle.
    if (dot(normal, normal) < 1.0e-8)
    {
        float3 a = FetchVertex(inst, i0);
        float3 b = FetchVertex(inst, i1);
        float3 c = FetchVertex(inst, i2);
        normal = normalize(cross(b - a, c - a));
    }
    else
    {
        normal = normalize(normal);
    }

    result.hit = true;
    result.t = query.CommittedRayT();
    result.position = origin + direction * result.t;
    result.instance = instanceIndex;
    result.normal = normal;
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

static const float PI_VALUE      = 3.14159265358979;
static const float MIN_ROUGHNESS = 0.045;   // same floor as Standard.slang
static const float DIELECTRIC_F0 = 0.04;

float distributionGGX(float NdotH, float rough)
{
    float a  = rough * rough;
    float a2 = a * a;
    float d  = NdotH * NdotH * (a2 - 1.0) + 1.0;
    return a2 / max(PI_VALUE * d * d, 1e-7);
}

float geometrySchlickGGX(float NdotX, float k)
{
    return NdotX / (NdotX * (1.0 - k) + k);
}

float geometrySmith(float NdotV, float NdotL, float rough)
{
    float r = rough + 1.0;
    float k = (r * r) / 8.0;
    return geometrySchlickGGX(NdotV, k) * geometrySchlickGGX(NdotL, k);
}

float3 fresnelSchlick(float cosTheta, float3 f0)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return f0 + (1.0 - f0) * (t2 * t2 * t);
}

// Fresnel with roughness for the environment/ambient term: a rough surface does not mirror
// its rim, so the grazing boost fades with roughness.
float3 fresnelSchlickRoughness(float cosTheta, float3 f0, float rough)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return f0 + (max(float3(1.0 - rough), f0) - f0) * (t2 * t2 * t);
}

float3 SkyRadiance(float3 direction)
{
    float up = saturate(direction.z);
    float3 sky = lerp(float3(0.62, 0.73, 0.88), float3(0.10, 0.28, 0.66), pow(up, 0.45));
    if (direction.z < 0.0)
        sky = lerp(sky, float3(0.16, 0.15, 0.14), saturate(-direction.z * 5.0));

    float cosAngle = dot(direction, pc.scene->sunDirection);
    sky += pc.scene->sunColor * pc.scene->sunIntensity *
           (smoothstep(0.9995, 0.9998, cosAngle) * 2.0 + pow(saturate(cosAngle), 96.0) * 0.3);
    return sky;
}

float3 TracePath(float3 origin, float3 direction, inout uint state)
{
    float3 radiance = float3(0.0, 0.0, 0.0);
    float3 throughput = float3(1.0, 1.0, 1.0);

    for (uint bounce = 0u; bounce < pc.scene->maxBounces; ++bounce)
    {
        Hit hit = Trace(origin, direction);
        if (!hit.hit)
        {
            radiance += throughput * SkyRadiance(direction);
            break;
        }

        TraceMaterial material = pc.scene->materials[pc.scene->instances[hit.instance].material];
        float3 albedo = material.albedo.rgb;
        // The mesh normal points out of the surface (the TLAS culls no faces), and its
        // orientation tells whether the ray enters or leaves a refractive medium. Shading uses
        // the flipped one; refraction must use the geometric side, otherwise a glass ray keeps
        // "entering" forever and never bends on the way out.
        bool front = dot(hit.normal, direction) < 0.0;
        float3 normal = front ? hit.normal : -hit.normal;

        // The same Cook-Torrance terms Standard.slang uses for its direct lights: a diffuse
        // lobe that disappears where the specular one takes the energy, and a GGX highlight.
        // Without the highlight a polished surface in the sun is just bright diffuse, which is
        // why the shadowed part (reflection only) used to look more "mirror" than the lit one.
        float3 V = -direction;
        float NdotV = max(dot(normal, V), 1e-4);
        float rough = clamp(material.roughness, MIN_ROUGHNESS, 1.0);
        float metal = saturate(material.metallic);
        float transmission = saturate(material.transmission);
        float3 f0 = lerp(float3(DIELECTRIC_F0), albedo, metal);
        bool transmissive = transmission > 0.001 && material.ior > 1.0;

        // Direct sun with a hard shadow ray. `sunDirection` already points from the surface
        // toward the light (the same convention Standard.slang uses), so it is L itself.
        float3 L = pc.scene->sunDirection;
        float NdotL = max(dot(normal, L), 0.0);
        if (NdotL > 0.0)
        {
            bool blocked = pc.scene->sunShadows != 0u &&
                           Occluded(hit.position + normal * 1.0e-3, L);
            if (!blocked)
            {
                float3 H = normalize(V + L);
                float NdotH = saturate(dot(normal, H));
                float VdotH = saturate(dot(V, H));
                float3 F = fresnelSchlick(VdotH, f0);
                float3 specular = distributionGGX(NdotH, rough) * geometrySmith(NdotV, NdotL, rough) * F /
                                  max(4.0 * NdotV * NdotL, 1e-4);
                // Metal reflects only, glass passes the diffuse part through instead of scattering it.
                float3 kD = (1.0 - F) * (1.0 - metal) * (1.0 - transmission);
                float3 radiance_sun = pc.scene->sunColor * pc.scene->sunIntensity;
                radiance += throughput * radiance_sun * NdotL * (kD * albedo / PI_VALUE + specular);
            }
        }

        // Ambient follows the same split; the specular half is the traced reflection below
        // rather than the raster shader's pseudo-IBL, so it is not added twice.
        float3 f_amb = fresnelSchlickRoughness(NdotV, f0, rough);
        float3 kD_amb = (1.0 - f_amb) * (1.0 - metal) * (1.0 - transmission);
        radiance += throughput * albedo * pc.scene->ambient * kD_amb;

        float3 reflected = reflect(direction, normal);
        if (rough > 0.02)
            reflected = normalize(reflected + randUnitVector(state) * rough * 0.5);
        if (dot(reflected, normal) < 0.0)
            reflected = normalize(reflected - 2.0 * dot(reflected, normal) * normal);

        if (transmissive)
        {
            // Glass reflects the environment at the Fresnel rate and passes the rest through,
            // so a sheet in the sun keeps a sheen instead of turning into white plastic. An
            // inside hit sees no sky, so only the entering surface adds the reflection.
            if (front)
                radiance += throughput * f_amb * SkyRadiance(reflected);

            float eta = front ? (1.0 / material.ior) : material.ior;
            float cosI = max(dot(-direction, normal), 1e-4);
            float k = 1.0 - eta * eta * (1.0 - cosI * cosI);
            if (k < 0.0)
            {
                // Total internal reflection: the refracted branch collapses to a mirror.
                direction = reflected;
                throughput *= albedo;
            }
            else
            {
                direction = normalize(eta * direction + (eta * cosI - sqrt(k)) * normal);
                throughput *= transmission * (1.0 - f_amb) * albedo;
            }
            origin = hit.position - normal * 1.0e-3;
        }
        else
        {
            direction = reflected;
            throughput *= f_amb;
            origin = hit.position + normal * 1.0e-3;
        }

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

// The ray-query capability is used unconditionally, so require it on the entry point: without
// it Slang silently raises the target profile and warns on every import.
[require(spirv, spvRayQueryKHR)]
[shader("fragment")]
float4 fsMain(float4 position : SV_Position) : SV_Target
{
    uint state = pcgHash(uint(position.y) * uint(pc.scene->screenWidth) + uint(position.x) + pc.scene->seed);

    float3 color = float3(0.0, 0.0, 0.0);
    for (uint sample = 0u; sample < pc.scene->samples; ++sample)
    {
        // Sample inside the pixel, so the image is anti-aliased and the rough reflections are
        // averaged over the frame instead of forming a visible pattern.
        float2 jitter = float2(rand01(state), rand01(state)) - 0.5;
        float2 pixel = position.xy + jitter;
        float2 ndc = pixel / float2(pc.scene->screenWidth, pc.scene->screenHeight) * 2.0 - 1.0;

        float4 farView = mul(float4(ndc, 1.0, 1.0), pc.scene->projInverse);
        float4 farWorld = mul(farView / farView.w, pc.scene->viewInverse);
        float3 direction = normalize(farWorld.xyz / farWorld.w - pc.scene->cameraPosition);

        color += TracePath(pc.scene->cameraPosition, direction, state);
    }
    color /= float(max(pc.scene->samples, 1u));

    // Reinhard tone map and gamma: the traced radiance is unbounded, the target is UNORM.
    color = color / (1.0 + color);
    color = pow(color, float3(1.0 / 2.2, 1.0 / 2.2, 1.0 / 2.2));
    return float4(color, 1.0);
}
