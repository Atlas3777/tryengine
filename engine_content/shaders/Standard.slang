// Default opaque PBR material (Cook-Torrance GGX, metallic/roughness workflow).
//
// Vertex data, the object table, the fragment block and the push-constant root come from
// engine.opaque / engine.geometry; this file owns only the material parameters, the vertex
// entry point and the BRDF.

import engine.common;
import engine.geometry;
import engine.opaque;

// The fragment stage samples albedo_map with the mesh UV and lights with the mesh normal.
// The material picker only offers this shader for meshes that have both.
public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL | ATTR_BIT_TEXCOORD0;

// ============================================================================
// MATERIAL
// ============================================================================

[[vk::binding(0, 1)]]
cbuffer MaterialUBO
{
    float4 albedo_color;   // albedo texture tint (rgb) + opacity (a)
    float  roughness;      // 0 = mirror, 1 = fully rough
    float  metallic;       // 0 = dielectric, 1 = metal
    float  transmission;   // 0 = opaque, 1 = fully refractive; read by the ray tracer only
    float  ior;            // index of refraction; 0 means "use the glass default" (1.5)
    float2 _padding;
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

// The scene's triangle acceleration structure, used for the sun's shadow ray. It is a pass
// resource (set 0) pushed by OpaquePass every draw: the structure is rebuilt each frame, so
// it cannot live in the per-material set.
[[vk::binding(0, 0)]]
RaytracingAccelerationStructure tlas;

static const float PI            = 3.14159265358979;
static const float MIN_ROUGHNESS = 0.045;  // otherwise the highlight falls below a pixel -> NaN/aliasing
static const float DIELECTRIC_F0 = 0.04;

// --- BRDF terms ---

float3 fresnelSchlick(float cosTheta, float3 F0)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return F0 + (1.0 - F0) * (t2 * t2 * t);
}

// Fresnel with roughness for ambient/IBL, so rough metal does not mirror its rim.
float3 fresnelSchlickRoughness(float cosTheta, float3 F0, float rough)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return F0 + (max(float3(1.0 - rough), F0) - F0) * (t2 * t2 * t);
}

// NDF: roughness directly sets the width and height of the highlight.
float distributionGGX(float NdotH, float rough)
{
    float a  = rough * rough;
    float a2 = a * a;
    float d  = NdotH * NdotH * (a2 - 1.0) + 1.0;
    return a2 / max(PI * d * d, 1e-7);
}

float geometrySchlickGGX(float NdotX, float k)
{
    return NdotX / (NdotX * (1.0 - k) + k);
}

// Microfacet self-shadowing; grows with roughness.
float geometrySmith(float NdotV, float NdotL, float rough)
{
    float r = rough + 1.0;
    float k = (r * r) / 8.0;               // k for direct lights (Epic)
    return geometrySchlickGGX(NdotV, k) * geometrySchlickGGX(NdotL, k);
}

// One shadow ray from the shaded point toward the sun. The instances in the TLAS are built
// without face culling, so a closed mesh blocks the ray from every side; the surface offset
// keeps the ray from immediately hitting the triangle it starts on. A scene whose sun has
// `cast_shadows` off (params.x < 0.5) returns full lighting.
float sunShadow(float3 worldPos, float3 normal, float3 toLight)
{
    if (pc.fragment->sun.params.x < 0.5)
        return 1.0;

    RayDesc ray;
    ray.Origin    = worldPos + normal * 0.02;
    ray.Direction = toLight;
    ray.TMin      = 0.0;
    ray.TMax      = 1.0e4;

    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
    query.TraceRayInline(tlas, RAY_FLAG_NONE, 0xFF, ray);
    query.Proceed();

    return query.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0.0 : 1.0;
}

// ============================================================================
// ENTRY POINTS
// ============================================================================

[shader("vertex")]
PBRVSOutput mainVS(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

[shader("fragment")]
// The shadow ray needs the SPIR-V ray-query capability. Without an explicit requirement Slang
// upgrades the profile on its own and logs a warning on every import; requiring it makes the
// target explicit and the import log quiet.
[require(spirv, spvRayQueryKHR)]
float4 fsMain(PBRVSOutput input) : SV_Target
{
    // ---- 1. Material: albedo_color tints the actual texture ----
    float4 baseColor = albedo_map.Sample(input.outTexCoord) * albedo_color;
    float3 albedo    = baseColor.rgb;

    // Local names so the fields are not shadowed by the cbuffer. Both factors multiply the
    // texture: the material keeps its authored tint and the texture carries the per-texel
    // detail.
    float4 mr    = metallic_roughness_map.Sample(input.outTexCoord);
    float  metal = saturate(metallic * mr.b);
    float  rough = clamp(roughness * mr.g, MIN_ROUGHNESS, 1.0);

    float3 N = normalize(input.outNormal);
    float3 V = normalize(pc.fragment->viewPos.xyz - input.outFragPos);
    float  NdotV = max(dot(N, V), 1e-4);

    // ---- 2. metallic sets the reflection colour F0 ----
    // dielectric -> 0.04 (colourless highlight), metal -> the albedo colour itself
    float3 F0 = lerp(float3(DIELECTRIC_F0), albedo, metal);

    float3 diffuseAccum  = float3(0.0);
    float3 specularAccum = float3(0.0);

    for (uint i = 0; i < pc.fragment->lightCount; i++)
    {
        PointLight light = pc.fragment->lights[i];

        float3 lightVec = light.position_radius.xyz - input.outFragPos;
        float  dist     = length(lightVec);
        float  radius   = max(light.position_radius.w, 0.0001);
        float3 L        = lightVec / max(dist, 0.0001);
        float3 H        = normalize(V + L);

        float NdotL = dot(N, L);
        if (NdotL <= 0.0) continue;            // light behind the surface: neither diffuse nor specular
        NdotL = saturate(NdotL);

        float NdotH = saturate(dot(N, H));
        float VdotH = saturate(dot(V, H));

        // Attenuation is kept as in the original, so scene brightness does not change.
        float  attenuation = saturate(1.0 - dist / radius);
        float3 radiance    = light.color_intensity.rgb * light.color_intensity.w * attenuation;

        float  D = distributionGGX(NdotH, rough);
        float  G = geometrySmith(NdotV, NdotL, rough);
        float3 F = fresnelSchlick(VdotH, F0);

        float3 specular = (D * G * F) / max(4.0 * NdotV * NdotL, 1e-4);

        // ---- 3. Energy conservation: metal has no diffuse, reflected light is not scattered ----
        float3 kD = (1.0 - F) * (1.0 - metal);

        diffuseAccum  += kD * (albedo / PI) * radiance * NdotL;
        specularAccum += specular          * radiance * NdotL;
    }

    // ---- Ambient also depends on the material (a stub until IBL lands) ----
    float3 F_amb  = fresnelSchlickRoughness(NdotV, F0, rough);
    float3 kD_amb = (1.0 - F_amb) * (1.0 - metal);
    float3 ambient = pc.fragment->ambientColor.rgb * albedo * kD_amb;
    // Cheap pseudo-IBL: without it a metal object in shadow would be black.
    float3 ambientSpec = pc.fragment->ambientColor.rgb * F_amb * (1.0 - rough) * 0.5;

    // ---- 4. The scene's directional light (the sun) ----
    // Same BRDF as the point lights; the only difference is that the ray-query shadow ray
    // modulates the radiance, so the term disappears behind geometry.
    DirectionalLight sunLight = pc.fragment->sun;
    if (sunLight.direction.w > 0.5) {
        float3 L     = normalize(sunLight.direction.xyz);
        float  NdotL = dot(N, L);
        if (NdotL > 0.0) {
            NdotL = saturate(NdotL);

            float3 H     = normalize(V + L);
            float  NdotH = saturate(dot(N, H));
            float  VdotH = saturate(dot(V, H));

            float  shadow   = sunShadow(input.outFragPos, N, L);
            float3 radiance = sunLight.colorIntensity.rgb * sunLight.colorIntensity.w * shadow;

            float  D = distributionGGX(NdotH, rough);
            float  G = geometrySmith(NdotV, NdotL, rough);
            float3 F = fresnelSchlick(VdotH, F0);

            float3 specular = (D * G * F) / max(4.0 * NdotV * NdotL, 1e-4);
            float3 kD       = (1.0 - F) * (1.0 - metal);

            diffuseAccum  += kD * (albedo / PI) * radiance * NdotL;
            specularAccum += specular          * radiance * NdotL;
        }
    }

    float3 color = ambient + ambientSpec + diffuseAccum + specularAccum;

    return float4(color, baseColor.a);       // alpha = albedo_color.a * tex.a (needs blend state)
}
