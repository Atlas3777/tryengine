options gen2
options relaxed_assign = false

module TerrainSnowUI shared public

//! Snow controls drawn inside the TerrainSnow component of the Inspector.
//!
//! The component owns the data; this panel only offers the actions that are awkward as plain
//! fields: a visibility toggle that rebuilds the chunks, and generating, regenerating or
//! removing the self-organizing wind field. The generated field itself is never serialized:
//! the scene stores its seed and the builder grows the same dunes from it.

require math
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_boost_v2
require tryengine/ecs/Ecs
require tryengine/world/TerrainSnow

def private NextWindSeed(previous : uint) : uint {
    // Wall time gives every click a new value; the previous seed keeps the sequence from
    // repeating when two clicks land in the same clock tick.
    let stamp = uint(get_time_nsec(0l) >> 8l)
    var seed = (stamp ^ (previous * 2654435761u)) | 1u
    if (seed == previous) {
        seed += 1u
    }
    return seed
}

//! Draws below the component fields: the Inspector calls it after the generic values were
//! written back, so the buttons and the field widgets own disjoint state.
def public DrawTerrainSnowActions(eid : EntityId) {
    var snow = TerrainSnow()
    if (!EcsTryGet(eid, type<TerrainSnow>, snow)) {
        return
    }

    separator(TERRAIN_SNOW_SEPARATOR)
    text_disabled(TERRAIN_SNOW_HEADING, (text = "Snow cover"))

    if (button(TERRAIN_SNOW_VISIBILITY, (text = snow.snow_visible ? "Hide snow" : "Show snow"))) {
        snow.snow_visible = !snow.snow_visible
        EcsSet(eid, snow)
    }

    if (snow.snow_wind_generated) {
        if (button(TERRAIN_SNOW_REGENERATE, (text = "Regenerate wind"))) {
            snow.snow_wind_seed = NextWindSeed(snow.snow_wind_seed)
            snow.snow_wind_generated = true
            snow.snow_visible = true
            snow.snow_wind_strength = max(snow.snow_wind_strength, 0.01f)
            EcsSet(eid, snow)
        }
        same_line(TERRAIN_SNOW_REGENERATE_SAME)
    } else {
        if (button(TERRAIN_SNOW_GENERATE, (text = "Generate wind"))) {
            snow.snow_wind_seed = NextWindSeed(snow.snow_wind_seed)
            snow.snow_wind_generated = true
            snow.snow_visible = true
            snow.snow_wind_strength = max(snow.snow_wind_strength, 1.0f)
            EcsSet(eid, snow)
        }
        same_line(TERRAIN_SNOW_GENERATE_SAME)
    }
    if (button(TERRAIN_SNOW_REMOVE, (text = "Remove wind"))) {
        snow.snow_wind_generated = false
        snow.snow_wind_strength = 0.0f
        EcsSet(eid, snow)
    }

    if (snow.snow_wind_generated) {
        text_disabled(TERRAIN_SNOW_STATE,
                      (text = "Generated dune field, seed {snow.snow_wind_seed:d}. Regenerate makes new dunes; Remove returns to a flat cover."))
    } elif (snow.snow_wind_strength > 0.0f) {
        text_disabled(TERRAIN_SNOW_STATE,
                      (text = "Manual wind. Generate adds the self-organizing dune field with a fresh seed."))
    } else {
        text_disabled(TERRAIN_SNOW_STATE,
                      (text = "No wind: the snow stays a uniform layer. Generate grows self-organizing dunes."))
    }
    if (!snow.snow_visible) {
        text_disabled(TERRAIN_SNOW_HIDDEN_STATE,
                      (text = "The snow geometry is hidden; the heightmap and the wind settings are kept."))
    }
}
