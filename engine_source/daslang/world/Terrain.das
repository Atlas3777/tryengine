options gen2
options relaxed_assign = false

module Terrain shared public

//! Runtime terrain: a heightmap texture asset, a configurable chunk grid and distance-based LOD.
//!
//! The heightmap is an ordinary texture imported as r16 or r32; the CPU samples come from the
//! `Heightmap` resource of the same guid (registered with the other resource loaders). This
//! module turns them into world-space chunk meshes through the procedural-mesh cache, so every
//! chunk is an ordinary drawable and traceable mesh: the opaque list, the TLAS and the raster
//! shadow passes all see real geometry. Nearest chunks are built at the source detail; far ones
//! halve the grid each step. Nothing is streamed from disk: the whole heightmap stays resident
//! and only the chunk meshes are regenerated when the LOD changes.
//!
//! Optional surface layers are separate runtime components: their module registers a
//! `TerrainLayer` callback and the base picks the first active layer for the entity. The snow
//! cover (`TerrainSnow`) is one such layer; the base itself only knows the bare heightmap.
//!
//! The editor's terrain brushes live in a separate editor-only layer (the `tryTerrainEditor`
//! module and `TerrainTool.das`): this module stays runtime and only offers
//! `InvalidateArea`/`InvalidateHeightmap` so the editor can ask for the touched chunks.

require math
require daslib/math_boost
require daslib/linq
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require tryengine/ecs/Types
require tryengine/render/Model
require tryResources

[Component]
struct Terrain {
    //! Texture asset imported as r16 or r32. Its source image is the height map; the same
    //! guid also gives the CPU samples to the chunk builder.
    @asset = "game:png"
    heightmap : uint64 = 0ul
    //! Material of every chunk. Terrain does not own a shader of its own yet, so any opaque
    //! material works.
    @asset = "game:mat"
    material : uint64 = 0ul
    //! World extent in metres (x, y); the heightmap covers this rectangle centered on the
    //! entity position. Only the position places the terrain: entity rotation and scale are
    //! not applied to the generated chunks.
    size : float2 = float2(200.0f, 200.0f)
    //! Normalized height 0..1 becomes `height_scale * h + height_offset` in metres.
    height_scale : float = 40.0f
    height_offset : float = 0.0f
    //! Side of one chunk in metres. The near LOD has `chunk_cells` quads per side.
    chunk_size : float = 10.0f
    //! Quads per side of a chunk at LOD 0; each following LOD halves it.
    chunk_cells : uint = 128u
    //! Number of LOD steps; the last one is used past the last distance threshold.
    lod_count : uint = 6u
    //! A chunk whose rectangle is within this distance of the camera draws LOD 0 (the 128-quad
    //! grid, ~8 cm cells at the default 10 m chunk); every next threshold doubles it.
    near_distance : float = 15.0f
    //! Hanging edge depth in metres, hiding the crack between two neighbouring LODs. Zero
    //! keeps the plain grid.
    skirt : float = 0.5f
}

//! One chunk as the render list consumes it. Chunks are not entities: a terrain is one authored
//! entity whose generated geometry would otherwise pollute the scene document with hundreds of
//! runtime nodes. The mesh is already in world space, so the draw carries an identity matrix.
struct public TerrainDraw {
    mesh : TryMesh const?
    material : TryMat const?
    entity_id : uint64
}

//! One chunk request handed to an optional surface layer. The base computed the chunk grid and
//! the heightmap resource; the layer supplies the final mesh (the snow layer adds its cover).
struct public TerrainLayerRequest {
    eid : EntityId
    heightmap : TryHeightmap?
    key : uint64
    origin_x : float
    origin_y : float
    size_x : float
    size_y : float
    height_scale : float
    height_offset : float
    chunk_size : float
    chunk_cells : uint
    cx : int
    cy : int
    lod : int
    skirt : float
}

//! Runtime layer over the bare terrain. `signature` returns zero when the entity lacks the
//! layer, otherwise a key of everything that changes its geometry; `build` returns the chunk
//! mesh with the layer applied. Terrain uses the first registered active layer.
struct public TerrainLayer {
    name : string
    signature : lambda<(eid : EntityId) : uint64>
    build : lambda<(request : TerrainLayerRequest) : TryMesh?>
}

var private g_layers : array<TerrainLayer>

//! Registers a runtime terrain layer; a later registration with the same name replaces it.
def public RegisterLayer(layer : TerrainLayer) {
    for (i in range(length(g_layers))) {
        if (g_layers[i].name == layer.name) {
            g_layers[i] = layer
            return
        }
    }
    g_layers |> push(layer)
}

struct private TerrainChunk {
    cx : int
    cy : int
    lod : int
    //! LOD the camera asked for at the last focus update; kept per chunk so a frame without
    //! camera movement does not recompute the whole grid.
    desired : int = -1
    mesh : TryMesh?
    failed : bool = false
    //! The heightmap samples under this chunk changed. The old mesh stays drawable until the
    //! rebuilt one replaces it, so a brush dab never punches a hole in the terrain.
    dirty : bool = false
}

struct private TerrainState {
    eid : EntityId
    origin : float2 = float2(0.0f, 0.0f)
    size : float2 = float2(200.0f, 200.0f)
    chunk_size : float = 10.0f
    heightmap_guid : uint64 = 0ul
    material_guid : uint64 = 0ul
    heightmap : TryHeightmap?
    material : TryMat?
    config_key : uint64 = 0ul
    layer_index : int = -1
    layer_signature : uint64 = 0ul
    focus : float3 = float3(0.0f, 0.0f, 0.0f)
    focus_valid : bool = false
    desired_valid : bool = false
    ready : bool = false
    requested_heightmap : bool = false
    requested_material : bool = false
    chunks : array<TerrainChunk>
}

var private g_states : array<TerrainState>

//! Chunk mesh uploads per frame. The first frame after a terrain appears must not stall on the
//! hundreds of distant chunks; nearest LODs are always built first.
let private kBuildsPerFrame : int = 8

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

//! Fields that change the set or the geometry of chunks. The material is deliberately absent:
//! swapping it only changes the pointer each chunk draws with.
def private ConfigKey(t : Terrain; origin : float2; layer_signature : uint64) : uint64 {
    var h = 1469598103934665603ul
    h = Mix(h, t.heightmap)
    h = SizeKey(h, t.size)
    h = Mix(h, Quantize(t.height_scale))
    h = Mix(h, Quantize(t.height_offset))
    h = Mix(h, Quantize(t.chunk_size))
    h = Mix(h, uint64(t.chunk_cells))
    h = Mix(h, Quantize(t.skirt))
    h = Mix(h, layer_signature)
    h = SizeKey(h, origin)
    return h != 0ul ? h : 1ul
}

//! Key of one generated chunk mesh. Chunk coordinates, LOD, every source parameter and the
//! heightmap's load revision take part, so neither a changed scale nor a reimported heightmap
//! reuses the previous upload.
def private MeshKey(t : Terrain; origin : float2; layer_signature : uint64; cx, cy, lod : int;
                    revision : uint64) : uint64 {
    var h = ConfigKey(t, origin, layer_signature)
    h = Mix(h, revision)
    h = Mix(h, uint64(uint(cx) | (uint(cy) << 16u)))
    h = Mix(h, uint64(uint(lod)))
    return h != 0ul ? h : 1ul
}

def private HeightAt(heightmap : TryHeightmap?; t : Terrain; x, y : float) : float {
    // Local coordinates are centered on the terrain origin; the heightmap spans edge to edge.
    let u = (x + t.size.x * 0.5f) / max(t.size.x, 0.0001f)
    let v = (y + t.size.y * 0.5f) / max(t.size.y, 0.0001f)
    return HeightmapSample(heightmap, u, v) * t.height_scale + t.height_offset
}

//! Distance from the camera to the chunk box; a camera outside the terrain measures to the
//! nearest edge, not to the chunk centre. The vertical axis takes part: an editor camera high
//! above the map must not keep the chunks below it at the near LOD just because their XY
//! rectangle is small — that was hundreds of thousands of near-detail triangles at 100 m up.
def private DistanceToChunk(fx, fy, fz : float; t : Terrain; cx, cy : int) : float {
    let x0 = -t.size.x * 0.5f + float(cx) * t.chunk_size
    let y0 = -t.size.y * 0.5f + float(cy) * t.chunk_size
    let x1 = min(x0 + t.chunk_size, t.size.x * 0.5f)
    let y1 = min(y0 + t.chunk_size, t.size.y * 0.5f)
    let z0 = min(t.height_offset, t.height_offset + t.height_scale)
    let z1 = max(t.height_offset, t.height_offset + t.height_scale)
    let dx = fx < x0 ? x0 - fx : (fx > x1 ? fx - x1 : 0.0f)
    let dy = fy < y0 ? y0 - fy : (fy > y1 ? fy - y1 : 0.0f)
    let dz = fz < z0 ? z0 - fz : (fz > z1 ? fz - z1 : 0.0f)
    return sqrt(dx * dx + dy * dy + dz * dz)
}

def private DesiredLod(fx, fy, fz : float; t : Terrain; cx, cy : int) : int {
    let distance = DistanceToChunk(fx, fy, fz, t, cx, cy)
    var lod = 0
    var limit = max(t.near_distance, 0.001f)
    let last = int(max(1u, t.lod_count)) - 1
    while (lod < last && distance > limit) {
        lod++
        limit *= 2.0f
    }
    return lod
}

def private TerrainCount(t : Terrain) : float2 {
    let nx = max(t.size.x, 0.0001f) / max(t.chunk_size, 0.0001f)
    let ny = max(t.size.y, 0.0001f) / max(t.chunk_size, 0.0001f)
    return float2(float(max(1, int(ceil(nx)))), float(max(1, int(ceil(ny)))))
}

struct private ResolvedLayer {
    index : int = -1
    signature : uint64 = 0ul
}

def private ResolveLayer(eid : EntityId) : ResolvedLayer {
    for (i in range(length(g_layers))) {
        let signature = g_layers[i].signature(eid)
        if (signature != 0ul) {
            return ResolvedLayer(index = i, signature = signature)
        }
    }
    return ResolvedLayer()
}

def private SyncTerrain(var state : TerrainState&; t : Terrain; origin : float2; focus : float3;
                        have_focus : bool) {
    let layer = ResolveLayer(state.eid)
    let config_key = ConfigKey(t, origin, layer.signature)
    var rebuild = false
    if (t.heightmap != state.heightmap_guid) {
        if (state.requested_heightmap && state.heightmap_guid != 0ul) {
            ReleaseHeightmapResource(state.heightmap_guid)
        }
        state.heightmap_guid = t.heightmap
        state.heightmap = null
        state.requested_heightmap = false
        rebuild = true
    }
    if (t.material != state.material_guid) {
        if (state.requested_material && state.material_guid != 0ul) {
            ReleaseMaterialResource(state.material_guid)
        }
        state.material_guid = t.material
        state.material = null
        state.requested_material = false
    }
    if (config_key != state.config_key) {
        state.config_key = config_key
        state.layer_index = layer.index
        state.layer_signature = layer.signature
        state.chunks.clear()
        state.ready = false
        state.focus_valid = false
        rebuild = true
    }
    state.origin = origin
    state.size = t.size
    state.chunk_size = t.chunk_size

    var heightmap = GetHeightmapPointer(t.heightmap)
    if (heightmap == null) {
        if (state.heightmap != null) {
            // The editor invalidated the resource after a reimport: ask for the new one.
            if (state.requested_heightmap) {
                ReleaseHeightmapResource(state.heightmap_guid)
            }
            state.heightmap = null
            state.requested_heightmap = false
        }
        if (!state.requested_heightmap && t.heightmap != 0ul) {
            RequestLoadHeightmap(t.heightmap)
            state.requested_heightmap = true
        }
        state.ready = false
        return
    }
    if (heightmap != state.heightmap) {
        state.heightmap = heightmap
        rebuild = true
    }

    var material = GetMaterialPointer(t.material)
    if (material == null) {
        if (state.material != null) {
            if (state.requested_material) {
                ReleaseMaterialResource(state.material_guid)
            }
            state.material = null
            state.requested_material = false
        }
        if (!state.requested_material && t.material != 0ul) {
            RequestLoadMaterial(t.material)
            state.requested_material = true
        }
    } else {
        state.material = material
        state.requested_material = false
    }
    if (state.material == null) {
        // Without a material nothing would draw the chunk meshes, and the procedural cache
        // would free them after its grace frames while the state still held the pointers.
        if (state.ready) {
            state.chunks.clear()
            state.ready = false
            rebuild = true
        }
        return
    }

    if (rebuild || length(state.chunks) == 0) {
        let count = TerrainCount(t)
        state.chunks.clear()
        for (cy in range(int(count.y))) {
            for (cx in range(int(count.x))) {
                state.chunks |> push(TerrainChunk(cx = cx, cy = cy, lod = -1))
            }
        }
        state.ready = true
        state.focus_valid = false
        state.desired_valid = false
    }

    if (!state.ready) {
        return
    }

    if (have_focus) {
        let local_focus = float3(focus.x - origin.x, focus.y - origin.y, focus.z)
        if (!state.focus_valid || length(local_focus - state.focus) > 0.25f) {
            state.focus = local_focus
            state.focus_valid = true
            state.desired_valid = false
        }
    }
    if (!state.focus_valid) {
        return
    }
    if (!state.desired_valid) {
        for (i in range(length(state.chunks))) {
            let chunk = state.chunks[i]
            state.chunks[i].desired = DesiredLod(state.focus.x, state.focus.y, state.focus.z, t, chunk.cx, chunk.cy)
        }
        state.desired_valid = true
    }

    var builds = 0
    let lod_last = int(max(1u, t.lod_count))
    for (target in range(lod_last)) {
        for (i in range(length(state.chunks))) {
            if (builds >= kBuildsPerFrame) {
                return
            }
            var chunk = state.chunks[i]
            if (chunk.failed || chunk.desired != target) {
                continue
            }
            if (!chunk.dirty && chunk.lod == target && chunk.mesh != null) {
                continue
            }
            let key = MeshKey(t, origin, state.layer_signature, chunk.cx, chunk.cy, target,
                              HeightmapRevision(state.heightmap))
            var mesh : TryMesh? = null
            if (state.layer_index >= 0) {
                let request = TerrainLayerRequest(
                    eid = state.eid, heightmap = state.heightmap, key = key, origin_x = origin.x,
                    origin_y = origin.y, size_x = t.size.x, size_y = t.size.y, height_scale = t.height_scale,
                    height_offset = t.height_offset, chunk_size = t.chunk_size, chunk_cells = t.chunk_cells,
                    cx = chunk.cx, cy = chunk.cy, lod = target, skirt = t.skirt)
                mesh = g_layers[state.layer_index].build(request)
            } else {
                mesh = CreateTerrainChunkMesh(state.heightmap, key, origin.x, origin.y, t.size.x, t.size.y,
                                              t.height_scale, t.height_offset, t.chunk_size, t.chunk_cells, chunk.cx,
                                              chunk.cy, target, t.skirt)
            }
            chunk.dirty = false
            chunk.failed = mesh == null
            if (mesh != null || chunk.mesh == null) {
                chunk.lod = target
                chunk.mesh = mesh
            }
            state.chunks[i] = chunk
            builds++
        }
    }
}

//! Updates every terrain for the active camera and regenerates only the chunks whose LOD moved.
//! Call after the transform pass and before rendering. `editor_camera` selects the editor
//! camera in Edit mode; the game (and Play) pass false and skip the editor camera.
[profile(name = "Terrain.Update")]
def public Update(editor_camera : bool) {
    var focus = float3(0.0f, 0.0f, 0.0f)
    var have_focus = false
    query() $(eid : EntityId; world : WorldTransform; camera : Camera) {
        if (editor_camera) {
            if (EcsHas(eid, type<EditorCameraTag>)) {
                focus = world.position
                have_focus = true
            }
        } else {
            if (EcsHas(eid, type<EditorCameraTag>)) {
                return
            }
            focus = world.position
            have_focus = true
        }
    }

    var inscope eids : array<EntityId>
    var inscope terrains : array<Terrain>
    var inscope origins : array<float2>
    query() $(eid : EntityId; terrain : Terrain) {
        var world := WorldTransform()
        EcsTryGet(eid, type<WorldTransform>, world)
        eids |> push(eid)
        terrains |> push(terrain)
        origins |> push(float2(world.position.x, world.position.y))
    }

    // Drop runtime state for entities that no longer carry a terrain.
    var si = length(g_states) - 1
    while (si >= 0) {
        var alive = false
        for (eid in eids) {
            if (g_states[si].eid == eid) {
                alive = true
                break
            }
        }
        if (!alive) {
            if (g_states[si].requested_heightmap && g_states[si].heightmap_guid != 0ul) {
                ReleaseHeightmapResource(g_states[si].heightmap_guid)
            }
            if (g_states[si].requested_material && g_states[si].material_guid != 0ul) {
                ReleaseMaterialResource(g_states[si].material_guid)
            }
            erase(g_states, si)
        }
        si--
    }

    for (i in range(length(eids))) {
        var index = -1
        for (j in range(length(g_states))) {
            if (g_states[j].eid == eids[i]) {
                index = j
                break
            }
        }
        if (index < 0) {
            g_states |> emplace(TerrainState(eid = eids[i]))
            index = length(g_states) - 1
        }
        SyncTerrain(g_states[index], terrains[i], origins[i], focus, have_focus)
    }
}

//! True once every terrain has its resources and every chunk has a mesh (or failed to build).
//! The benchmark waits for this before it opens its capture window, so the measured frames
//! draw the complete terrain rather than the part the per-frame build budget happened to finish.
def public IsSettled() : bool {
    for (state in g_states) {
        if (!state.ready) {
            return false
        }
        for (chunk in state.chunks) {
            if (chunk.mesh == null && !chunk.failed) {
                return false
            }
        }
    }
    return true
}

//! Pushes the ready chunk meshes of every terrain into the frame's draw list. Called by
//! `Render.get_render_obj` after the entity query; the opaque pass and the TLAS use that same
//! list, so terrain casts raster and ray-traced shadows without a second code path.
[profile(name = "Terrain.AppendDraws")]
def public AppendDraws(var out : array<TerrainDraw>) {
    for (state in g_states) {
        if (!state.ready || state.material == null) {
            continue
        }
        let entity_id = Ecs::EcsRaw(state.eid)
        for (chunk in state.chunks) {
            if (chunk.mesh == null) {
                continue
            }
            out |> push(TerrainDraw(mesh = chunk.mesh, material = state.material, entity_id = entity_id))
        }
    }
}

//! Marks the chunk meshes whose rectangles overlap a world-space box for rebuilding. The
//! editor's brush changes the CPU heights in place and bumps the heightmap revision;
//! invalidating only the touched chunks keeps a stroke from rebuilding the whole terrain every
//! frame. The old mesh stays in the chunk until its replacement is ready.
def private InvalidateChunkRect(var state : TerrainState&; min_x, min_y, max_x, max_y : float) {
    for (i in range(length(state.chunks))) {
        let chunk = state.chunks[i]
        let x0 = -state.size.x * 0.5f + float(chunk.cx) * state.chunk_size
        let y0 = -state.size.y * 0.5f + float(chunk.cy) * state.chunk_size
        let x1 = min(x0 + state.chunk_size, state.size.x * 0.5f)
        let y1 = min(y0 + state.chunk_size, state.size.y * 0.5f)
        if (x1 < min_x || x0 > max_x || y1 < min_y || y0 > max_y) {
            continue
        }
        // The previous mesh stays drawable: the rebuild replaces it, so a dab never hides the
        // chunk for a frame or two while the new geometry is generated and uploaded.
        state.chunks[i].dirty = true
        state.chunks[i].failed = false
    }
}

//! Marks the chunks under a world-space rectangle for rebuilding on the next update. Called by
//! the editor after a brush dab; the revision bump in the heightmap is what gives the rebuilt
//! chunks a fresh mesh key.
def public InvalidateArea(x0, y0, x1, y1 : float) {
    let world_min_x = min(x0, x1)
    let world_min_y = min(y0, y1)
    let world_max_x = max(x0, x1)
    let world_max_y = max(y0, y1)
    for (si in range(length(g_states))) {
        if (!g_states[si].ready) {
            continue
        }
        InvalidateChunkRect(g_states[si], world_min_x - g_states[si].origin.x,
                            world_min_y - g_states[si].origin.y, world_max_x - g_states[si].origin.x,
                            world_max_y - g_states[si].origin.y)
    }
}

//! Marks every chunk of the terrains using this heightmap for rebuilding. Undo/redo applies a
//! whole stroke record without a brush rectangle, so the affected chunks are not known there.
def public InvalidateHeightmap(heightmap_guid : uint64) {
    for (si in range(length(g_states))) {
        if (!g_states[si].ready || g_states[si].heightmap_guid != heightmap_guid) {
            continue
        }
        InvalidateChunkRect(g_states[si], -g_states[si].size.x * 0.5f, -g_states[si].size.y * 0.5f,
                            g_states[si].size.x * 0.5f, g_states[si].size.y * 0.5f)
    }
}

//! Height in metres of the bare heightmap at a world point, for the editor brush and base
//! queries. Returns zero when the heightmap is not resident yet. Bilinear, edge to edge,
//! matching the mesh builder's ground surface.
def public HeightAtWorld(t : Terrain; origin : float2; x, y : float) : float {
    let heightmap = GetHeightmapPointer(t.heightmap)
    if (heightmap == null) {
        return 0.0f
    }
    let lx = x - origin.x
    let ly = y - origin.y
    if (lx < -t.size.x * 0.5f || ly < -t.size.y * 0.5f || lx > t.size.x * 0.5f || ly > t.size.y * 0.5f) {
        return 0.0f
    }
    return HeightAt(heightmap, t, lx, ly)
}

[init]
def terrain_component_deps() {
    EcsIO::RegisterComponentDeps(Ecs::ecs_hash(type<Terrain>),
        @(var cfg : ConfigFormat::StructField?; var deps : EcsIO::EcsTemplateDeps) : void {
            if (cfg == null) {
                return
            }
            var terrain : Terrain = Terrain()
            EcsIO::ReadInto(cfg, terrain)
            if (terrain.heightmap != 0ul && !deps.heightmaps.contains(terrain.heightmap)) {
                deps.heightmaps |> push(terrain.heightmap)
            }
            if (terrain.material != 0ul && !deps.materials.contains(terrain.material)) {
                deps.materials |> push(terrain.material)
            }
        })
}
