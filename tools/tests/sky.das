options gen2
options relaxed_assign = false

//! Atmosphere, weather, night sky and the sun's solar path. The `Sky` component is the
//! authoring block the renderer reads, and `DirectionalLight.time_of_day` is the one place a
//! sun position is computed: sky, shading and shadows all take the same vector from it, so a
//! division here would light the scene from one side while the sky draws the sun on the other.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryengine/render/Render

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def Near(value : float; expected : float) : bool {
    return abs(value - expected) < 1e-4f
}

def LightDirection() : float3 {
    let maybe_light <- get_directional_light()
    if (maybe_light == null) {
        return float3(0.0f, 0.0f, 0.0f)
    }
    let light = unsafe(maybe_light)
    return float3(light.direction.x, light.direction.y, light.direction.z)
}

[export]
def main() : int {
    // Without the component the renderer keeps a plausible clear sky: an old scene must not
    // turn black because the engine grew an atmosphere.
    let defaults <- GetSkySettings()
    Check(defaults != null, "the sky export returns a block without a component")
    if (defaults != null) {
        Check(abs(defaults.rayleigh - 1.6f) < 1e-5f, "a scene without the component keeps the Rayleigh reference")
        Check(abs(defaults.mie - 0.5f) < 1e-5f, "a scene without the component keeps the Mie reference")
        Check(abs(defaults.stars - 1.0f) < 1e-5f, "a scene without the component keeps the stars")
        Check(abs(defaults.moon - 1.0f) < 1e-5f, "a scene without the component keeps the moon")
        Check(abs(defaults.aurora) < 1e-5f, "a scene without the component has no aurora")
        Check(defaults.time >= 0.0f, "the clock is a non-negative number of seconds")
    }

    // The authored block crosses into the renderer field by field; a field the export forgets
    // is a slider that does nothing.
    let sky_eid = Spawn()
    EcsSet(sky_eid, Sky(rayleigh = 3.0f, mie = 0.25f, mie_anisotropy = 0.6f, overcast = 0.5f, haze = 0.2f,
                       stars = 0.5f, moon = 0.25f, moon_phase = 0.75f, aurora = 0.75f,
                       aurora_speed = 1.5f, aurora_height = 300.0f, aurora_scale = 2.0f))

    let authored <- GetSkySettings()
    Check(authored != null, "the authored sky reaches C++")
    if (authored != null) {
        Check(abs(authored.rayleigh - 3.0f) < 1e-5f, "the authored Rayleigh multiplier reaches the block")
        Check(abs(authored.mie - 0.25f) < 1e-5f, "the authored Mie multiplier reaches the block")
        Check(abs(authored.mie_anisotropy - 0.6f) < 1e-5f, "the authored Mie lobe reaches the block")
        Check(abs(authored.overcast - 0.5f) < 1e-5f, "the authored overcast reaches the block")
        Check(abs(authored.haze - 0.2f) < 1e-5f, "the authored haze reaches the block")
        Check(abs(authored.stars - 0.5f) < 1e-5f, "the authored star brightness reaches the block")
        Check(abs(authored.moon - 0.25f) < 1e-5f, "the authored moon brightness reaches the block")
        Check(abs(authored.moon_phase - 0.75f) < 1e-5f, "the authored moon phase reaches the block")
        Check(abs(authored.aurora - 0.75f) < 1e-5f, "the authored aurora reaches the block")
        Check(abs(authored.aurora_speed - 1.5f) < 1e-5f, "the authored aurora speed reaches the block")
        Check(abs(authored.aurora_height - 300.0f) < 1e-5f, "the authored aurora height reaches the block")
        Check(abs(authored.aurora_scale - 2.0f) < 1e-5f, "the authored aurora scale reaches the block")
    }

    // The Inspector writes the component, and the next read has to see the edit without a
    // scene reload.
    var sky = EcsGet(sky_eid, type<Sky>)
    sky.aurora = 0.25f
    sky.overcast = 0.0f
    EcsSet(sky_eid, sky)

    let edited <- GetSkySettings()
    Check(edited != null, "the export keeps returning after an edit")
    if (edited != null) {
        Check(abs(edited.aurora - 0.25f) < 1e-5f, "an edited aurora is read back the same frame")
        Check(abs(edited.overcast) < 1e-5f, "an edited overcast is read back the same frame")
    }

    // The solar path: a non-negative time of day replaces the authored heading.
    let sun_eid = Spawn()
    ApplyEntityTransform(sun_eid, float3(0.0f, 0.0f, 12.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(sun_eid, DirectionalLight(time_of_day = 12.0f, latitude = 68.0f))
    UpdateWorldTransforms()

    var noon = LightDirection()
    let phi = radians(68.0f)
    Check(Near(noon.x, 0.0f), "the noon sun is due south in the northern hemisphere")
    Check(Near(noon.y, -sin(phi)), "the noon sun sits at the latitude's elevation")
    Check(Near(noon.z, cos(phi)), "the noon sun is as high as the latitude allows")

    var light = EcsGet(sun_eid, type<DirectionalLight>)
    light.time_of_day = 6.0f
    EcsSet(sun_eid, light)
    var dawn = LightDirection()
    Check(Near(dawn.x, 1.0f) && Near(dawn.y, 0.0f) && Near(dawn.z, 0.0f), "at 6 h the sun rises in the east")

    light.time_of_day = 18.0f
    EcsSet(sun_eid, light)
    var dusk = LightDirection()
    Check(Near(dusk.x, -1.0f) && Near(dusk.y, 0.0f) && Near(dusk.z, 0.0f), "at 18 h the sun sets in the west")

    light.time_of_day = 0.0f
    EcsSet(sun_eid, light)
    var midnight = LightDirection()
    Check(midnight.z < -0.3f, "at midnight the sun is below the horizon")

    // A negative time keeps the authored direction, which is how every scene before the
    // solar path behaves.
    light.time_of_day = -1.0f
    light.direction = float3(3.0f, 4.0f, 0.0f)
    EcsSet(sun_eid, light)
    var manual = LightDirection()
    Check(Near(manual.x, 0.6f) && Near(manual.y, 0.8f) && Near(manual.z, 0.0f),
          "a negative time of day keeps the authored heading")

    if (g_failures != 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("sky: all checks passed\n")
    return 0
}
