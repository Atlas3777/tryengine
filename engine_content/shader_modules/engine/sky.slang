// The procedural sky, in one place.
//
// Three consumers share this model: the sky pass draws it, the standard material takes its
// hemisphere average as ambient light, and the ray tracer evaluates it on a ray that escaped
// the scene. They must not drift apart, otherwise the raster image and the traced preview
// disagree about the same scene.

// Zenith, horizon and ground of a clear day.
public static const float3 SKY_ZENITH = float3(0.10, 0.28, 0.66);
public static const float3 SKY_HORIZON = float3(0.62, 0.73, 0.88);
public static const float3 SKY_GROUND = float3(0.16, 0.15, 0.14);

// Angular radii of the sun disc: the visible core and the feathered edge.
public static const float SUN_DISC_CORE = 0.008;
public static const float SUN_DISC_EDGE = 0.022;

//! Sky radiance in a direction, without the sun: the gradient the sky pass draws.
public float3 SkyGradient(float3 direction)
{
    float up = saturate(direction.z);
    float3 sky = lerp(SKY_HORIZON, SKY_ZENITH, pow(up, 0.45));
    // The lower hemisphere is a haze that darkens toward the ground.
    if (direction.z < 0.0)
        sky = lerp(SKY_HORIZON, SKY_GROUND, saturate(-direction.z * 5.0));
    return sky;
}

//! Diffuse sky irradiance for a surface with `normal`: the hemisphere it can see, averaged
//! over the same gradient. A cheap first-order stand-in for a prefiltered environment map.
public float3 SkyAmbient(float3 normal)
{
    float up = saturate(normal.z * 0.5 + 0.5);
    return lerp(SKY_GROUND * 0.7, (SKY_HORIZON + SKY_ZENITH) * 0.5, up);
}

//! Wide halo around the sun. Reflections show it, so a glossy surface keeps a highlight in
//! the traced image; it is not the disc.
public float3 SkyGlow(float3 direction, float3 toLight, float3 radiance)
{
    return radiance * pow(saturate(dot(direction, toLight)), 96.0) * 0.3;
}

//! The visible disc. Only the sky pass draws it — a reflection does not need the geometry.
public float3 SkyDisc(float3 direction, float3 toLight, float3 radiance)
{
    // smoothstep on a decreasing cosine: the outer angle gives the smaller cosine, so it is
    // edge0 and the soft core stays at the centre.
    float disc = smoothstep(cos(SUN_DISC_EDGE), cos(SUN_DISC_CORE), dot(direction, toLight));
    return radiance * disc * 2.0;
}
