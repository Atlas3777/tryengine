options gen2
options relaxed_assign = false

//! The terrain recipe is an ordinary component: the chunk grid, LOD and heightmap scale must
//! survive the scene round-trip, and the text reader must report the two resources the terrain
//! names (heightmap texture and material) so the loader can preload them.

require math
require daslib/linq
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/world/Terrain

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let eid = Spawn()
    EcsSet(eid, Terrain(heightmap = 111ul, material = 222ul, size = float2(320.0f, 180.0f), height_scale = 35.0f,
                        height_offset = -2.5f, chunk_size = 8.0f, chunk_cells = 96u, lod_count = 5u,
                        near_distance = 30.0f, skirt = 0.75f))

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

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
