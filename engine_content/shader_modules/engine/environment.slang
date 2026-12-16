// The precomputed sky environment shared by the raster material shaders.
//
// The visible sky pass draws the atmosphere at full resolution, and the material shaders used
// to evaluate the same model per pixel for their ambient specular — clouds, stars and aurora
// included. That made every covered pixel pay for the whole sky. `SkyEnvironmentPass` renders
// that radiance into a small equirectangular texture once per frame instead, and the materials
// only sample it. The map is a pass resource (set 0) pushed by OpaquePass, like the AO target
// and the shadow map, so a material that does not import this module never binds it.

import engine.common;

//! Map a world-space direction to the equirectangular UV of the environment texture.
//! `v` runs from the zenith at 0 to the nadir at 1; `u` wraps at the -Y seam.
public float2 EquirectUV(float3 direction)
{
    float azimuth = atan2(direction.x, direction.y);
    float elevation = asin(clamp(direction.z, -1.0, 1.0));
    return float2(azimuth / (2.0 * 3.14159265358979) + 0.5, 0.5 - elevation / 3.14159265358979);
}

[[vk::binding(3, 0)]]
public Sampler2D env_map;

//! Sky radiance toward `direction`, from the map `SkyEnvironmentPass` rendered this frame.
public float3 SampleEnvironment(float3 direction)
{
    return env_map.SampleLevel(EquirectUV(direction), 0.0).rgb;
}
