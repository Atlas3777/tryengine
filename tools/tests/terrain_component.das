options gen2
options relaxed_assign = false

//! Terrain is the bare heightmap recipe; the snow cover is a separate component on the same
//! entity. Both must survive the scene round-trip, and the terrain reader must still report the
//! two resources the base names (heightmap texture and material).

require math
require daslib/linq
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/world/Terrain
require tryengine/world/TerrainSnow

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let defaults = Terrain()
    Check(abs(defaults.size.x - 200.0f) < 1e-5f, "the terrain has a default extent")
    Check(abs(defaults.height_scale - 40.0f) < 1e-5f, "the terrain has a default height scale")
    Check(defaults.material == 0ul && defaults.heightmap == 0ul, "the terrain starts without resources")

    let snow_defaults = TerrainSnow()
    Check(abs(snow_defaults.snow_depth - 0.7f) < 1e-5f, "the snow cover has a default depth")
    Check(abs(snow_defaults.snow_wind.x - 1.0f) < 1e-5f && abs(snow_defaults.snow_wind.y) < 1e-5f,
          "the snow cover has a default wind direction")
    Check(abs(snow_defaults.snow_wind_strength - 1.0f) < 1e-5f, "the snow cover has a default wind strength")
    Check(snow_defaults.snow_visible, "the snow cover is visible by default")
    Check(!snow_defaults.snow_wind_generated, "the snow cover starts without a generated dune field")
    Check(snow_defaults.snow_wind_seed == 1u, "the generated dune field has a default seed")

    let eid = Spawn()
    EcsSet(eid, Terrain(heightmap = 111ul, material = 222ul, size = float2(320.0f, 180.0f), height_scale = 35.0f,
                        height_offset = -2.5f, chunk_size = 8.0f, chunk_cells = 96u, lod_count = 5u,
                        near_distance = 30.0f, skirt = 0.75f))
    EcsSet(eid, TerrainSnow(snow_depth = 0.9f, snow_visible = false, snow_wind_generated = true,
                            snow_wind_seed = 77u, snow_wind = float2(0.4f, -0.7f), snow_wind_strength = 1.25f))

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Prefab, "terrain")
    var deps : EcsIO::EcsTemplateDeps
    var tpl <- EcsIO::ReadTemplateDeps(text, deps)
    Check(empty(EcsIO::TakeReadError()), "the terrain plan reads")
    Check(deps.heightmaps.contains(111ul), "the heightmap is reported as a dependency")
    Check(deps.materials.contains(222ul), "the terrain material is reported as a dependency")
    Check(length(tpl.nodes) == 1, "the plan keeps one node")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the plan spawns one node")
    if (length(ids) != 1) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }

    var terrain := Terrain()
    Check(EcsTryGet(ids[0], type<Terrain>, terrain), "the terrain survives the round-trip")
    Check(terrain.heightmap == 111ul && terrain.material == 222ul, "the asset ids survive")
    Check(abs(terrain.size.x - 320.0f) < 1e-5f && abs(terrain.size.y - 180.0f) < 1e-5f, "the world extent survives")
    Check(abs(terrain.height_scale - 35.0f) < 1e-5f && abs(terrain.height_offset + 2.5f) < 1e-5f,
          "the height scale survives")
    Check(abs(terrain.chunk_size - 8.0f) < 1e-5f, "the chunk size survives")
    Check(terrain.chunk_cells == 96u && terrain.lod_count == 5u, "the mesh configuration survives")
    Check(abs(terrain.near_distance - 30.0f) < 1e-5f && abs(terrain.skirt - 0.75f) < 1e-5f,
          "the LOD and skirt configuration survives")

    var snow := TerrainSnow()
    Check(EcsTryGet(ids[0], type<TerrainSnow>, snow), "the snow component survives the round-trip")
    Check(abs(snow.snow_depth - 0.9f) < 1e-5f, "the snow depth survives")
    Check(abs(snow.snow_wind.x - 0.4f) < 1e-5f && abs(snow.snow_wind.y + 0.7f) < 1e-5f,
          "the wind direction survives")
    Check(abs(snow.snow_wind_strength - 1.25f) < 1e-5f, "the wind strength survives")
    Check(!snow.snow_visible, "the snow visibility survives")
    Check(snow.snow_wind_generated, "the generated dune field flag survives")
    Check(snow.snow_wind_seed == 77u, "the dune field seed survives")

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
