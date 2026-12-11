// The PBR shading model.
//
// One Cook-Torrance lobe for every light in the engine: the raster path calls it per point
// light and for the sun, the ray tracer calls it for the sun of a traced hit. Keeping the
// terms in one module is what makes the two images comparable — a duplicated BRDF drifted
// apart once already (the tracer had no specular at all, so lit surfaces looked matte while
// their shadows looked mirrored).

import engine.color;
import engine.sky;

public static const float PI_VALUE = 3.14159265358979;
public static const float MIN_ROUGHNESS = 0.045;  // below this the highlight falls under a pixel
public static const float DIELECTRIC_F0 = 0.04;

//! A shaded point: the material resolved to the values the BRDF needs.
public struct Surface
{
    public float3 albedo;      // linear
    public float3 f0;          // reflectance at normal incidence
    public float  roughness;   // clamped to the GGX floor
    public float  metallic;
    public float  transmission;
    public float  ior;
    public bool   transmissive;
};

//! Resolves the material inputs. `albedo` is linear (textures are sampled through an sRGB
//! format, the packed tint is decoded by the caller).
public Surface MakeSurface(float3 albedo, float roughness, float metallic, float transmission, float ior)
{
    Surface s;
    s.metallic = saturate(metallic);
    s.transmission = saturate(transmission);
    s.ior = ior;
    s.albedo = albedo;
    s.f0 = lerp(float3(DIELECTRIC_F0), albedo, s.metallic);
    s.roughness = clamp(roughness, MIN_ROUGHNESS, 1.0);
    // An IOR of one or less is "not a refractive medium"; the glass default never applies.
    s.transmissive = s.transmission > 0.001 && ior > 1.0;
    return s;
}

public float3 FresnelSchlick(float cosTheta, float3 f0)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return f0 + (1.0 - f0) * (t2 * t2 * t);
}

//! Fresnel with roughness for ambient/IBL: a rough surface does not mirror its rim.
public float3 FresnelSchlickRoughness(float cosTheta, float3 f0, float rough)
{
    float t = 1.0 - cosTheta;
    float t2 = t * t;
    return f0 + (max(float3(1.0 - rough), f0) - f0) * (t2 * t2 * t);
}

//! NDF: roughness sets the width and the height of the highlight.
public float DistributionGGX(float NdotH, float rough)
{
    float a = rough * rough;
    float a2 = a * a;
    float d = NdotH * NdotH * (a2 - 1.0) + 1.0;
    return a2 / max(PI_VALUE * d * d, 1e-7);
}

//! Orthonormal basis around the unit vector `n` (Duff et al., "Building an Orthonormal Basis,
//! Revisited"): no branch, no stored tangent, no degenerate case at the poles.
public float3x3 TangentFrame(float3 n)
{
    float s = n.z >= 0.0 ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float b = n.x * n.y * a;
    return float3x3(float3(1.0 + s * n.x * n.x * a, s * b, -s * n.x), float3(s * b, s + n.y * n.y * a, -n.y), n);
}

//! A half-vector drawn from the GGX lobe, for the ray tracer's stochastic reflection.
//!
//! Perturbing the mirror direction uniformly instead spends almost every sample where the
//! BRDF is tiny: a rough surface needs hundreds of samples to stop sparkling, and the
//! leftover noise forms visible patterns instead of an even blur.
public float3 SampleGGXHalfVector(float3 normal, float u1, float u2, float roughness)
{
    float a = roughness * roughness;
    float a2 = a * a;
    float phi = 2.0 * PI_VALUE * u1;
    float cosTheta = sqrt(max((1.0 - u2) / (1.0 + (a2 - 1.0) * u2), 0.0));
    float sinTheta = sqrt(max(1.0 - cosTheta * cosTheta, 0.0));
    float3 local = float3(sinTheta * cos(phi), sinTheta * sin(phi), cosTheta);
    return normalize(mul(local, TangentFrame(normal)));
}

public float GeometrySchlickGGX(float NdotX, float k)
{
    return NdotX / (NdotX * (1.0 - k) + k);
}

//! Microfacet self-shadowing; grows with roughness.
public float GeometrySmith(float NdotV, float NdotL, float rough)
{
    float r = rough + 1.0;
    float k = (r * r) / 8.0;  // k for direct lights (Epic)
    return GeometrySchlickGGX(NdotV, k) * GeometrySchlickGGX(NdotL, k);
}

//! Direct light at a point: `radiance` is the light colour times its intensity and any
//! distance falloff; `shadow` is 0 or 1.
//!
//! The diffuse lobe loses the energy the specular one reflects, metal scatters no diffuse at
//! all, and a transmissive surface passes the diffuse part through instead of scattering it.
public float3 EvaluateDirect(Surface s, float3 N, float3 V, float3 L, float3 radiance, float shadow)
{
    float NdotL = dot(N, L);
    if (NdotL <= 0.0 || shadow <= 0.0)
        return float3(0.0);
    NdotL = saturate(NdotL);

    float NdotV = max(dot(N, V), 1e-4);
    float3 H = normalize(V + L);
    float NdotH = saturate(dot(N, H));
    float VdotH = saturate(dot(V, H));

    float3 F = FresnelSchlick(VdotH, s.f0);
    float3 specular = DistributionGGX(NdotH, s.roughness) * GeometrySmith(NdotV, NdotL, s.roughness) * F /
                      max(4.0 * NdotV * NdotL, 1e-4);
    float3 kD = (1.0 - F) * (1.0 - s.metallic) * (1.0 - s.transmission);
    return radiance * shadow * NdotL * (kD * s.albedo / PI_VALUE + specular);
}

//! Diffuse part of the sky light. The specular part is traced (ray tracer) or approximated
//! by `AmbientSpecular` (raster path), so it is not added here.
//!
//! The lobe deliberately has no Fresnel term. Folding the grazing reflectance in here dimmed
//! every surface toward the horizon of the view, and a smooth field of that shape over an
//! 8-bit target is a set of bands: concentric rings around the camera axis on a wall, streaks
//! along a floor. The energy a grazing surface does not scatter diffusely is the specular
//! half's job, where the raster path has `AmbientSpecular` and the tracer has the traced ray.
public float3 AmbientDiffuse(Surface s, float3 sky_irradiance)
{
    return sky_irradiance * s.albedo * (1.0 - s.metallic) * (1.0 - s.transmission);
}

//! Raster stand-in for an environment probe: the sky in the reflection direction, roughened
//! by blending toward the hemisphere average. Without it a metal in shadow is black.
public float3 AmbientSpecular(Surface s, float3 N, float3 V)
{
    float3 R = reflect(-V, N);
    float3 F = FresnelSchlickRoughness(max(dot(N, V), 1e-4), s.f0, s.roughness);
    float3 sky = SkyGradient(R);
    float3 ambient = SkyAmbient(R);
    return lerp(sky, ambient, s.roughness) * F;
}

//! Point-light falloff: inverse square, with a window that reaches exactly zero at the
//! authored radius. Linear falloff (`1 - d/r`) is what the engine used before; it made a
//! light's reach a straight line and its brightness depend on the radius.
public float PointLightAttenuation(float dist, float radius)
{
    float d = max(dist, 0.05);
    float r = max(radius, 0.05);
    float window = saturate(1.0 - pow(d / r, 4.0));
    return window * window / (d * d);
}
