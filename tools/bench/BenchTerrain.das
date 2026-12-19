options gen2
options relaxed_assign = false

module BenchTerrain shared public

//! The runtime terrain scene of the benchmark: the game's `Ebathmap` heightmap under the
//! Default material, built through the ordinary `Terrain` component and chunk system. Snow is
//! an optional `TerrainSnow` component, off unless `snow_depth > 0`. It is separate from the
//! body basin so the cost of drawing generated terrain can be measured on its own.
//!
//! The heightmap artefact is addressed by its stable asset uid; the bench app registers every
//! loose artefact under `game/artifacts/runtime` before scripts start, so the resource loader
//! finds it without the editor's path table.

require tryengine/content/Assets
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Model
require tryengine/world/Terrain
require tryengine/world/TerrainSnow
require tryResources
require bench/BenchSpline

let private kMaterialPath : string = "editor/assets/materials/default.mat"
let private kHeightmapGuid : uint64 = 13015279925423993277ul

var private g_material : uint64 = 0ul
var private g_entity : EntityId = INVALID_ENTITY_ID

def public Build(size : float2; height_scale, height_offset : float; chunk_size : float; chunk_cells, lod_count : uint;
                 near_distance, skirt : float; snow_depth : float; snow_wind : float2; snow_strength : float;
                 snow_generated : bool; snow_seed : uint) : bool {
    if (g_entity != INVALID_ENTITY_ID) {
        return true
    }
    if (g_material == 0ul) {
        g_material = Assets::RegisterPath(kMaterialPath)
        if (g_material == 0ul) {
            LogError("benchmark: terrain material '{kMaterialPath}' is not registered")
            return false
        }
    }
    let eid = Spawn()
    ApplyEntityTransform(eid, float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "Terrain"))
    EcsSet(eid, Terrain(heightmap = kHeightmapGuid, material = g_material, size = size, height_scale = height_scale,
                        height_offset = height_offset, chunk_size = chunk_size, chunk_cells = chunk_cells,
                        lod_count = lod_count, near_distance = near_distance, skirt = skirt))
    if (snow_depth > 0.0f) {
        EcsSet(eid, TerrainSnow(snow_depth = snow_depth, snow_wind_generated = snow_generated,
                                snow_wind_seed = snow_seed, snow_wind = snow_wind,
                                snow_wind_strength = snow_strength))
    }
    g_entity = eid
    return true
}

//! Camera path over the terrain: a ring inside the 200 m square, just above the tallest possible
//! ridge, so the near chunks sit at the LOD the player sees rather than at a distant aerial view.
def public CameraPath(height_scale : float) : SplinePath {
    return <- BenchSpline::Ring(float3(0.0, 0.0, height_scale + 8.0), 70.0, 10.0, 6)
}
