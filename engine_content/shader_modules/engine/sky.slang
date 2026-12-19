// The sky, in one place: atmosphere, sun, stars, moon and aurora.
//
// Three consumers share this model: the sky pass draws it, the standard material takes its
// hemisphere average as ambient light, and the ray tracer evaluates it on a ray that escaped
// the scene. They must not drift apart, otherwise the raster image and the traced preview
// disagree about the same scene.
//
// The atmosphere is a single-scattering Rayleigh/Mie model of a flat exponential atmosphere.
// The view ray is integrated in `u`, the fraction of the Rayleigh column that has been passed:
// for a camera on the ground the density along the ray is `1 - u`, and the substitution turns
// an integral over a 90 km ray into twelve well-distributed samples. The sun's optical depth is
// the same closed form evaluated at the sample altitude, so a sunset reddens the disc and the
// sky from one set of coefficients.

public struct SkySettings
{
    //! Multipliers of the physical scattering coefficients, so 1 is the clear-sky reference.
    public float rayleigh;
    public float mie;
    //! Mie forward-scattering anisotropy: 0 is isotropic, 0.76 is the usual haze lobe.
    public float mieAnisotropy;
    //! Weather. `overcast` flattens the sky, dims the sun and hides the night sky; `haze`
    //! thickens only the horizon band.
    public float overcast;
    public float haze;
    //! Night sky: star brightness, moon brightness and its phase (0.5 is the full disc).
    public float stars;
    public float moon;
    public float moonPhase;
    //! Aurora: strength, animation speed, curtain altitude (meters, sets the projection) and
    //! the number of curtains across the sky.
    public float aurora;
    public float auroraSpeed;
    public float auroraHeight;
    public float auroraScale;
    //! Cloud deck: coverage (0 = clear, 1 = solid lid), wind speed and the ice-crystal layer.
    public float clouds;
    public float cloudSpeed;
    public float halo;
    //! Seconds. The only runtime field of the block: it drives the aurora's movement, and the
    //! script fills it from the root clock, so a paused host does not freeze a sky effect.
    public float time;
};

// Physical constants of the clear sky, in SI units per meter. They are the reference the
// settings scale: the eye reads the ratio, not the absolute coefficient.
public static const float SKY_PI = 3.14159265358979;
public static const float RAYLEIGH_SCALE_HEIGHT = 8000.0;
public static const float MIE_SCALE_HEIGHT = 1200.0;
public static const float3 RAYLEIGH_BETA = float3(5.8e-6, 13.5e-6, 33.1e-6);
public static const float MIE_BETA = 9.0e-6;

//! The sky model works in radiance and the tonemap expects a scene where sunlit snow sits near
//! one, so the physical in-scatter is lifted into that range once here instead of at every
//! call site.
public static const float SKY_EXPOSURE = 2.0;

// Angular radii: the visible sun core, its feathered edge and the moon disc.
public static const float SUN_DISC_CORE = 0.0045;
public static const float SUN_DISC_EDGE = 0.0100;
public static const float MOON_DISC_RADIUS = 0.011;

// The cloud deck is a plane high above the camera. The intersection is one divide; the soft
// volume comes from the lighting, not from slicing the slab: sunlight crosses a displaced copy
// of the same noise toward the sun, which is what shades the lit rim and the blue-grey body.
public static const float CLOUD_HEIGHT = 1700.0;
public static const float CLOUD_FEATURE_SCALE = 0.00115;
public static const float CLOUD_SUN_OFFSET = 320.0;

// The volumetric deck: a slab the ray marches through, shaded with a displaced sample toward
// the sun instead of a per-layer self-shadow copy. The base sits low enough that a ray at a
// shallow sunset angle crosses a long, believable stretch of cloud; the wind offset is in
// meters so the speed knob stays in world units.
public static const float CLOUD_BASE = 1150.0;
public static const float CLOUD_TOP = 2850.0;
public static const float CLOUD_VOLUME_SCALE = 0.00120;
public static const float CLOUD_VOLUME_EXTINCTION = 0.0055;
public static const float CLOUD_SHADOW_DISTANCE = 260.0;
public static const float CLOUD_MAX_DISTANCE = 18000.0;

// A directional light without the component would still be a night sky, not a black hole.
public static const float3 NO_SUN_DIRECTION = float3(0.0, 0.0, -1.0);

// ============================================================================
// WEATHER
// ============================================================================

//! How much of the sun's direct light survives the weather. Overcast is not a filter on the
//! sky alone: the shading of every surface reads the same number, so a cloudy frame has both
//! a grey sky and a dimmer sun instead of a bright world under a grey lid.
public float SunWeather(SkySettings s)
{
    return 1.0 - 0.75 * saturate(s.overcast);
}

//! Optical depth from the ground to space along `toLight`, per colour: what is left of the
//! sun's light after the atmosphere. At a low elevation the blue end is gone first, which is
//! the red sunset, and the same function tints the disc and the in-scattered sky.
public float3 SkySunTransmittance(SkySettings s, float3 toLight)
{
    float sunZ = max(toLight.z, 0.01);
    float3 tauRayleigh = RAYLEIGH_BETA * (RAYLEIGH_SCALE_HEIGHT / sunZ) * max(s.rayleigh, 0.0);
    float tauMie = MIE_BETA * (MIE_SCALE_HEIGHT / sunZ) * max(s.mie, 0.0);
    return exp(-(tauRayleigh + tauMie));
}

//! The sun that reaches the shading of a surface: the weather lid, the atmosphere's sunset
//! reddening and the fraction a cloud deck lets through in one direction. The first two were
//! a scalar `SunWeather` before; a snow field lit by a low sun stayed white while the sky above
//! was orange, and that mismatch is what this removes.
public float3 SkySunLight(SkySettings s, float3 toLight, float3 sunRadiance)
{
    float3 transmittance = SkySunTransmittance(s, toLight);
    float cloud = 1.0 - 0.55 * saturate(s.clouds);
    return sunRadiance * SunWeather(s) * transmittance * cloud;
}

//! Night comes with the sun under the horizon. The twilight band is a soft ramp, not a switch:
//! at the arctic latitude the sun skims the horizon for a long time and the sky is the scene.
public float SkyNight(float3 toLight)
{
    return 1.0 - smoothstep(-0.18, 0.02, toLight.z);
}

// ============================================================================
// ATMOSPHERE
// ============================================================================

float RayleighPhase(float mu)
{
    // Normalized to integrate to one over the sphere: 3/(16 pi) (1 + cos^2).
    return 3.0 / (16.0 * SKY_PI) * (1.0 + mu * mu);
}

float MiePhase(float mu, float g)
{
    float g2 = g * g;
    float denominator = max(1.0 + g2 - 2.0 * g * mu, 1.0e-4);
    return (1.0 - g2) / (4.0 * SKY_PI * pow(denominator, 1.5));
}

//! In-scattered daylight in `direction`, without the sun disc and without the night sky.
//!
//! `steps` is the quality knob: the sky pass pays for a clean gradient, while ambient light is
//! a hemisphere average where four samples are already smoother than the eye can tell.
public float3 SkyAtmosphere(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance, int steps)
{
    // Below the horizon the same haze is the answer: the lower hemisphere is filled by
    // geometry, and a ray that escapes under it must not integrate the ground.
    float z = max(direction.z, 0.015);
    float3 betaRayleigh = RAYLEIGH_BETA * max(s.rayleigh, 0.0);
    float betaMie = MIE_BETA * max(s.mie, 0.0);
    float g = clamp(s.mieAnisotropy, 0.0, 0.95);
    float mu = dot(direction, toLight);

    float3 phaseRayleigh = float3(RayleighPhase(mu), RayleighPhase(mu), RayleighPhase(mu));
    float phaseMie = MiePhase(mu, g);

    // The Rayleigh column along the view ray, per unit of `u`. The Mie column follows from the
    // same substitution: `rhoMie * dt = scale * (1 - u)^(HR/HM - 1) du`.
    float columnScale = RAYLEIGH_SCALE_HEIGHT / z;
    float heightRatio = RAYLEIGH_SCALE_HEIGHT / MIE_SCALE_HEIGHT;

    // The sun's ray is evaluated at the sample altitude; this is its depth at the ground.
    float sunZ = max(toLight.z, 0.015);
    float3 sunTauRayleigh = betaRayleigh * (RAYLEIGH_SCALE_HEIGHT / sunZ);
    float sunTauMie = betaMie * (MIE_SCALE_HEIGHT / sunZ);

    float3 sum = float3(0.0, 0.0, 0.0);
    int count = max(steps, 1);
    float du = 1.0 / float(count);
    for (int i = 0; i < count; ++i)
    {
        float u = (float(i) + 0.5) * du;
        float omega = 1.0 - u;
        // Altitude of this sample above the flat ground. A camera a few meters up is the
        // ground for a sky model whose scale height is kilometers.
        float height = -RAYLEIGH_SCALE_HEIGHT * log(omega);

        // How much of the view ray is already behind us, per layer.
        float3 tauRayleigh = betaRayleigh * (columnScale * u);
        float tauMie = betaMie * (MIE_SCALE_HEIGHT / z) * (1.0 - pow(omega, heightRatio));
        float3 viewTransmittance = exp(-(tauRayleigh + tauMie));

        // The same two layers between this sample and space, along the sun's direction.
        float3 sunTransmittance = exp(-(sunTauRayleigh * omega + sunTauMie * pow(omega, heightRatio)));

        // The ground's shadow. A flat planet cannot cast it, so it is a soft plane: the lower
        // layers go dark first, and the high ones keep the last of the twilight. Without this
        // the sky stayed bright all night with the sun below the horizon.
        float lit = smoothstep(-0.06, 0.04, toLight.z + height * 0.00012);

        // In-scatter per unit of `u`: the phase function times the mass of each layer.
        float3 scatter = betaRayleigh * phaseRayleigh * columnScale +
                         betaMie * phaseMie * columnScale * pow(omega, heightRatio - 1.0);
        sum += viewTransmittance * scatter * sunTransmittance * lit * du;
    }

    float3 sky = sum * sunRadiance * SunWeather(s) * SKY_EXPOSURE;

    // Deep night: the sun is far enough below the horizon that even the high layers are in
    // the Earth's shadow. The per-sample term above already darkens the low layers, but its
    // linear shadow leaves a warm band at 20 degrees below the horizon; this is the cutoff
    // that makes the arctic midnight actually dark and lets the stars take over.
    float night = smoothstep(-0.32, 0.02, toLight.z);
    sky *= night;

    // A flat gray lid for the overcast: the direct sun is already dimmed, and the diffuse
    // light of a cloudy sky is brighter than the clear one at the same sun elevation.
    float day = saturate(toLight.z * 3.0) * SunWeather(s);
    float3 overcastColor = float3(0.45, 0.48, 0.54) * (0.15 + 0.85 * day) * (0.1 + 0.9 * night);
    sky = lerp(sky, overcastColor, saturate(s.overcast));

    // Low haze only thickens the horizon band; it is the weather knob that changes a scene
    // without changing the sky above it.
    float horizon = pow(1.0 - saturate(direction.z), 4.0);
    float3 hazeColor = lerp(float3(0.55, 0.60, 0.70), float3(0.50, 0.52, 0.56), saturate(s.overcast));
    sky += hazeColor * horizon * saturate(s.haze) * (0.1 + 0.9 * day) * 0.35;

    return sky;
}

//! Diffuse light a cloud deck throws back on the ground. It follows the same tinted sun as the
//! clouds themselves, so at sunset the snow receives the pink/red underlight even where the
//! cloud deck hides the disc. The march in the sky pass does the detailed self-shadowing; this
//! is the low-frequency term ambient needs and costs no noise lookup.
public float3 SkyCloudAmbient(SkySettings s, float3 normal, float3 toLight, float3 sunRadiance)
{
    float cover = saturate(s.clouds);
    if (cover <= 0.001)
        return float3(0.0, 0.0, 0.0);
    float day = saturate(toLight.z * 3.0 + 0.05);
    float3 tint = sunRadiance * SunWeather(s) * SkySunTransmittance(s, toLight);
    float up = saturate(normal.z * 0.5 + 0.80);
    float3 ambient = (float3(0.30, 0.38, 0.52) * day + tint * 0.90) * (0.25 + 0.75 * day);
    return ambient * cover * up * 1.0;
}

//! Diffuse sky irradiance for a surface with `normal`: what a hemisphere of this sky sends at
//! it. Four samples of the same model keep the ambient in step with the background: a sunset
//! warms both, and an overcast greys both.
public float3 SkyAmbient(SkySettings s, float3 normal, float3 toLight, float3 sunRadiance)
{
    // A surface facing down sees the ground, not the atmosphere; the lobe is clamped up and
    // then darkened, which is the cheapest honest answer without a ground model.
    float3 direction = normalize(float3(normal.x, normal.y, max(normal.z, 0.15)));
    float night = SkyNight(toLight);
    // Deep night contributes no scattered daylight, and the march would be 4 exp calls for
    // an exact zero. Only the overcast lid still has a value.
    float3 sky = float3(0.0, 0.0, 0.0);
    if (night < 0.999) {
        sky = SkyAtmosphere(s, direction, toLight, sunRadiance, 4);
        float up = saturate(normal.z * 0.5 + 0.5);
        sky *= lerp(0.55, 1.0, up);
    } else {
        sky = float3(0.0067, 0.0072, 0.0081) * saturate(s.overcast);
    }

    // Stars and moon are too sparse to integrate, but a moonlit night is not pitch black:
    // one dim blue term stands in for the moonlight the materials still need.
    sky += float3(0.010, 0.014, 0.024) * night * saturate(s.moon) * (1.0 - saturate(s.overcast));
    sky += SkyCloudAmbient(s, normal, toLight, sunRadiance);
    return sky;
}

// ============================================================================
// NIGHT SKY
// ============================================================================

float Hash21(float2 p)
{
    p = frac(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return frac(p.x * p.y);
}

float ValueNoise(float2 p)
{
    float2 cell = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = Hash21(cell);
    float b = Hash21(cell + float2(1.0, 0.0));
    float c = Hash21(cell + float2(0.0, 1.0));
    float d = Hash21(cell + float2(1.0, 1.0));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

// ============================================================================
// CLOUDS
// ============================================================================

//! 2D gradient noise in roughly [-0.7, 0.7]. Value noise has a zero derivative on every grid
//! line, which the contrast of a cloud threshold turns into visible straight shards; a random
//! gradient per cell has no preferred axis.
float CloudNoise(float2 p)
{
    float2 cell = floor(p);
    float2 f = frac(p);
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);

    float angleA = Hash21(cell) * 6.28318530718;
    float angleB = Hash21(cell + float2(1.0, 0.0)) * 6.28318530718;
    float angleC = Hash21(cell + float2(0.0, 1.0)) * 6.28318530718;
    float angleD = Hash21(cell + float2(1.0, 1.0)) * 6.28318530718;
    float a = dot(float2(cos(angleA), sin(angleA)), f);
    float b = dot(float2(cos(angleB), sin(angleB)), f - float2(1.0, 0.0));
    float c = dot(float2(cos(angleC), sin(angleC)), f - float2(0.0, 1.0));
    float d = dot(float2(cos(angleD), sin(angleD)), f - float2(1.0, 1.0));
    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

//! Normalised fbm (0..1, mean 0.5). Six octaves are enough to keep the outline crisp at the
//! 1080p sky; the last two are the small torn wisps that make a cloud edge read as vapour.
float CloudFbm(float2 p)
{
    float value = 0.0;
    float amplitude = 0.5;
    float total = 0.0;
    for (int i = 0; i < 6; ++i)
    {
        value += amplitude * (CloudNoise(p) * 1.25 + 0.5);
        total += amplitude;
        p = float2(p.x * 0.80 - p.y * 0.60, p.x * 0.60 + p.y * 0.80) * 2.07 + float2(17.3, 9.7);
        amplitude *= 0.5;
    }
    return value / total;
}

//! Domain warp shared by the density and its sun shadow. The wind offset is in meters so the
//! speed knob stays in the same units as the cloud scale; the warp breaks the fbm into the
//! rounded billows that a plain threshold of value noise never gets.
float2 CloudCoord(SkySettings s, float2 world)
{
    float2 wind = float2(1.0, 0.35) * (s.time * s.cloudSpeed * 80.0);
    float2 q = (world - wind) * CLOUD_FEATURE_SCALE;
    float2 warp = float2(ValueNoise(q * 1.6 + float2(3.1, 7.7)),
                         ValueNoise(q * 1.6 + float2(11.0, 2.0))) - 0.5;
    return q + warp * 0.22;
}

float CloudDensityFromCoord(SkySettings s, float2 q)
{
    float cover = saturate(s.clouds);
    float threshold = lerp(0.72, 0.47, cover);
    float shape = smoothstep(threshold, threshold + 0.38, CloudFbm(q));
    if (shape <= 0.0)
        return 0.0;
    float detail = CloudFbm(q * 3.1 + float2(7.0, 3.0));
    shape *= lerp(0.82, 1.0, saturate(detail * 1.25));
    return saturate(shape);
}

float CloudDensity(SkySettings s, float2 world)
{
    return CloudDensityFromCoord(s, CloudCoord(s, world));
}

public struct SkyCloudSample
{
    public float3 color;
    public float  transmittance;
    // Linear view depth of the first visible cloud for the composite pass; the cheap 2D proxy
    // is only used by reflections and never composited, so it keeps the far sentinel.
    public float  depth;
};

public SkyCloudSample SkyClouds(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance, int steps)
{
    SkyCloudSample result;
    result.color = float3(0.0, 0.0, 0.0);
    result.transmittance = 1.0;
    result.depth = 1.0e9;

    float cover = saturate(s.clouds);
    if (cover <= 0.001 || direction.z <= 0.005)
        return result;

    float height = CLOUD_HEIGHT / max(direction.z, 0.02);
    float2 world = direction.xy * height;
    float2 q = CloudCoord(s, world);
    float density = CloudDensityFromCoord(s, q);
    if (density <= 0.001)
        return result;

    // A displaced copy of the same cloud field toward the sun is the self-shadow: it darkens
    // the side away from the light and leaves the sun-facing rim bright. At sunset the same
    // transmission folds the warm sun colour through the cloud instead of lighting it white.
    float2 qSun = CloudCoord(s, world + toLight.xy * CLOUD_SUN_OFFSET);
    float sunDensity = CloudDensityFromCoord(s, qSun);
    float sunTransmittance = exp(-sunDensity * 2.6);

    float mu = dot(direction, toLight);
    float phase = MiePhase(mu, 0.78) * 0.95 + 0.05;
    float3 direct = sunRadiance * SunWeather(s) * SkySunTransmittance(s, toLight) *
                    smoothstep(-0.10, 0.06, toLight.z);
    float day = saturate(toLight.z * 2.0 + 0.12);
    float3 ambient = float3(0.28, 0.36, 0.52) * (0.08 + 0.92 * day) * (0.35 + 0.65 * SunWeather(s));
    ambient += direct * 0.15;

    float3 lighting = direct * (sunTransmittance * phase + 0.07) + ambient;
    float alpha = saturate(density * 0.90);
    float horizon = smoothstep(0.025, 0.20, direction.z);
    alpha *= horizon;

    result.color = lighting * alpha * 0.80;
    result.transmittance = 1.0 - alpha;
    return result;
}

//! Transmittance of the sun disc behind the deck. The disc is at infinity, so sample the same
//! cloud layer in the sun's own direction; that keeps the disc and the body of the cloud in
//! agreement without marching the slab a second time.
public float SkyCloudTransmittance(SkySettings s, float3 direction, float3 toLight)
{
    if (s.clouds <= 0.001 || direction.z <= 0.005)
        return 1.0;
    float height = CLOUD_HEIGHT / max(direction.z, 0.02);
    float density = CloudDensity(s, direction.xy * height);
    return 1.0 - saturate(density * 0.90) * smoothstep(0.025, 0.20, direction.z);
}

// ============================================================================
// VOLUMETRIC CLOUDS
// ============================================================================

//! One deck of the atmosphere. Cumulus is the dense low deck, altocumulus the broken middle
//! one and cirrus the thin, stretched ice veil. Each layer has its own altitude, scale,
//! extinction and step count, so the sky has depth instead of one flat popcorn ceiling.
struct CloudLayer
{
    float base;
    float top;
    float scale;
    float cover;
    float extinction;
    float detailScale;
    float detailErosion;
    float speed;
    float verticalScale;
    float maxDistance;
    float selfShadow;
    int   octaves;
    float thresholdLow;
    float thresholdHigh;
    float thresholdWidth;
};

CloudLayer CloudLayerAt(SkySettings s, int layer)
{
    CloudLayer l;
    if (layer == 0)
    {
        l.base = CLOUD_BASE;
        l.top = CLOUD_TOP;
        l.scale = CLOUD_VOLUME_SCALE;
        l.cover = saturate(s.clouds + s.overcast * 0.35);
        l.extinction = CLOUD_VOLUME_EXTINCTION;
        l.detailScale = 3.1;
        l.detailErosion = 0.46;
        l.speed = 1.0;
        l.verticalScale = 1.35;
        l.maxDistance = 18000.0;
        l.selfShadow = CLOUD_SHADOW_DISTANCE;
        l.octaves = 5;
        l.thresholdLow = 0.70;
        l.thresholdHigh = 0.43;
        l.thresholdWidth = 0.22;
    }
    else if (layer == 1)
    {
        l.base = 3500.0;
        l.top = 4700.0;
        l.scale = 0.0024;
        l.cover = saturate(s.clouds * 0.85 + s.overcast * 0.10);
        l.extinction = 0.0038;
        l.detailScale = 2.6;
        l.detailErosion = 0.50;
        l.speed = 1.6;
        l.verticalScale = 1.25;
        l.maxDistance = 30000.0;
        l.selfShadow = 220.0;
        l.octaves = 4;
        l.thresholdLow = 0.68;
        l.thresholdHigh = 0.48;
        l.thresholdWidth = 0.18;
    }
    else
    {
        l.base = 6500.0;
        l.top = 7800.0;
        l.scale = 0.00062;
        l.cover = saturate(s.clouds * 0.95);
        l.extinction = 0.0014;
        l.detailScale = 1.8;
        l.detailErosion = 0.60;
        l.speed = 2.4;
        l.verticalScale = 0.75;
        l.maxDistance = 60000.0;
        l.selfShadow = 0.0;
        l.octaves = 4;
        l.thresholdLow = 0.66;
        l.thresholdHigh = 0.50;
        l.thresholdWidth = 0.16;
    }
    return l;
}

//! One 3D hash per lattice corner. The integer mix is cheaper than three trigonometric hashes
//! and, unlike value noise, the gradients do not vanish on every grid line, so a hard coverage
//! threshold does not leave straight shards across the cloud.
uint CloudHashU(uint3 cell)
{
    uint h = cell.x * 374761393u + cell.y * 668265263u + cell.z * 2147483647u;
    h = (h ^ (h >> 13u)) * 1274126177u;
    return h ^ (h >> 16u);
}

float3 CloudGradient(uint3 cell)
{
    uint h = CloudHashU(cell);
    float3 bits = float3(float(h & 1023u), float((h >> 10u) & 1023u), float((h >> 20u) & 1023u));
    return bits * (2.0 / 1023.0) - 1.0;
}

//! 3D gradient noise, roughly [-0.7, 0.7].
float CloudNoise3(float3 p)
{
    int3 ic = int3(floor(p));
    uint3 cell = uint3(uint(ic.x), uint(ic.y), uint(ic.z));
    float3 f = frac(p);
    float3 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);

    float n000 = dot(CloudGradient(cell + uint3(0u, 0u, 0u)), f - float3(0.0, 0.0, 0.0));
    float n100 = dot(CloudGradient(cell + uint3(1u, 0u, 0u)), f - float3(1.0, 0.0, 0.0));
    float n010 = dot(CloudGradient(cell + uint3(0u, 1u, 0u)), f - float3(0.0, 1.0, 0.0));
    float n110 = dot(CloudGradient(cell + uint3(1u, 1u, 0u)), f - float3(1.0, 1.0, 0.0));
    float n001 = dot(CloudGradient(cell + uint3(0u, 0u, 1u)), f - float3(0.0, 0.0, 1.0));
    float n101 = dot(CloudGradient(cell + uint3(1u, 0u, 1u)), f - float3(1.0, 0.0, 1.0));
    float n011 = dot(CloudGradient(cell + uint3(0u, 1u, 1u)), f - float3(0.0, 1.0, 1.0));
    float n111 = dot(CloudGradient(cell + uint3(1u, 1u, 1u)), f - float3(1.0, 1.0, 1.0));

    float nx00 = lerp(n000, n100, u.x);
    float nx10 = lerp(n010, n110, u.x);
    float nx01 = lerp(n001, n101, u.x);
    float nx11 = lerp(n011, n111, u.x);
    return lerp(lerp(nx00, nx10, u.y), lerp(nx01, nx11, u.y), u.z);
}

float CloudFbm3(float3 p, int octaves)
{
    float value = 0.0;
    float amplitude = 0.5;
    float total = 0.0;
    for (int i = 0; i < octaves; ++i)
    {
        value += amplitude * CloudNoise3(p);
        total += amplitude;
        p = float3(p.x * 0.80 - p.y * 0.60, p.x * 0.60 + p.y * 0.80, p.z) * 2.03 +
            float3(13.1, 7.7, 4.3);
        amplitude *= 0.5;
    }
    return value / total;
}

//! Density of one layer at one world point. The height profile gives the slab a soft base and
//! top, the low-frequency fbm opens gaps at the coverage knob, and the high octaves supply the
//! eroded edges that make a cloud read as vapour instead of a painted blob.
//!
//! The octave counts are explicit because the sun-shadow sample does not need the same quality
//! as the primary sample: it only scales the transmitted sunlight, so a few octaves and no
//! erosion layer are enough and the march spends its budget on the shape the eye sees.
float CloudLayerDensity(SkySettings s, float3 p, CloudLayer l, int layer, int shapeOctaves, int detailOctaves)
{
    float h = saturate((p.z - l.base) / (l.top - l.base));
    float profile;
    if (layer == 0)
        profile = smoothstep(0.0, 0.14, h) * (1.0 - smoothstep(0.76, 1.0, h));
    else if (layer == 1)
        profile = smoothstep(0.0, 0.12, h) * (1.0 - smoothstep(0.62, 1.0, h));
    else
        profile = smoothstep(0.0, 0.18, h) * (1.0 - smoothstep(0.55, 1.0, h));
    if (profile <= 0.0)
        return 0.0;

    float2 wind = float2(1.0, 0.35) * (s.time * s.cloudSpeed * 80.0 * l.speed);
    float3 q = float3(p.xy - wind, p.z - l.base) * l.scale;
    q.z *= l.verticalScale;
    if (layer == 2)
    {
        // High ice is sheared into long fibres along the prevailing wind instead of the round
        // billows of the low deck.
        q.xy = float2(q.x * 0.55 - q.y * 0.15, q.y * 1.15 + q.x * 0.10);
    }
    q += float3(float(layer) * 19.7, float(layer) * 7.3, float(layer) * 3.1);

    float shape = CloudFbm3(q, shapeOctaves) * 0.5 + 0.5;
    float threshold = lerp(l.thresholdLow, l.thresholdHigh, l.cover);
    float density = smoothstep(threshold, threshold + l.thresholdWidth, shape);

    // The erosion only removes body; the edge already carries the fine octaves, and this
    // detail term is the torn greyness inside a thick cloud. The shadow sample skips it: the
    // bulk density it needs is already in `shape`.
    if (detailOctaves > 0)
    {
        float detail = CloudFbm3(q * l.detailScale + float3(7.0, 3.0, 1.5), detailOctaves) * 0.5 + 0.5;
        density *= lerp(l.detailErosion, 1.0, smoothstep(0.30, 0.64, detail));
    }
    return saturate(density * profile);
}

//! Ray through one deck. The slab intersection works for any camera altitude: a camera below
//! the deck marches up, one inside marches from zero, and one above looking down marches from
//! the top. `seed` is the per-pixel [0,1) step offset; without it a low step count draws the
//! slab as obvious slices.
SkyCloudSample SkyCloudSlab(SkySettings s, float3 origin, float3 direction, float3 toLight,
                            float3 sunRadiance, float4x4 view, CloudLayer l, int layer, int steps, float seed)
{
    SkyCloudSample result;
    result.color = float3(0.0, 0.0, 0.0);
    result.transmittance = 1.0;
    result.depth = 1.0e9;
    if (l.cover <= 0.001)
        return result;

    float dz = direction.z;
    float t0;
    float t1;
    if (abs(dz) > 1.0e-5)
    {
        float ta = (l.base - origin.z) / dz;
        float tb = (l.top - origin.z) / dz;
        t0 = min(ta, tb);
        t1 = max(ta, tb);
        if (t1 <= 0.0)
            return result;
        t0 = max(t0, 0.0);
    }
    else
    {
        if (origin.z < l.base || origin.z > l.top)
            return result;
        t0 = 0.0;
        t1 = l.maxDistance;
    }
    if (t0 >= l.maxDistance)
        return result;
    t1 = min(t1, l.maxDistance);
    if (t1 <= t0)
        return result;

    // A deck seen from below dissolves into the horizon haze instead of ending in a hard line.
    // The fade depends on the distance to the deck, not on the elevation alone, so a camera
    // inside or above the clouds keeps them at full strength.
    float fade = 1.0 - smoothstep(0.72 * l.maxDistance, l.maxDistance, t0);
    if (fade <= 0.0)
        return result;

    int count = clamp(steps, 3, 64);
    float dt = (t1 - t0) / float(count);

    float3 direct = sunRadiance * SunWeather(s) * SkySunTransmittance(s, toLight) *
                    smoothstep(-0.04, 0.06, toLight.z);
    float day = saturate(toLight.z * 2.0 + 0.12);
    // A fraction of the direct light is folded into the fill: a thick cloud scatters light
    // between its lobes, and at sunset that keeps the shadowed body warm instead of letting a
    // saturated blue ambient turn it green-teal.
    float3 ambient = float3(0.24, 0.30, 0.40) * (0.08 + 0.92 * day) * (0.40 + 0.60 * SunWeather(s));
    ambient += direct * 0.20;

    float mu = dot(direction, toLight);
    float phase = MiePhase(mu, 0.78) * 1.15 + 0.05;
    float stepSeed = frac(seed + 0.37 * float(layer));

    for (int i = 0; i < count; ++i)
    {
        float t = t0 + dt * (float(i) + stepSeed);
        float3 p = origin + direction * t;
        float density = CloudLayerDensity(s, p, l, layer, l.octaves, 2);
        if (density <= 0.0001)
            continue;

        if (result.depth > 1.0e8)
        {
            float4 viewPosition = mul(float4(p, 1.0), view);
            result.depth = max(-viewPosition.z, 0.0);
        }

        float sunTransmittance = 1.0;
        if (l.selfShadow > 0.0)
        {
            float3 sunPoint = p + toLight * l.selfShadow;
            float shadowDensity = CloudLayerDensity(s, sunPoint, l, layer, min(l.octaves, 3), 0);
            sunTransmittance = exp(-shadowDensity * 2.8);
        }

        float stepTransmittance = exp(-density * l.extinction * dt);
        float scattered = 1.0 - stepTransmittance;
        float3 lighting = direct * (sunTransmittance * phase * 0.92 + 0.055) + ambient;

        result.color += result.transmittance * scattered * lighting;
        result.transmittance *= stepTransmittance;
        if (result.transmittance < 0.01)
        {
            result.transmittance = 0.0;
            break;
        }
    }

    result.color *= fade;
    result.transmittance = lerp(1.0, result.transmittance, fade);
    return result;
}

SkyCloudSample CloudCompositeSample(SkyCloudSample front, SkyCloudSample back)
{
    SkyCloudSample result;
    result.color = front.color + front.transmittance * back.color;
    result.transmittance = front.transmittance * back.transmittance;
    result.depth = front.depth < 1.0e8 ? front.depth : back.depth;
    return result;
}

//! Everything the cloud pass needs: the three decks composited front to back. Looking up the
//! order is low to high, looking down high to low; a camera inside a deck is handled by that
//! deck's own slab intersection. `steps` is the total budget; the low deck gets most of it.
public SkyCloudSample SkyCloudVolume(SkySettings s, float3 origin, float3 direction, float3 toLight,
                                    float3 sunRadiance, float4x4 view, int steps, float seed)
{
    SkyCloudSample result;
    result.color = float3(0.0, 0.0, 0.0);
    result.transmittance = 1.0;
    result.depth = 1.0e9;
    if (saturate(s.clouds + s.overcast * 0.35) <= 0.001)
        return result;

    // The three decks share one total budget (20:8:5); the high and middle decks take their
    // fixed cuts first and the low deck, which covers most of the visible sky, gets the rest.
    int highSteps = max(3, steps * 5 / 33);
    int middleSteps = max(4, steps * 8 / 33);
    int lowSteps = max(6, steps - middleSteps - highSteps);
    CloudLayer low = CloudLayerAt(s, 0);
    CloudLayer middle = CloudLayerAt(s, 1);
    CloudLayer high = CloudLayerAt(s, 2);

    if (direction.z >= 0.0)
    {
        result = CloudCompositeSample(
            result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, low, 0, lowSteps, seed));
        if (result.transmittance > 0.003)
            result = CloudCompositeSample(
                result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, middle, 1, middleSteps, seed));
        if (result.transmittance > 0.003)
            result = CloudCompositeSample(
                result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, high, 2, highSteps, seed));
    }
    else
    {
        result = CloudCompositeSample(
            result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, high, 2, highSteps, seed));
        if (result.transmittance > 0.003)
            result = CloudCompositeSample(
                result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, middle, 1, middleSteps, seed));
        if (result.transmittance > 0.003)
            result = CloudCompositeSample(
                result, SkyCloudSlab(s, origin, direction, toLight, sunRadiance, view, low, 0, lowSteps, seed));
    }
    return result;
}

//! Star field on the direction sphere: one spherical cell per degree, a fixed fraction of the
//! cells hold a star, and each star twinkles on its own phase. A texture would need a cubemap
//! and a streaming story for a handful of pixels that are only visible at night.
public float3 SkyStars(SkySettings s, float3 direction)
{
    float2 spherical = float2(atan2(direction.x, direction.y), asin(clamp(direction.z, -1.0, 1.0)));
    float2 degrees = spherical * (180.0 / SKY_PI);
    float2 grid = floor(degrees);
    float2 f = frac(degrees) - 0.5;

    float pick = Hash21(grid);
    if (pick < 0.965)
        return float3(0.0, 0.0, 0.0);

    float2 offset = float2(Hash21(grid + 17.0), Hash21(grid + 41.0)) - 0.5;
    float distanceToStar = length(f - offset * 0.7);
    float star = smoothstep(0.10, 0.0, distanceToStar);
    float twinkle = 0.6 + 0.4 * sin(s.time * 2.0 + pick * 91.0);
    // A star near the horizon would be a speck on the haze that already hides it.
    float horizon = smoothstep(0.0, 0.18, direction.z);
    return float3(0.85, 0.90, 1.0) * (star * twinkle * horizon * saturate(s.stars) * 3.0);
}

//! The moon rides opposite the sun, so the night preset has it high in the sky while the sun
//! is under the horizon. The phase is a Lambertian sphere lit by a direction rotated in the
//! disc's tangent plane, which gives the crescent its terminator without a texture.
public float3 SkyMoon(SkySettings s, float3 direction, float3 toLight)
{
    if (s.moon <= 0.0)
        return float3(0.0, 0.0, 0.0);

    // The tiny x offset keeps the tangent basis away from the degenerate case of a moon
    // exactly at the zenith (latitude 0, noon), where the cross product would be zero.
    float3 moonDirection = normalize(float3(-toLight.x + 0.001, -toLight.y, max(-toLight.z, 0.0) + 0.25));
    float3 right = normalize(cross(float3(0.0, 0.0, 1.0), moonDirection));
    float3 up = cross(moonDirection, right);
    float2 local = float2(dot(direction, right), dot(direction, up)) / MOON_DISC_RADIUS;
    float radius2 = dot(local, local);
    if (radius2 > 1.0)
    {
        // Outside the disc only the halo survives, and it is cheap enough to evaluate here.
        float halo = pow(saturate(dot(direction, moonDirection)), 256.0) * 0.05;
        return float3(0.65, 0.72, 0.90) * halo * saturate(s.moon);
    }

    float3 sphereNormal = float3(local, sqrt(max(1.0 - radius2, 0.0)));
    float phase = (saturate(s.moonPhase) - 0.5) * SKY_PI;
    float3 phaseLight = float3(sin(phase), 0.0, cos(phase));
    float lit = saturate(dot(sphereNormal, phaseLight) * 1.1);
    float edge = 1.0 - smoothstep(0.90, 1.0, sqrt(radius2));
    return float3(0.65, 0.72, 0.90) * (lit * edge * 0.9) * saturate(s.moon);
}

//! Procedural aurora: curtains of light in the northern sky.
//!
//! The sky is addressed in azimuth and altitude, so a curtain is an iso-line of a phase that
//! drifts with altitude and time. The triangle wave turns that line into a thin sheet, the
//! high-frequency sine into the vertical rays inside it, and the slow sine into the pulsation
//! that makes the whole curtain breathe. Two sheets at different offsets cover each other's
//! gaps, which is what keeps the effect from looking like a striped curtain on a rail.
public float3 SkyAurora(SkySettings s, float3 direction, float3 toLight)
{
    if (s.aurora <= 0.0)
        return float3(0.0, 0.0, 0.0);

    float azimuth = atan2(direction.x, direction.y);
    float altitude = asin(clamp(direction.z, -1.0, 1.0));
    // The curtains hang in the north; at the arctic latitude they can swing overhead, but a
    // southern horizon full of green would read as a different phenomenon. The mask starts
    // barely north of east/west so a wide curtain still reaches the frame edges.
    float north = smoothstep(-0.15, 0.55, cos(azimuth));
    // A higher curtain reaches farther up the dome: 180 m is the reference, the knob is in the
    // same units as the scene, so an aurora over a taller valley can be lifted with it.
    float curtainScale = clamp(s.auroraHeight / 180.0, 0.15, 6.0);
    float band = smoothstep(0.04, 0.16, altitude) *
                 (1.0 - smoothstep(0.65 * curtainScale, 1.15 * curtainScale, altitude));
    if (north * band <= 0.0)
        return float3(0.0, 0.0, 0.0);

    float time = s.time * s.auroraSpeed;
    float scale = max(s.auroraScale, 0.05);
    // The fold: the phase drifts with altitude, so the sheet hangs in an S-curve instead of
    // standing up as a straight stripe. Two frequencies keep the curve from repeating.
    float fold = 0.65 * sin(altitude * 4.0 + time * 0.6 + azimuth * 1.3) +
                 0.35 * sin(altitude * 9.0 - time * 0.9 + azimuth * 2.7);
    // Two sheets: one broad and one narrow, drifting at different rates. `max` keeps the
    // overlap from adding into a flat wash.
    float phaseA = azimuth * 3.0 * scale + fold + time * 0.05 + SKY_PI;
    float phaseB = azimuth * 5.0 * scale - fold * 0.7 + time * 0.02 + SKY_PI * 0.35;
    float sheetA = pow(saturate(1.0 - abs(frac(phaseA / (2.0 * SKY_PI)) * 2.0 - 1.0)), 4.0);
    float sheetB = pow(saturate(1.0 - abs(frac(phaseB / (2.0 * SKY_PI)) * 2.0 - 1.0)), 6.0) * 0.55;
    float sheet = max(sheetA, sheetB);

    // Vertical rays: the fine structure that makes the curtain look like it is hanging in
    // folds. The frequency wanders with the noise and the pattern is broken again along the
    // altitude, otherwise the stripes line up into a regular picket fence.
    float rayFrequency = 75.0 + 55.0 * ValueNoise(float2(azimuth * 7.0, time * 0.15));
    float striation = 0.72 + 0.28 * sin(azimuth * rayFrequency + fold * 7.0 + time * 0.4);
    striation *= 0.82 + 0.18 * sin(azimuth * rayFrequency * 2.3 - time * 0.7);
    // Break the rays along their length as well: a curtain is made of segments, not of
    // full-height stripes, and the noise is what hides the sine that produced them.
    float breakup = 0.55 + 0.45 * ValueNoise(float2(azimuth * 18.0 + time * 0.2, altitude * 14.0 - time * 0.6));
    float pulse = 0.6 + 0.4 * sin(time * 1.1 + azimuth * 2.5 + altitude * 5.0);

    float intensity = sheet * striation * breakup * pulse * north * band * saturate(s.aurora);
    // Green at the base, violet at the top: the height inside the curtain, read from the
    // altitude of the ray, is the cheapest stand-in for the real emission layers.
    float3 color = lerp(float3(0.10, 1.0, 0.45), float3(0.60, 0.20, 1.0), smoothstep(0.05, 0.90, altitude));
    return color * intensity * 1.4;
}

// ============================================================================
// COMPOSITE
// ============================================================================

//! Wide halo around the sun. Reflections show it, so a glossy surface keeps a highlight in
//! the traced image; it is not the disc.
public float3 SkyGlow(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance)
{
    float mu = saturate(dot(direction, toLight));
    float halo = pow(mu, 96.0) * 0.3 + pow(mu, 12.0) * 0.035;
    // Overcast leaves a lid, not a hole: the aureole fades out with the disc.
    float visible = 1.0 - 0.9 * saturate(s.overcast);
    return sunRadiance * SunWeather(s) * visible * SkySunTransmittance(s, toLight) * halo;
}

//! Ice-crystal halo and parhelia (sundogs). The 22-degree ring is the angular distance from the
//! sun; the two dogs are bright patches on the same horizontal circle, 22 degrees to either
//! side, with a short tail on the ring. Both follow the same low-sun weight, because these are
//! phenomena of a low sun through ice.
public float3 SkyIceHalo(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance)
{
    float strength = saturate(s.halo);
    if (strength <= 0.0 || toLight.z < -0.01)
        return float3(0.0, 0.0, 0.0);

    float angle = acos(clamp(dot(direction, toLight), -1.0, 1.0));
    float ring = smoothstep(radians(20.2), radians(22.8), angle) *
                 (1.0 - smoothstep(radians(22.8), radians(28.0), angle));

    float lowSun = 1.0 - smoothstep(0.0, 0.55, toLight.z);
    float azimuth = atan2(direction.x, direction.y);
    float sunAzimuth = atan2(toLight.x, toLight.y);
    float elevation = asin(clamp(direction.z, -1.0, 1.0));
    float sunElevation = asin(clamp(toLight.z, -1.0, 1.0));
    float elevationDelta = elevation - sunElevation;
    float left = atan2(sin(azimuth - (sunAzimuth - radians(22.0))),
                       cos(azimuth - (sunAzimuth - radians(22.0))));
    float right = atan2(sin(azimuth - (sunAzimuth + radians(22.0))),
                        cos(azimuth - (sunAzimuth + radians(22.0))));
    float vertical = exp(-pow(elevationDelta / radians(4.2), 2.0));
    float dogLeft = exp(-pow(left / radians(1.7), 2.0)) * vertical;
    float dogRight = exp(-pow(right / radians(1.7), 2.0)) * vertical;
    float tailLeft = exp(-pow(left / radians(6.0), 2.0)) *
                     exp(-pow(elevationDelta / radians(1.0), 2.0));
    float tailRight = exp(-pow(right / radians(6.0), 2.0)) *
                      exp(-pow(elevationDelta / radians(1.0), 2.0));

    float above = smoothstep(-0.01, 0.05, direction.z);
    float halo = ring * (0.012 + 0.010 * lowSun) + (dogLeft + dogRight) * lowSun * 0.035 +
                 (tailLeft + tailRight) * lowSun * 0.010;
    // The ice is mostly white, with the red end of the sunset hidden behind its blue-grey
    // scatter; mixing only half the atmospheric tint keeps it from turning into a red circle.
    float3 tint = sunRadiance * SunWeather(s) * lerp(float3(1.0, 1.0, 1.0),
                                                     SkySunTransmittance(s, toLight), 0.5);
    return tint * halo * strength * above * (1.0 - 0.7 * saturate(s.overcast));
}

//! The visible disc. Only the sky pass draws it — a reflection does not need the geometry.
public float3 SkyDisc(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance)
{
    if (toLight.z < -0.01)
        return float3(0.0, 0.0, 0.0);
    // smoothstep on a decreasing cosine: the outer angle gives the smaller cosine, so it is
    // edge0 and the soft core stays at the centre.
    float disc = smoothstep(cos(SUN_DISC_EDGE), cos(SUN_DISC_CORE), dot(direction, toLight));
    float visible = 1.0 - 0.9 * saturate(s.overcast);
    // The real disc is orders of magnitude brighter than the sky. Without that headroom the
    // low sun sits below the bloom threshold: it is visible to the eye but never lights the
    // glare or spills into the frame. The bloom pass and the lens flare both key off this.
    return sunRadiance * SunWeather(s) * visible * SkySunTransmittance(s, toLight) * disc * 24.0;
}

//! Everything a ray that left the scene sees except the cloud deck: atmosphere, the night sky,
//! the sun's glow and ice halo. The sky pass composites the volumetric deck from its own map on
//! top of this; the cheap single-layer path and reflections add `SkyClouds` themselves. The disc
//! is the caller's choice: the sky pass draws it, a reflection does not need it.
public float3 SkyRadianceClear(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance, int steps)
{
    float night = SkyNight(toLight);
    // At deep night the daylight term is exactly zero (see `SkyAtmosphere`): spending twelve
    // exp samples on it is the most expensive way to render a black sky. The overcast lid is
    // the one part that survives, and it is a constant.
    float3 sky = float3(0.0, 0.0, 0.0);
    if (night < 0.999)
        sky = SkyAtmosphere(s, direction, toLight, sunRadiance, steps);
    else
        sky = float3(0.0067, 0.0072, 0.0081) * saturate(s.overcast);
    if (night > 0.0)
    {
        float clear = 1.0 - saturate(s.overcast);
        sky += (SkyStars(s, direction) + SkyMoon(s, direction, toLight) + SkyAurora(s, direction, toLight)) * night *
               clear;
    }
    sky += SkyGlow(s, direction, toLight, sunRadiance);
    sky += SkyIceHalo(s, direction, toLight, sunRadiance);
    // Below the horizon the sky model is only a fallback for geometry; the ground-level views
    // cover it. A high mountain or a camera above a cloud deck does not, and the old bright
    // horizon-coloured lower hemisphere made cloud gaps look like a yellow sky. Fade to a dark
    // ground bounce instead: clouds seen from above then read against a plausible dark base.
    if (direction.z < 0.0)
    {
        float day = saturate(toLight.z * 2.0 + 0.12);
        float3 lower = float3(0.032, 0.036, 0.044) * (0.15 + 0.85 * day) * (0.6 + 0.4 * SunWeather(s));
        sky = lerp(sky, lower, smoothstep(0.0, 0.22, -direction.z));
    }
    return sky;
}

//! The shared model used by materials and the ray tracer: clear sky plus the cheap single-layer
//! cloud proxy. The volumetric deck is drawn by `Cloud.slang` for the background; keeping the
//! proxy here means a glossy surface still reflects the same sunset clouds without a march per
//! pixel, and the tracer still has a well-defined sky when a ray escapes.
public float3 SkyRadiance(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance, int steps)
{
    float3 sky = SkyRadianceClear(s, direction, toLight, sunRadiance, steps);
    SkyCloudSample clouds = SkyClouds(s, direction, toLight, sunRadiance, steps);
    return sky * clouds.transmittance + clouds.color;
}
