options gen2
options relaxed_assign = false

module TerrainSnow shared public

//! Optional snow cover over a Terrain. The base terrain stays a bare heightmap; this component
//! holds only the snow-specific controls and registers a terrain layer that rebuilds the chunks
//! with the wind-shaped cover. Without this component nothing of the snow code is used.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/world/Terrain
require tryResources

[Component]
struct TerrainSnow {
    //! Mean thickness of the generated snow cover in metres; zero keeps the bare terrain mesh.
    //! The cover rides on top of the heightmap and never changes the map itself.
    @min = 0.0
    @max = 1.5
    snow_depth : float = 0.7f
    //! Draw the generated snow cover. Off rebuilds the chunks from the bare heightmap while
    //! `snow_depth` and the wind settings keep their values for the next toggle.
    @hide
    snow_visible : bool = true
    //! A generated, self-organizing dune field is mixed into the snow cover. The field is built
    //! from `snow_wind_seed`; the editor's Generate/Regenerate/Remove buttons drive the three
    //! states, and a scene keeps the result without storing the texture.
    @hide
    snow_wind_generated : bool = false
    //! Seed of the self-organizing dune field. The same seed and wind produce the same dunes;
    //! Regenerate draws a new one.
    snow_wind_seed : uint = 1u
    //! Prevailing wind in world XY. Only the direction matters; zeros fall back to +X. The
    //! terrain slopes turn this flow and scour or load the snow, so the same heightmap with
    //! another wind gives another set of dunes.
    snow_wind : float2 = float2(1.0f, 0.0f)
    //! How strongly the wind shapes the cover: 0 is a uniform blanket, 1 is the tuned look and
    //! 2 saturates the drifts. The direction field bends around slopes with the same strength.
    @min = 0.0
    @max = 2.0
    snow_wind_strength : float = 1.0f
}

def private Quantize(value : float) : uint64 {
    return uint64(int64(round(value * 1024.0f)))
}

def private Mix(h : uint64; value : uint64) : uint64 {
    return (h ^ value) * 1099511628211ul
}

def private SizeKey(h : uint64; value : float2) : uint64 {
    var result = Mix(h, Quantize(value.x))
    return Mix(result, Quantize(value.y))
}

//! Everything that changes the snow geometry. Zero means the entity has no snow cover.
def private SnowSignature(eid : EntityId) : uint64 {
    var snow = TerrainSnow()
    if (!EcsTryGet(eid, type<TerrainSnow>, snow)) {
        return 0ul
    }
    var h = 1469598103934665603ul
    h = Mix(h, Quantize(snow.snow_depth))
    h = Mix(h, snow.snow_visible ? 1ul : 0ul)
    h = Mix(h, snow.snow_wind_generated ? 1ul : 0ul)
    h = Mix(h, uint64(snow.snow_wind_seed))
    h = SizeKey(h, snow.snow_wind)
    h = Mix(h, Quantize(snow.snow_wind_strength))
    return h != 0ul ? h : 1ul
}

def private BuildSnowChunk(request : TerrainLayerRequest) : TryMesh? {
    var snow = TerrainSnow()
    if (!EcsTryGet(request.eid, type<TerrainSnow>, snow)) {
        return null
    }
    let depth = snow.snow_visible ? snow.snow_depth : 0.0f
    return CreateTerrainSnowChunkMesh(request.heightmap, request.key, request.origin_x, request.origin_y,
                                      request.size_x, request.size_y, request.height_scale, request.height_offset,
                                      request.chunk_size, request.chunk_cells, request.cx, request.cy, request.lod,
                                      request.skirt, depth, snow.snow_wind.x, snow.snow_wind.y,
                                      snow.snow_wind_strength, snow.snow_wind_seed, snow.snow_wind_generated)
}

[init]
def private register_terrain_snow_layer() {
    Terrain::RegisterLayer(Terrain::TerrainLayer(
        name = "TerrainSnow",
        signature = @(eid : EntityId) : uint64 { return SnowSignature(eid) },
        build = @(request : TerrainLayerRequest) : TryMesh? { return BuildSnowChunk(request) }
    ))
}
