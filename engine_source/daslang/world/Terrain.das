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
//! The editor's terrain brushes are deliberately not here yet. Their format (chunk grid, LOD
//! steps, heightmap scale) is what this module freezes first.

require math
require daslib/math_boost
require daslib/linq
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require tryengine/ecs/Types
require tryengine/render/Model
require tryengine/render/Procedural
require tryResources

[Component]
struct Terrain {
    //! Texture asset imported as r16 or r32. Its source image is the height map; the same
    //! guid also gives the CPU samples to the chunk builder.
    @asset = "game:png"
    heightmap : uint64 = 0ul
    //! Material of every chunk. Terrain does not own a shader of its own yet, so any opaque
    //! material works; the snow material is the first intended consumer.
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

struct private TerrainChunk {
    cx : int
    cy : int
    lod : int
    mesh : TryMesh?
    failed : bool = false
}

struct private TerrainState {
    eid : EntityId
    origin : float2 = float2(0.0f, 0.0f)
    heightmap_guid : uint64 = 0ul
    material_guid : uint64 = 0ul
    heightmap : TryHeightmap?
    material : TryMat?
    config_key : uint64 = 0ul
    focus : float2 = float2(0.0f, 0.0f)
    focus_valid : bool = false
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
def private ConfigKey(t : Terrain; origin : float2) : uint64 {
    var h = 1469598103934665603ul
    h = Mix(h, t.heightmap)
    h = SizeKey(h, t.size)
    h = Mix(h, Quantize(t.height_scale))
    h = Mix(h, Quantize(t.height_offset))
    h = Mix(h, Quantize(t.chunk_size))
    h = Mix(h, uint64(t.chunk_cells))
    h = Mix(h, Quantize(t.skirt))
    h = SizeKey(h, origin)
    return h != 0ul ? h : 1ul
}

//! Key of one generated chunk mesh. Chunk coordinates, LOD, every source parameter and the
//! heightmap's load revision take part, so neither a changed scale nor a reimported heightmap
//! reuses the previous upload.
def private MeshKey(t : Terrain; origin : float2; cx, cy, lod : int; revision : uint64) : uint64 {
    var h = ConfigKey(t, origin)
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

def private HeightSample(heightmap : TryHeightmap?; t : Terrain; x, y : float) : float3 {
    // x=height, y=dh/du, z=dh/dv in normalized height units; the caller turns the slope into
    // metres. One call per vertex keeps the chunk builder cheap enough for detailed near LODs.
    let u = (x + t.size.x * 0.5f) / max(t.size.x, 0.0001f)
    let v = (y + t.size.y * 0.5f) / max(t.size.y, 0.0001f)
    return HeightmapHeightSlope(heightmap, u, v)
}

def private Cross(a, b : float3) : float3 {
    return float3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

def private Dot(a, b : float3) : float {
    return a.x * b.x + a.y * b.y + a.z * b.z
}

def private PushVertex(var m : MeshData; position, normal : float3; uv : float2) : uint {
    let index = uint(length(m.positions))
    m.positions |> push(position)
    m.normals |> push(normal)
    m.uvs |> push(uv)
    return index
}

def private AddTriangle(var m : MeshData; a, b, c : uint) {
    m.indices |> push(a)
    m.indices |> push(b)
    m.indices |> push(c)
}

//! A vertical wall hanging from one edge of the chunk. `a`/`b` are the upper vertices, `la`/`lb`
//! their copies `skirt` metres lower; the winding is chosen by the requested outward normal so
//! all four edges face out of the chunk.
def private AddSkirtQuad(var m : MeshData; a, b, la, lb : uint; outward : float3) {
    let pa = m.positions[a]
    let pb = m.positions[b]
    let normal = Cross(pb - pa, m.positions[lb] - pa)
    if (Dot(normal, outward) >= 0.0f) {
        AddTriangle(m, a, b, lb)
        AddTriangle(m, a, lb, la)
    } else {
        AddTriangle(m, a, lb, b)
        AddTriangle(m, a, la, lb)
    }
}

def private AddSkirt(var m : MeshData; a, b : uint; outward : float3; skirt : float) {
    let pa = m.positions[a]
    let pb = m.positions[b]
    let la = PushVertex(m, float3(pa.x, pa.y, pa.z - skirt), outward, m.uvs[a])
    let lb = PushVertex(m, float3(pb.x, pb.y, pb.z - skirt), outward, m.uvs[b])
    AddSkirtQuad(m, a, b, la, lb, outward)
}

def private BuildChunkMesh(heightmap : TryHeightmap?; t : Terrain; origin : float2; cx, cy, lod : int;
                           key : uint64) : TryMesh? {
    let cells = max(1, int(t.chunk_cells >> uint(lod)))
    let stride = cells + 1
    let x0 = -t.size.x * 0.5f + float(cx) * t.chunk_size
    let y0 = -t.size.y * 0.5f + float(cy) * t.chunk_size
    let x1 = min(x0 + t.chunk_size, t.size.x * 0.5f)
    let y1 = min(y0 + t.chunk_size, t.size.y * 0.5f)
    if (x1 <= x0 || y1 <= y0) {
        return null
    }

    var m <- MeshData()
    let vertex_count = stride * stride
    m.positions |> reserve(vertex_count + 8 * stride)
    m.normals |> reserve(vertex_count + 8 * stride)
    m.uvs |> reserve(vertex_count + 8 * stride)
    m.indices |> reserve(cells * cells * 6 + cells * 6 * 4)

    for (j in range(stride)) {
        let fy = float(j) / float(cells)
        let y = y0 + (y1 - y0) * fy
        for (i in range(stride)) {
            let fx = float(i) / float(cells)
            let x = x0 + (x1 - x0) * fx
            let sample = HeightSample(heightmap, t, x, y)
            let z = sample.x * t.height_scale + t.height_offset
            let normal = normalize(float3(-sample.y * t.height_scale / max(t.size.x, 0.0001f),
                                          -sample.z * t.height_scale / max(t.size.y, 0.0001f), 1.0f))
            PushVertex(m, float3(origin.x + x, origin.y + y, z), normal,
                       float2((x + t.size.x * 0.5f) / t.size.x, (y + t.size.y * 0.5f) / t.size.y))
        }
    }

    // The front face is counter-clockwise seen from above, like the procedural strips and the
    // bench valley: (a, b, d) and (a, d, c) both point along +z.
    for (j in range(cells)) {
        for (i in range(cells)) {
            let a = uint(j * stride + i)
            let b = a + 1u
            let c = a + uint(stride)
            let d = c + 1u
            AddTriangle(m, a, b, d)
            AddTriangle(m, a, d, c)
        }
    }

    if (t.skirt > 0.0f) {
        for (i in range(cells)) {
            // y-min edge faces -y; y-max edge faces +y.
            AddSkirt(m, uint(i), uint(i + 1), float3(0.0f, -1.0f, 0.0f), t.skirt)
            let top = uint(cells * stride + i)
            AddSkirt(m, top, top + 1u, float3(0.0f, 1.0f, 0.0f), t.skirt)
        }
        for (j in range(cells)) {
            // x-min edge faces -x; x-max edge faces +x.
            let left = uint(j * stride)
            AddSkirt(m, left, left + uint(stride), float3(-1.0f, 0.0f, 0.0f), t.skirt)
            let right = uint(j * stride + cells)
            AddSkirt(m, right, right + uint(stride), float3(1.0f, 0.0f, 0.0f), t.skirt)
        }
    }

    return CreateProceduralMesh(key, m.positions, m.normals, m.uvs, m.indices)
}

//! Horizontal distance from the camera to the chunk rectangle; a camera outside the terrain
//! measures to the nearest edge, not to the chunk centre.
def private DistanceToChunk(fx, fy : float; t : Terrain; cx, cy : int) : float {
    let x0 = -t.size.x * 0.5f + float(cx) * t.chunk_size
    let y0 = -t.size.y * 0.5f + float(cy) * t.chunk_size
    let x1 = min(x0 + t.chunk_size, t.size.x * 0.5f)
    let y1 = min(y0 + t.chunk_size, t.size.y * 0.5f)
    let dx = fx < x0 ? x0 - fx : (fx > x1 ? fx - x1 : 0.0f)
    let dy = fy < y0 ? y0 - fy : (fy > y1 ? fy - y1 : 0.0f)
    return sqrt(dx * dx + dy * dy)
}

def private DesiredLod(fx, fy : float; t : Terrain; cx, cy : int) : int {
    let distance = DistanceToChunk(fx, fy, t, cx, cy)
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

def private SyncTerrain(var state : TerrainState&; t : Terrain; origin : float2; focus : float3;
                        have_focus : bool) {
    let config_key = ConfigKey(t, origin)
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
        state.chunks.clear()
        state.ready = false
        state.focus_valid = false
        rebuild = true
    }
    state.origin = origin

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
    }

    if (!state.ready) {
        return
    }

    if (have_focus) {
        let local_focus = float2(focus.x - origin.x, focus.y - origin.y)
        if (!state.focus_valid || length(local_focus - state.focus) > 0.25f) {
            state.focus = local_focus
            state.focus_valid = true
        }
    }
    if (!state.focus_valid) {
        return
    }

    var desired : array<int>
    desired.resize(length(state.chunks))
    for (i in range(length(state.chunks))) {
        let chunk = state.chunks[i]
        desired[i] = DesiredLod(state.focus.x, state.focus.y, t, chunk.cx, chunk.cy)
    }

    var builds = 0
    let lod_last = int(max(1u, t.lod_count))
    for (target in range(lod_last)) {
        for (i in range(length(state.chunks))) {
            if (builds >= kBuildsPerFrame) {
                return
            }
            var chunk = state.chunks[i]
            if (chunk.failed || desired[i] != target || (chunk.lod == target && chunk.mesh != null)) {
                continue
            }
            let key = MeshKey(t, origin, chunk.cx, chunk.cy, target, HeightmapRevision(state.heightmap))
            var mesh = BuildChunkMesh(state.heightmap, t, origin, chunk.cx, chunk.cy, target, key)
            chunk.lod = target
            chunk.mesh = mesh
            chunk.failed = mesh == null
            state.chunks[i] = chunk
            builds++
        }
    }
}

//! Updates every terrain for the active camera and regenerates only the chunks whose LOD moved.
//! Call after the transform pass and before rendering. `editor_camera` selects the editor
//! camera in Edit mode; the game (and Play) pass false and skip the editor camera.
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

    var eids : array<EntityId>
    var terrains : array<Terrain>
    var origins : array<float2>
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

//! Pushes the ready chunk meshes of every terrain into the frame's draw list. Called by
//! `Render.get_render_obj` after the entity query; the opaque pass and the TLAS use that same
//! list, so terrain casts raster and ray-traced shadows without a second code path.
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

//! Height in metres at a world point, for gameplay and future physics. Returns zero when the
//! heightmap is not resident yet. Bilinear, edge to edge, matching the mesh builder.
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
