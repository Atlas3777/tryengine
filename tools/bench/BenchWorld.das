options gen2
options relaxed_assign = false

module BenchWorld shared public

//! The benchmark scene, built from the editor's committed primitive artifacts.
//!
//! The scene is authored in code, not in a `.scene` document: a benchmark has to be identical
//! on every run and parameterised by the sweep, and a text scene plus a pak build in between
//! would make the run depend on the editor. The primitives (`editor/assets/meshes`) are the
//! unit shapes the editor's Create menu uses, so the same loader, BLAS build and materials are
//! exercised as in real content.
//!
//! The basin and the lights are created once, before the measured frames. The bodies are the
//! exception: one is dropped every simulation step until `bodies`, so the pile grows, packs and
//! spills over the rim exactly the same way on every machine — the spawn ordinal is the step
//! counter, not a timer.

require math
require tryengine/content/Assets
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Model
require tryResources

let private kCubePath : string = "editor/assets/meshes/cube.mesh"
let private kPlanePath : string = "editor/assets/meshes/plane.mesh"
let private kSpherePath : string = "editor/assets/meshes/sphere.mesh"
let private kMaterialPath : string = "editor/assets/materials/default.mat"

var private g_cube = ModelRefs()
var private g_plane = ModelRefs()
var private g_sphere = ModelRefs()
var private g_material : uint64
var private g_requested : bool
var private g_pool : array<EntityId>

//! Registers the primitive artifacts and reports whether they are resident. `false` means a
//! read is in flight and the caller must try again next frame: spawning before the pair is
//! ready leaves an entity without a draw call and without a body.
def public Prepare() : bool {
    if (g_material == 0ul) {
        g_material = Assets::RegisterPath(kMaterialPath)
        if (g_material == 0ul) {
            LogError("benchmark: material '{kMaterialPath}' is not registered")
            return false
        }
    }
    if (g_cube.mesh == 0ul) {
        let mesh = Assets::RegisterPath(kCubePath)
        if (mesh == 0ul) {
            LogError("benchmark: mesh '{kCubePath}' is not registered")
            return false
        }
        g_cube = Model::Resolve(mesh, g_material)
    }
    if (g_plane.mesh == 0ul) {
        let mesh = Assets::RegisterPath(kPlanePath)
        if (mesh == 0ul) {
            LogError("benchmark: mesh '{kPlanePath}' is not registered")
            return false
        }
        g_plane = Model::Resolve(mesh, g_material)
    }
    if (g_sphere.mesh == 0ul) {
        let mesh = Assets::RegisterPath(kSpherePath)
        if (mesh == 0ul) {
            LogError("benchmark: mesh '{kSpherePath}' is not registered")
            return false
        }
        g_sphere = Model::Resolve(mesh, g_material)
    }
    if (Model::IsReady(g_cube) && Model::IsReady(g_plane) && Model::IsReady(g_sphere)) {
        return true
    }
    // Each `Reserve` takes a reference, so it happens once for the whole run.
    if (!g_requested) {
        g_requested = true
        Model::Reserve(g_cube)
        Model::Reserve(g_plane)
        Model::Reserve(g_sphere)
    }
    return false
}

def private SpawnModel(refs : ModelRefs; name : string; position : float3; rotation : float4; scale : float3) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, position, rotation, scale)
    EcsSet(eid, Name(value = name))
    EcsSet(eid, ModelRender(mesh = refs.mesh, material = refs.material))
    Model::WriteRefs(eid, refs)
    return eid
}

//! The ground is the Jolt plane: infinite, so a box that leaves the visible quad still lands on
//! something. The visible plane is scaled to `half_extent` and is a draw call like any other.
def public BuildGround(half_extent : float) : EntityId {
    let eid = SpawnModel(g_plane, "Ground", float3(0.0, 0.0, 0.0), float4(0.0, 0.0, 0.0, 1.0),
                         float3(half_extent * 2.0, half_extent * 2.0, 1.0))
    EcsSet(eid, RigidBody(motion = int(PhysicsMotion.Static)))
    EcsSet(eid, PlaneCollider(half_extents = float3(half_extent, half_extent, 0.0)))
    return eid
}

//! The basin: four static walls on the infinite Jolt plane, so the first bodies pile up inside
//! and later ones spill over the rim and roll away — the solver sees contacts, stacking and
//! sliding instead of a few boxes falling into the void.
def public BuildBasin(center : float3; half : float; height : float) : void {
    let thickness = 0.4
    let length = (half + thickness * 0.5) * 2.0
    for (i in range(4)) {
        let along_x = i >= 2
        let sign = (i % 2 == 0) ? 1.0 : -1.0
        let offset = half + thickness * 0.5
        let position = center + float3(along_x ? 0.0 : sign * offset, along_x ? sign * offset : 0.0,
                                       height * 0.5)
        let scale = along_x ? float3(length, thickness, height) : float3(thickness, length, height)
        let eid = SpawnModel(g_cube, "Basin wall {i}", position, float4(0.0, 0.0, 0.0, 1.0), scale)
        EcsSet(eid, RigidBody(motion = int(PhysicsMotion.Static)))
        EcsSet(eid, BoxCollider(half_extents = scale * 0.5))
    }
}

//! One body of the pool. `ordinal` is the spawn counter, so frame N drops exactly what frame N
//! drops on any machine: positions are integer arithmetic over the ordinal, not random. Balls
//! and cubes alternate, because a mixed pile has different contact patterns than uniform balls.
def public SpawnPoolBody(ordinal : int; half : float; drop_height : float) : void {
    // Scatter inside the basin: two co-prime multipliers over 97 give a low-discrepancy grid
    // that never repeats a spot twice in a row.
    let u = float((ordinal * 37) % 97) / 96.0 * 2.0 - 1.0
    let v = float((ordinal * 61 + 23) % 97) / 96.0 * 2.0 - 1.0
    let position = float3(u * (half - 0.9), v * (half - 0.9), drop_height + float(ordinal % 5) * 0.6)
    let yaw = quat_from_unit_vec_ang(float3(0.0, 0.0, 1.0), float((ordinal * 29) % 360) * (PI / 180.0))
    let ball = ordinal % 2 == 0

    let identity = float4(0.0, 0.0, 0.0, 1.0)
    let unit = float3(1.0, 1.0, 1.0)
    let eid = ball ? SpawnModel(g_sphere, "Ball", position, identity, unit) : SpawnModel(g_cube, "Cube", position, yaw, unit)
    EcsSet(eid, RigidBody(motion = int(PhysicsMotion.Dynamic), mass = 1.0))
    if (ball) {
        EcsSet(eid, SphereCollider(radius = 0.5))
    } else {
        EcsSet(eid, BoxCollider(half_extents = float3(0.5, 0.5, 0.5)))
    }
    g_pool |> push(eid)
}

def public PoolCount() : int {
    return length(g_pool)
}

//! The scene's look. Exposure and SSAO are authored here, in the component the renderer
//! actually reads: the app copies `SceneSettings` into `RenderSettings` every frame, so a
//! number set from the environment never reaches the screen without this entity.
def public BuildSettings(exposure : float; ssao : bool; csm : bool; bloom : bool; bloom_intensity : float;
                         bloom_threshold : float) : void {
    let eid = Spawn()
    EcsSet(eid, Name(value = "Scene Settings"))
    EcsSet(eid, SceneSettings(exposure = exposure, ssao = ssao, csm = csm, bloom = bloom,
                              bloom_intensity = bloom_intensity, bloom_threshold = bloom_threshold, afterimage = 0.0f))
}

//! The sun. Shadows are a ray query built against the same TLAS the meshes feed, so this is
//! the only switch the shadow benchmark needs. `time_of_day` below zero keeps the authored
//! heading; otherwise it puts the sun on the solar path, which is how the night preset is
//! reached without a scene document.
def public BuildSun(cast_shadows : bool; time_of_day : float) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, float3(0.0, 0.0, 12.0), float4(0.0, 0.0, 0.0, 1.0), float3(1.0, 1.0, 1.0))
    EcsSet(eid, Name(value = "Sun"))
    EcsSet(eid, DirectionalLight(direction = normalize(float3(0.4, 0.35, 0.85)), intensity = 3.0,
                                 cast_shadows = cast_shadows, time_of_day = time_of_day))
    return eid
}

//! The scene's atmosphere and night sky. The benchmark always builds the component, so a run
//! can exercise the same `GetSkySettings` path the editor and the game use; `aurora = 0` is
//! the clear sky the other runs were measured with.
def public BuildSky(aurora : float; overcast : float; clouds : float) : EntityId {
    let eid = Spawn()
    EcsSet(eid, Name(value = "Sky"))
    EcsSet(eid, Sky(aurora = aurora, overcast = overcast, clouds = clouds))
    return eid
}

//! A ring of point lights above the pile. Their cost is per shaded fragment, so the count is
//! the knob; positions are fixed and lit geometry is in the middle of the ring.
def public BuildPointLights(center : float3; count : int) : void {
    if (count <= 0) {
        return
    }
    for (i in range(count)) {
        let angle = 2.0 * PI * float(i) / float(count)
        let radius = 9.0
        let position = center + float3(radius * cos(angle), radius * sin(angle), 6.0 + 1.5 * sin(3.0 * angle))
        let eid = Spawn()
        ApplyEntityTransform(eid, position, float4(0.0, 0.0, 0.0, 1.0), float3(1.0, 1.0, 1.0))
        EcsSet(eid, Name(value = "Point Light"))
        EcsSet(eid, PointLight(color = LightColor(i), intensity = 12.0, radius = 18.0))
    }
}

def private LightColor(index : int) : ubyte4 {
    // Deterministic palette: warm on even indices, cool on odd ones, full alpha.
    let even = index % 2 == 0
    let r = even ? 255 : 215
    let g = even ? 235 : 190
    let b = even ? 190 : 235
    return ubyte4(r, g, b, 255)
}

def public BuildCamera(position : float3; rotation : float4) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, position, rotation, float3(1.0, 1.0, 1.0))
    EcsSet(eid, Name(value = "Camera"))
    EcsSet(eid, Camera(fov = 70.0, near_plane = 0.1, far_plane = 400.0))
    return eid
}

def public MoveCamera(eid : EntityId; position : float3; rotation : float4) {
    EcsSet(eid, Transform(position = position, rotation = rotation, scale = float3(1.0, 1.0, 1.0)))
}
