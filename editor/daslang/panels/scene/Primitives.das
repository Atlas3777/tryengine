options gen2
options relaxed_assign = false

module Primitives shared public

//! Default primitive kit for level authoring.
//!
//! The kit is editor content: the meshes live in `editor/assets/meshes` and are committed
//! MeshBinary artifacts (`tools/agent/make-primitives.py`), not imported models and not game
//! content. Each primitive is a unit shape centred at the origin, so one scale is one metre:
//! a cube is 1 m, a sphere has a 1 m diameter, a capsule is 1 m wide and 2 m tall. Creating
//! one makes an ordinary entity — `Name`, `Transform`, `ModelRender` with the default
//! material, and a matching collider — so it is saved, undone and simulated like any other
//! level object.
//!
//! The kit is driven from the top `Create` menu, not from its own window. Placement is a short
//! step in front of the editor camera, dropped to the Z=0 ground plane and lifted by the
//! shape's half height so the primitive stands on the floor.

require math
require tryengine/content/Assets
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Log
require tryengine/render/Model
require tryengine/physics/Physics
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryResources
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/SceneViewPort
require tryeditor/panels/scene/UndoRedo
require imgui
require imgui/imgui_widgets_builtin

let private DEFAULT_MATERIAL_PATH : string = "editor/assets/materials/default.mat"

enum private PrimitiveShape {
    Box
    Sphere
    Capsule
    Cylinder
    Plane
}

struct private PrimitiveDef {
    name      : string
    mesh_path : string
    shape     : PrimitiveShape
    //! Half height above the placement plane, so the primitive stands on the ground.
    rest      : float
}

var private g_defs : array<PrimitiveDef>

// A global array cannot be initialized from an array literal (the initializer would be a
// copy), so the kit table is filled once at module init. The init runs under the CLI gate
// too; it only touches script memory, never a native resource.
[init]
def private InitPrimitiveDefs() {
    g_defs |> push(PrimitiveDef(name = "Cube", mesh_path = "editor/assets/meshes/cube.mesh",
                                shape = PrimitiveShape.Box, rest = 0.5f))
    g_defs |> push(PrimitiveDef(name = "Sphere", mesh_path = "editor/assets/meshes/sphere.mesh",
                                shape = PrimitiveShape.Sphere, rest = 0.5f))
    g_defs |> push(PrimitiveDef(name = "Capsule", mesh_path = "editor/assets/meshes/capsule.mesh",
                                shape = PrimitiveShape.Capsule, rest = 1.0f))
    g_defs |> push(PrimitiveDef(name = "Cylinder", mesh_path = "editor/assets/meshes/cylinder.mesh",
                                shape = PrimitiveShape.Cylinder, rest = 0.5f))
    g_defs |> push(PrimitiveDef(name = "Plane", mesh_path = "editor/assets/meshes/plane.mesh",
                                shape = PrimitiveShape.Plane, rest = 0.0f))
}

//! The shape waits for its mesh/material to become resident: creating an entity before that
//! would leave it without draw pointers and without a body until the next editor action.
struct private PendingPrimitive {
    active : bool
    index  : int
}
var private g_pending : PendingPrimitive = PendingPrimitive()

//! Uid of the authoritative default material. 0 means the data tree is not available yet.
def private DefaultMaterialId() : uint64 {
    return Assets::IdOf(DEFAULT_MATERIAL_PATH)
}

def private IdentityRotation() : float4 {
    return float4(0.0f, 0.0f, 0.0f, 1.0f)
}

//! Requests the kit's meshes and the shared material once, from `EditorStart`. `Reserve`
//! starts the asynchronous read; a primitive cannot be spawned until it reports ready.
//! This must not live in `[init]`: module init also runs under the daslang CLI gate, where
//! the native resource bindings have no `TryengineContext`.
def public PrimitivesStart() {
    Hierarchy::SetCreateMenuHook(@@DrawHierarchyCreateItems)
    let material_id = DefaultMaterialId()
    if (material_id == 0ul) {
        LogError("default material '{DEFAULT_MATERIAL_PATH}' is not registered")
    }
    for (i in range(length(g_defs))) {
        let entry = g_defs[i]
        let mesh_id = Assets::IdOf(entry.mesh_path)
        if (mesh_id == 0ul) {
            LogError("primitive mesh '{entry.mesh_path}' is not registered; check editor/assets/meshes")
            continue
        }
        let refs = Model::Resolve(mesh_id, material_id)
        if (!refs.ok) {
            continue
        }
        if (!Model::IsReady(refs)) {
            if (!Model::Reserve(refs)) {
                LogTrace("primitive '{entry.name}' assets are still loading")
            }
        }
    }
}

//! Collider that matches the unit shape. A plane gets a thin static box: the Jolt plane is
//! infinite, which is wrong for a one-metre authoring primitive.
def private AddShapeCollider(eid : EntityId; shape : PrimitiveShape) {
    if (shape == PrimitiveShape.Box) {
        EcsSet(eid, BoxCollider(half_extents = float3(0.5f, 0.5f, 0.5f)))
    } elif (shape == PrimitiveShape.Sphere) {
        EcsSet(eid, SphereCollider(radius = 0.5f))
    } elif (shape == PrimitiveShape.Capsule) {
        EcsSet(eid, CapsuleCollider(radius = 0.5f, half_height = 0.5f))
    } elif (shape == PrimitiveShape.Cylinder) {
        EcsSet(eid, CylinderCollider(radius = 0.5f, half_height = 0.5f))
    } else {
        EcsSet(eid, BoxCollider(half_extents = float3(0.5f, 0.5f, 0.005f)))
    }
}

//! Creates one primitive entity. `false` means its resources are not resident yet; the
//! caller retries through `g_pending` on the next frame.
def private CreatePrimitive(index : int; position : float3) : bool {
    let entry = g_defs[index]
    let mesh_id = Assets::IdOf(entry.mesh_path)
    if (mesh_id == 0ul) {
        LogError("primitive mesh '{entry.mesh_path}' is not registered")
        return false
    }
    let material_id = DefaultMaterialId()
    if (material_id == 0ul) {
        LogError("primitive '{entry.name}' needs the default material '{DEFAULT_MATERIAL_PATH}'")
        return false
    }
    let refs = Model::Resolve(mesh_id, material_id)
    if (!refs.ok || !Model::IsReady(refs)) {
        // First attempt: start the read. A retry must not call `Reserve` again, because each
        // call increments the resource refcount.
        if (!g_pending.active) {
            Model::Reserve(refs)
        }
        return false
    }

    var mesh_pointer = Model::MeshPointer(refs)
    var material_pointer = Model::MaterialPointer(refs)
    if (mesh_pointer == null || material_pointer == null) {
        LogError("primitive '{entry.name}' mesh or default material failed to load")
        return false
    }

    let eid = Spawn()
    ApplyEntityTransform(eid, position + float3(0.0f, 0.0f, entry.rest), IdentityRotation(),
                         float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = entry.name))
    EcsSet(eid, ModelRender(mesh = mesh_id, material = material_id))
    Model::WriteRefs(eid, refs)
    AddShapeCollider(eid, entry.shape)

    selected_eid = eid
    UndoRedo::RecordCreated(eid, "Create {entry.name}")
    return true
}

// One directional light per scene: the renderer takes the first entity that carries the
// component, so the sun is an ordinary node the user can move and delete like any other.
def private SpawnDirectionalLight() {
    let eid = Spawn()
    ApplyEntityTransform(eid, float3(0.0f, 0.0f, 5.0f), IdentityRotation(), float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "Directional Light"))
    EcsSet(eid, DirectionalLight())
    selected_eid = eid
    UndoRedo::RecordCreated(eid, "Create directional light")
}

def private SpawnPointLight(position : float3) {
    let eid = Spawn()
    ApplyEntityTransform(eid, position + float3(0.0f, 0.0f, 3.0f), IdentityRotation(),
                         float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "Point Light"))
    EcsSet(eid, PointLight())
    selected_eid = eid
    UndoRedo::RecordCreated(eid, "Create point light")
}

def private Request(index : int) {
    if (!CreatePrimitive(index, GetViewportSpawnPoint())) {
        g_pending = PendingPrimitive(active = true, index = index)
    }
}

//! Retries a primitive whose assets were still loading. Called from `EditorUpdate` every
//! frame, so the menu action cannot be lost.
def public UpdatePrimitives() {
    if (!g_pending.active) {
        return
    }
    let index = g_pending.index
    if (index < 0 || index >= length(g_defs)) {
        g_pending.active = false
        return
    }
    if (CreatePrimitive(index, GetViewportSpawnPoint())) {
        g_pending.active = false
    }
}

//! Drops a pending creation when Play starts: it belongs to the Edit-mode scene.
def public StopPrimitives() {
    g_pending.active = false
}

// One function per item keeps the menu call sites ordinary `menu_label`s: the top `Create`
// menu calls them directly, and the Hierarchy empty-space menu calls `DrawHierarchyCreateItems`
// below through the hook `Hierarchy` exposes (it cannot require this module).
def public CreateCube() {
    Request(0)
}

def public CreateSphere() {
    Request(1)
}

def public CreateCapsule() {
    Request(2)
}

def public CreateCylinder() {
    Request(3)
}

def public CreatePlane() {
    Request(4)
}

def public CreatePointLight() {
    SpawnPointLight(GetViewportSpawnPoint())
}

def public CreateDirectionalLight() {
    SpawnDirectionalLight()
}

//! Create entries of the Hierarchy empty-space menu, called through `Hierarchy::SetCreateMenuHook`.
//! The identifiers are separate from the top menu's call sites: one call site is one widget
//! state per frame, and the two menus have different parents.
def public DrawHierarchyCreateItems() : bool {
    if (menu_label(HIER_CREATE_CUBE, (text = "Cube"))) {
        CreateCube()
        return true
    }
    if (menu_label(HIER_CREATE_SPHERE, (text = "Sphere"))) {
        CreateSphere()
        return true
    }
    if (menu_label(HIER_CREATE_CAPSULE, (text = "Capsule"))) {
        CreateCapsule()
        return true
    }
    if (menu_label(HIER_CREATE_CYLINDER, (text = "Cylinder"))) {
        CreateCylinder()
        return true
    }
    if (menu_label(HIER_CREATE_PLANE, (text = "Plane"))) {
        CreatePlane()
        return true
    }
    if (menu_label(HIER_CREATE_POINT_LIGHT, (text = "Point Light"))) {
        CreatePointLight()
        return true
    }
    if (menu_label(HIER_CREATE_SUN, (text = "Directional Light"))) {
        CreateDirectionalLight()
        return true
    }
    return false
}
