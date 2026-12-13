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
    float halo = pow(saturate(dot(direction, toLight)), 96.0) * 0.3;
    // Overcast leaves a lid, not a hole: the aureole fades out with the disc.
    float visible = 1.0 - 0.9 * saturate(s.overcast);
    return sunRadiance * SunWeather(s) * visible * SkySunTransmittance(s, toLight) * halo;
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
    return sunRadiance * SunWeather(s) * visible * SkySunTransmittance(s, toLight) * disc * 2.0;
}

//! Everything a ray that left the scene sees: atmosphere, the night sky and the sun's halo.
//! The disc is the caller's choice: the sky pass draws it, a reflection does not need it.
public float3 SkyRadiance(SkySettings s, float3 direction, float3 toLight, float3 sunRadiance, int steps)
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
    return sky;
}
