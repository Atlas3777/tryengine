options gen2
options relaxed_assign = false

module Model shared public

//! Runtime resolution of the authored `ModelRender` component.
//!
//! `ModelRender` holds a mesh guide plus an optional authored material uid. The pointers a
//! draw call needs live in two runtime-only components (`MeshRef`, `MaterialRef`), exactly
//! the pair the renderer reads. Resolution happens when an entity is created
//! (`Prefab::Spawn`, `Scene::Load`) or when the editor re-applies a material — never in the
//! frame loop: loading is the loader's job (`Loader::Load`), and a model that is not ready is
//! an error, not a pop-in.
//!
//! The material id is the override uid when it is set, and the mesh artifact default
//! otherwise. A derived (imported) material therefore never appears in authored content: the
//! field addresses an authoritative `.mat` by the uid from its sidecar, and the mesh default
//! is the only way to reach an imported one.

require strings
require daslib/linq
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/core/Log
require tryengine/ecs/Types
require tryResources

//! The resolved mesh pointer of an entity. Runtime-only: never written to a scene, never
//! drawn by the Inspector.
[Component(hidden, transient)]
struct MeshRef {
    mesh : TryMesh? = null
}

[Component(hidden, transient)]
struct MaterialRef {
    material : TryMat? = null
}

//! Authored pair resolved to resource ids. `material` is 0 when the mesh has no default and
//! nothing overrides it.
struct public ModelRefs {
    mesh     : uint64 = 0ul
    material : uint64 = 0ul
    ok       : bool = false
}

//! Authoritative-material default of a mesh, as baked into its artifact. 0 while the mesh is
//! not loaded, or when the source primitive had no material.
def public MeshMaterial(mesh_id : uint64) : uint64 {
    if (mesh_id == 0ul) {
        return 0ul
    }
    return MeshDefaultMaterial(mesh_id)
}

//! Resolves the authored pair. Pure: it reads the loaded mesh artifact, and never requests or
//! waits, so a caller can decide what "not ready" means for it.
def public Resolve(mesh_id : uint64; material_id : uint64) : ModelRefs {
    var refs = ModelRefs()
    refs.mesh = mesh_id
    refs.ok = true

    if (material_id != 0ul) {
        refs.material = material_id
        return refs
    }

    refs.material = MeshMaterial(mesh_id)
    return refs
}

//! Pure readiness check: no request, no wait. A scene checks this before it touches the
//! world; the resources are resident because the loader still holds them.
def public IsReady(refs : ModelRefs) : bool {
    if (!refs.ok || refs.mesh == 0ul || GetMeshPointer(refs.mesh) == null) {
        return false
    }
    if (refs.material == 0ul) {
        // Geometry without a material: the entity has no draw call until it gets one.
        return true
    }
    return GetMaterialPointer(refs.material) != null
}

//! Requests everything the pair needs and reports whether it is usable right now: no waiting,
//! no coroutine. `false` means a resource is missing or still loading, and the caller must not
//! create the entity. This is the editor's on-demand path (ProBuilder's grid material is
//! requested when the tool is used); runtime spawn uses `Hold` and never starts a read.
def public Reserve(refs : ModelRefs) : bool {
    if (!refs.ok || refs.mesh == 0ul) {
        return false
    }

    RequestLoadMesh(refs.mesh)
    if (refs.material != 0ul) {
        RequestLoadMaterial(refs.material)
    }
    return IsReady(refs)
}

//! Reference-only counterpart of `Reserve` for the runtime: the loader preloaded the pair, the
//! spawn only takes its own reference. `false` is a preload error, not a reason to read the
//! disk from the spawn path.
def public Hold(refs : ModelRefs) : bool {
    if (!refs.ok || refs.mesh == 0ul) {
        return false
    }

    if (!HoldMeshResource(refs.mesh)) {
        return false
    }
    if (refs.material != 0ul && !HoldMaterialResource(refs.material)) {
        return false
    }
    return IsReady(refs)
}

//! The resolved pointers, valid only after `Reserve`/`IsReady` reported the pair usable.
def public MeshPointer(refs : ModelRefs) : TryMesh? {
    return refs.mesh != 0ul ? GetMeshPointer(refs.mesh) : null
}

def public MaterialPointer(refs : ModelRefs) : TryMat? {
    return refs.material != 0ul ? GetMaterialPointer(refs.material) : null
}

//! Writes the resolved pointers of an entity that already carries `ModelRender`. `false` means
//! there is no model or its resources are not ready; the caller reports it.
def public WriteRefs(eid : EntityId; refs : ModelRefs) {
    EcsSet(eid, MeshRef(mesh = MeshPointer(refs)))
    EcsSet(eid, MaterialRef(material = MaterialPointer(refs)))
}

// Last appearance applied by `ApplyToEntity`: entity plus the ids it was resolved to.
var private g_last_model_eid : uint64 = 0ul
var private g_last_model_mesh : uint64 = 0ul
var private g_last_model_material : uint64 = 0ul
var private g_reapply_pending : bool = false

//! Re-resolves the authored `model` of every entity into the runtime pointer components.
//!
//! The world snapshot used by Play/Stop and hot reload restores component values but not raw
//! pointers: the `MeshRef`/`MaterialRef` values come back null. Resources are resident at that
//! point (the scene and ProBuilder hold references), so this is one registry lookup per entity.
//! The `ApplyToEntity` cache is dropped too, otherwise selecting an entity whose pair was
//! already applied would skip the write and leave it invisible.
def public ReapplyPointers() {
    g_reapply_pending = false
    var eids : array<EntityId>
    var resolved : array<ModelRefs>
    query() $(eid : EntityId; model : ModelRender) {
        let refs = Resolve(model.mesh, model.material)
        if (!refs.ok || refs.mesh == 0ul) {
            return
        }
        eids |> push(eid)
        resolved |> push(refs)
    }
    // The pointers are written after the query: a component add moves the entity to another
    // archetype, which a live query scope refuses.
    for (eid, refs in eids, resolved) {
        // After a reimport the resource is invalidated: RequestLoad builds it again under
        // the same id. While it is not ready the old pointer keeps drawing; retry next frame.
        var mesh_ptr = MeshPointer(refs)
        if (mesh_ptr == null) {
            RequestLoadMesh(refs.mesh)
            g_reapply_pending = true
            continue
        }
        var material_ptr = MaterialPointer(refs)
        if (refs.material != 0ul && material_ptr == null) {
            RequestLoadMaterial(refs.material)
            g_reapply_pending = true
            continue
        }
        WriteRefs(eid, refs)
    }
    g_last_model_eid = 0ul
}

//! true while ReapplyPointers is waiting for a resource to reload after a reimport.
def public HasPendingReapply() : bool {
    return g_reapply_pending
}

//! Writes the resolved pointers into an existing entity. Used by the editor after the model
//! component changed; `Scene::Load`/`Prefab::Spawn` write them right after the entities exist.
def public ApplyToEntity(target_eid : EntityId; verbose : bool = true) : bool {
    var model : ModelRender = ModelRender()
    if (!EcsTryGet(target_eid, type<ModelRender>, model)) {
        return false
    }

    let refs = Resolve(model.mesh, model.material)
    if (!Reserve(refs)) {
        if (verbose) {
            LogError("model entity {Ecs::EcsRaw(target_eid):d}: mesh {refs.mesh:d} / material {refs.material:d} is not ready or the material path is unknown")
        }
        return false
    }

    // The editor calls this every frame for the selected entity, so an unchanged model must
    // neither rewrite the row nor repeat the load requests (each request increments the
    // reference count). The pair last applied is what "unchanged" means.
    let raw = Ecs::EcsRaw(target_eid)
    if (raw == g_last_model_eid && refs.mesh == g_last_model_mesh &&
        refs.material == g_last_model_material) {
        return true
    }

    WriteRefs(target_eid, refs)
    g_last_model_eid = raw
    g_last_model_mesh = refs.mesh
    g_last_model_material = refs.material
    return true
}

//! The text layer learns the resources a scene or prefab names without spawning it: the
//! loader requests exactly these ids before anything is created.
[init]
def RegisterModelTextDeps() {
    EcsIO::RegisterComponentDeps(Ecs::ecs_hash(type<ModelRender>),
        @(var cfg : ConfigFormat::StructField?; var deps : EcsIO::EcsTemplateDeps) : void {
            if (cfg == null) {
                return
            }
            var model : ModelRender = ModelRender()
            EcsIO::ReadInto(cfg, model)
            if (model.mesh != 0ul && !deps.meshes.contains(model.mesh)) {
                deps.meshes |> push(model.mesh)
            }
            if (model.material != 0ul && !deps.materials.contains(model.material)) {
                deps.materials |> push(model.material)
            }
        })
}

//! Drops the resolved pointers of every entity. A restored snapshot carries raw pointer
//! bytes of the previous generation's resources, so they are cleared before `ReapplyPointers`
//! resolves them again.
def public ClearRefs() {
    var eids : array<EntityId>
    query() $(eid : EntityId; model : ModelRender) {
        eids |> push(eid)
    }
    for (eid in eids) {
        EcsSet(eid, MeshRef())
        EcsSet(eid, MaterialRef())
    }
}
