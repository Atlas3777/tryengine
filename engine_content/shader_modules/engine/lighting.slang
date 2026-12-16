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

//! How far a shadow ray starts above the surface, along the normal it is shaded with.
//!
//! Both paths must use this number. Below ~1 cm a ray at a grazing angle skims the triangle
//! it started on: the smooth normal of a tessellated curve says "lit" while the facets below
//! it stick out into the ray, so the shadow flips between the surface and the sky per sample
//! and the terminator turns into a dithered band. The raster path had 2 cm and stayed clean;
//! the tracer's 2 mm along the *face* normal is what made it speckle.
public static const float SHADOW_BIAS = 0.02;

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

//! Per-pixel constants of the direct lobe. Every light a fragment sees shares them, so the
//! parts of the BRDF that do not depend on `L` are folded here once instead of once per light.
//!
//! The specular algebra is what this struct exists for. Cook-Torrance is
//! `D*G*F / (4*NdotV*NdotL)` with Smith's `G = gv*gl`, where
//! `gv = NdotV/(NdotV*(1-k)+k)` and `gl = NdotL/(NdotL*(1-k)+k)`. The `NdotV*NdotL` in `G`
//! cancels the denominator exactly, so the lobe is `a2*F/(4*pi*dd*gv*gl)` with
//! `dd = (NdotH^2*(a2-1)+1)^2` — one reciprocal per light rather than the five the shipped
//! textbook form had (sqrt for the distance, two for Smith, one for GGX, one for the
//! denominator, one for the falloff). On the 24-light stress scene those transcendentals,
//! not the arithmetic, were the price of a lit frame.
public struct DirectTerms
{
    public float3 diffuse;         //! albedo/pi * (1-metallic)(1-transmission)
    public float3 f0;              //! reflectance at normal incidence
    public float  inv_visibility;  //! 1 / (NdotV*(1-k)+k): Smith's view term, inverted
    public float  spec_scale;      //! a^2/(4*pi): the GGX numerator and the lobe's 1/4
    public float  a2;              //! roughness^4: GGX's width, squared
    public float  k;               //! Smith's k of this roughness (Epic's direct-light form)
    public float3 N;
    public float3 V;
};

public DirectTerms MakeDirectTerms(Surface s, float3 N, float3 V)
{
    DirectTerms t;
    float NdotV = max(dot(N, V), 1e-4);
    float r = s.roughness + 1.0;
    t.k = (r * r) / 8.0;
    t.a2 = s.roughness * s.roughness;
    t.a2 *= t.a2;
    t.inv_visibility = 1.0 / (NdotV * (1.0 - t.k) + t.k);
    t.spec_scale = t.a2 / (4.0 * PI_VALUE);
    t.diffuse = s.albedo * ((1.0 - s.metallic) * (1.0 - s.transmission) / PI_VALUE);
    t.f0 = s.f0;
    t.N = N;
    t.V = V;
    return t;
}

//! Direct light at a point: `radiance` is the light colour times its intensity and any
//! distance falloff; `shadow` is 0 or 1.
//!
//! The diffuse lobe loses the energy the specular one reflects, metal scatters no diffuse at
//! all, and a transmissive surface passes the diffuse part through instead of scattering it.
//! Two powers of two per light remain (the half-vector's rsqrt and the lobe's reciprocal) and
//! neither is under a branch: the `NdotL` gate is the only early out left, and the caller has
//! already rejected the lights that cannot reach the fragment at all.
public float3 EvaluateDirect(DirectTerms t, float3 L, float3 radiance, float shadow)
{
    float NdotL = dot(t.N, L);
    if (NdotL <= 0.0 || shadow <= 0.0)
        return float3(0.0);
    NdotL = saturate(NdotL);

    float3 H = t.V + L;
    float invH = rsqrt(max(dot(H, H), 1e-8));
    float NdotH = saturate(dot(t.N, H) * invH);
    float VdotH = saturate(dot(t.V, H) * invH);

    float3 F = FresnelSchlick(VdotH, t.f0);
    float d = NdotH * NdotH * (t.a2 - 1.0) + 1.0;
    float gl = NdotL * (1.0 - t.k) + t.k;
    // The GGX denominator is never clamped: with roughness >= MIN_ROUGHNESS, `d >= a2` and
    // `a2 > 0`, so `d*d` cannot reach the 1e-7 the textbook form guards against.
    float3 specular = F * (t.spec_scale * t.inv_visibility / (d * d * gl));
    return radiance * shadow * NdotL * (t.diffuse * (1.0 - F) + specular);
}

//! Convenience for a caller with one light and no shared terms (the ray tracer's sun).
public float3 EvaluateDirect(Surface s, float3 N, float3 V, float3 L, float3 radiance, float shadow)
{
    return EvaluateDirect(MakeDirectTerms(s, N, V), L, radiance, shadow);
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
//!
//! Both ends come from the shared model, so a metal at sunset reflects the same orange the
//! background shows, and a night scene does not keep a daytime sheen.
public float3 AmbientSpecular(Surface s, float3 N, float3 V, SkySettings sky, float3 toLight, float3 sunRadiance)
{
    float3 R = reflect(-V, N);
    return AmbientSpecularRadiance(s, N, V, SkyRadiance(sky, R, toLight, sunRadiance, 3),
                                   SkyAmbient(sky, R, toLight, sunRadiance));
}

//! The same lobe with the sky already resolved: the raster materials sample the environment
//! map `SkyEnvironmentPass` rendered instead of running the sky model in every pixel. The
//! ray tracer still calls `AmbientSpecular` above, where the full model is the reference.
public float3 AmbientSpecularRadiance(Surface s, float3 N, float3 V, float3 reflected, float3 ambient)
{
    float3 F = FresnelSchlickRoughness(max(dot(N, V), 1e-4), s.f0, s.roughness);
    return lerp(reflected, ambient, s.roughness) * F;
}

// Point-light falloff lives at its call site (`Standard.slang`): it needs the squared
// distance the caller already has, and its window is the caller's early-out.
