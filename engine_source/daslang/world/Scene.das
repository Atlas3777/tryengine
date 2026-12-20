options gen2
options relaxed_assign = false

module Scene shared public

//! Scene document: application, saving and the active-scene resource set.
//!
//! A scene *is* an `Ecs::EcsTemplate`: the typed text (`tryengine/ecs/EcsIO`) is read once into a
//! spawn plan, and applying the scene spawns that plan. Nothing here parses text, and
//! `Scene::Load` neither reads the disk nor waits.
//!
//! The hierarchy in the file is `parent` (a node index); in the world it is the built-in
//! `ChildOf` relationship, so a scene has as many roots as it wants and a root is simply a
//! node with `parent = -1`.

require tryengine/content/AssetCache
require tryengine/content/Assets
require tryengine/content/Catalog
require tryengine/content/Content
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/content/FileReader
require tryengine/core/Log
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/render/Model
require tryengine/core/Profiling
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryResources

require daslib/async_boost
require daslib/linq

struct Scene {
    requireMeshs : array<uint64>
    requireMaterials : array<uint64>
}

// Editor play mode snapshots the scene description together with the entity world: the
// world snapshot restores the entities, and this restores the resource references the
// entities render through. The game never captures or applies it.
struct public SceneState {
    name : string
    path : string
    requireMeshs : array<uint64>
    requireMaterials : array<uint64>
}

struct LoadedSceneContext {
    scene_name : string // derived from the file name
    scene_path : string
}

// The active scene is the resource set the world renders through: the open document and the
// refcounted mesh/material ids. `@live` carries both across a reload without re-holding
// anything — the old generation's holds were never released, so the counts stay correct.
var @live scene_context : LoadedSceneContext
var @live active_scene : Scene

// Scene lifecycle event. The editor subscribes to spawn its camera after every load;
// the game has no listener and therefore no editor camera. `empty` marks the initial
// untitled scene that has no file yet.
typedef SceneLoadedListener = function<(name : string; path : string; empty : bool) : void>

typedef SceneUnloadedListener = function<() : void>

//! Decides whether a root belongs to the saved scene document. The editor keeps its viewport
//! camera out through this filter, so the scene layer stays unaware of editor-only entities;
//! the game registers no filter.
typedef SceneRootFilter = function<(eid : EntityId) : bool>

var private g_scene_loaded_listeners : array<SceneLoadedListener>
var private g_scene_unloaded_listeners : array<SceneUnloadedListener>
var private g_scene_root_filters : array<SceneRootFilter>

def public RegisterSceneLoadedListener(listener : SceneLoadedListener) {
    g_scene_loaded_listeners |> push(listener)
}

def public RegisterSceneUnloadedListener(listener : SceneUnloadedListener) {
    g_scene_unloaded_listeners |> push(listener)
}

def public RegisterSceneRootFilter(filter : SceneRootFilter) {
    g_scene_root_filters |> push(filter)
}

def private NotifySceneLoaded(name, path : string; empty : bool) {
    for (listener in g_scene_loaded_listeners) {
        invoke(listener, name, path, empty)
    }
}

def private NotifySceneUnloaded() {
    for (listener in g_scene_unloaded_listeners) {
        invoke(listener)
    }
}

// Scenes live in content, so a bare path is relative to `content/`. The extension is
// always explicit and is never appended here.
def private ScenePath(path : string) : string {
    return Content::ResolvePath(DocumentKind.Scene, path)
}

// ---------------------------------------------------------------------------
// Compilation: text -> ready-to-spawn template
// ---------------------------------------------------------------------------

//! Reads a scene text into its spawn plan and the resource ids it names. One place that
//! turns text into a template; the loader calls it once per file.
def public CompileScene(id : uint64; var text : string; var deps : Content::Dependencies) : Ecs::EcsTemplate? {
    var tpl <- EcsIO::ReadTemplateDeps(text, deps)
    let error = EcsIO::TakeReadError()
    if (!empty(error)) {
        LogError("scene {id:d}: {error}")
        return null
    }
    return new Ecs::EcsTemplate(nodes <- tpl.nodes, relations <- tpl.relations)
}

// ---------------------------------------------------------------------------
// AssetCache kind
// ---------------------------------------------------------------------------

var private g_values : table<uint64; Ecs::EcsTemplate?>

//! Starts loading one scene document by uid. False means the storage layer does not know the
//! id: the scene text is not in a loose file or a mounted pak.
def public Request(id : uint64) : bool {
    return AssetCache::Request("scene", id)
}

//! One step of the scene state machine: reads the text once and compiles the spawn plan.
def public Advance(id : uint64) : AssetCache::AssetState {
    return AssetCache::AdvanceText(g_values, id, @@CompileScene)
}

//! Reading the scene's own table is a plain non-generic access; the generic cache only writes
//! values, so the returned set keeps its non-const type.
def public CachedTemplate(id : uint64) : Ecs::EcsTemplate? {
    if (AssetCache::State(id) != AssetCache::AssetState.Ready) {
        return null
    }
    return g_values[id]
}

//! Abandons a scene that is still loading; a compiled scene stays cached.
def public Cancel(id : uint64) {
    AssetCache::Cancel(g_values, id)
}

//! Drops the compiled scene so the next load re-reads and re-validates the file. An editor
//! action that may have changed the document on disk calls this before it starts a request:
//! the loader trusts the cache and would otherwise apply the previous version.
def public Invalidate(id : uint64) {
    AssetCache::Invalidate(g_values, id)
}

//! Editor form of `Invalidate`: a file the editor is about to re-read is named by path.
def public InvalidatePath(path : string) {
    Invalidate(Assets::IdOf(ScenePath(path)))
}

//! Drops every compiled scene, ready or failed.
def public Clear() {
    AssetCache::Clear(g_values, "scene")
}

// ---------------------------------------------------------------------------
// Active scene
// ---------------------------------------------------------------------------

//! The editor's first load: there is no file yet, but it is still a scene load.
def public LoadEmptyScene() {
    Create("")
}

//! Creates an empty scene at `path` ("" for an untitled scene) and announces it.
def public Create(path : string) {
    UnloadActiveScene()
    scene_context.scene_path = ScenePath(path)
    scene_context.scene_name = Content::Stem(scene_context.scene_path)
    NotifySceneLoaded(scene_context.scene_name, scene_context.scene_path, true)
}

//! Clears the active scene and releases the resources it held.
def public UnloadActiveScene() {
    NotifySceneUnloaded()
    ReleaseActiveSceneResources()
    active_scene.requireMeshs |> clear()
    active_scene.requireMaterials |> clear()
    active_scene <- Scene()
    Ecs::ecs_reset()
}

def private ReleaseActiveSceneResources() {
    for (mat in active_scene.requireMaterials) {
        ReleaseMaterialResource(mat)
    }
    for (mesh in active_scene.requireMeshs) {
        ReleaseMeshResource(mesh)
    }
}

//! Updates the open-scene context without touching the world (Save As / Save path).
def public SetScenePath(path : string) {
    scene_context.scene_path = ScenePath(path)
    scene_context.scene_name = Content::Stem(scene_context.scene_path)
}

def public GetScenePath() : string {
    return scene_context.scene_path
}

//! Stem of the open scene, empty for the untitled scene the editor starts with.
def public GetSceneName() : string {
    return scene_context.scene_name
}

//! Editor play mode: the scene the editor had open before GameStart. `ApplyState` puts
//! it back and re-requests its resources; the caller restores the world separately.
def public CaptureState() : SceneState {
    var state : SceneState
    state.name = scene_context.scene_name
    state.path = scene_context.scene_path
    clone(state.requireMeshs, active_scene.requireMeshs)
    clone(state.requireMaterials, active_scene.requireMaterials)
    return <- state
}

//! Releases the resources of the scene that is active now (the play scene), installs
//! the captured editor scene, and requests its resources again. Does not touch the world:
//! the caller loads the world snapshot after this.
def public ApplyState(var state : SceneState) {
    ReleaseActiveSceneResources()

    clone(active_scene.requireMeshs, state.requireMeshs)
    clone(active_scene.requireMaterials, state.requireMaterials)
    scene_context.scene_name = state.name
    scene_context.scene_path = state.path

    for (mesh in active_scene.requireMeshs) {
        if (!HoldMeshResource(mesh)) {
            LogError("scene mesh {mesh:d} is not resident while restoring the editor scene")
        }
    }
    for (mat in active_scene.requireMaterials) {
        if (!HoldMaterialResource(mat)) {
            LogError("scene material {mat:d} is not resident while restoring the editor scene")
        }
    }
}

//! Synchronous scene apply by catalog key (`scenes/main.scene` or `level1::scenes/main.scene`).
//! It never reads the disk and never waits: the loader must have parsed the document first.
def public Load(ref : string) : bool {
    let id = Catalog::Scene(ref)
    if (id == 0ul) {
        return false
    }
    return LoadById(id)
}

//! Editor form: a scene file named by path, resolved to its uid first.
def public LoadPath(path : string) : bool {
    let resolved = ScenePath(path)
    let id = Assets::IdOf(resolved)
    if (id == 0ul) {
        LogError("scene '{resolved}' is not a registered asset")
        return false
    }
    return LoadById(id)
}

//! Applies a compiled scene by uid. The loader's callback uses this form: it already knows
//! which document it parsed, and a catalog key is only one way to name it.
def public LoadById(id : uint64) : bool {
    var compiled = CachedTemplate(id)
    if (compiled == null) {
        LogError("scene {id:d} was not preloaded; load its bundle first")
        return false
    }

    if (!ApplyTemplate(compiled, id)) {
        return false
    }

    // A loaded scene is live, not half-loaded: its scripts start here, inside the scene
    // boundary, before anyone gets a chance to run a frame over entities that are attached
    // but not started. The caller does not dispatch; loading a document is the dispatch.
    Ecs::DispatchScripts()
    NotifySceneLoaded(scene_context.scene_name, scene_context.scene_path, false)
    return true
}

//! Applies a scene from text that is already in memory. The editor's Play Current Scene
//! uses it for the live world: no file is read, no file is written, and unsaved edits are
//! part of the scene that starts. Like a document load it starts the scene's scripts and
//! announces the load before returning.
def public LoadText(text : string; name : string; path : string) : bool {
    var scene_text = text
    var deps : Content::Dependencies
    var compiled <- CompileScene(0ul, scene_text, deps)
    if (!ApplyTemplateWithDeps(compiled, deps, name, path)) {
        return false
    }

    Ecs::DispatchScripts()
    NotifySceneLoaded(scene_context.scene_name, scene_context.scene_path, false)
    return true
}

//! Swaps the world for a compiled scene: validates that every resource it names is resident,
//! installs the resource set and spawns the plan. Everything is checked before the world is
//! touched, so a cold cache is one clear error instead of a half-applied scene.
def private ApplyTemplate(var compiled : Ecs::EcsTemplate?; id : uint64) : bool {
    if (compiled == null) {
        return false
    }
    var deps <- AssetCache::Dependencies(id)
    let resolved = Assets::PathOf(id)
    return ApplyTemplateWithDeps(compiled, deps, Content::Stem(resolved), resolved)
}

def private ApplyTemplateWithDeps(var compiled : Ecs::EcsTemplate?; var deps : Content::Dependencies;
                                  name, path : string) : bool {
    if (compiled == null) {
        return false
    }

    for (mesh_id in deps.meshes) {
        if (!ResourceIsReadyMesh(mesh_id)) {
            LogError("scene mesh {mesh_id:d} is not loaded; preload the scene first")
            return false
        }
    }
    for (mat_id in deps.materials) {
        if (!ResourceIsReadyMaterial(mat_id)) {
            LogError("scene material {mat_id:d} is not loaded; preload the scene first")
            return false
        }
    }

    UnloadActiveScene()
    scene_context.scene_name = name
    scene_context.scene_path = path

    // The dependency set was collected while reading, so the active scene releases exactly
    // what it requested.
    active_scene.requireMeshs <- deps.meshes
    active_scene.requireMaterials <- deps.materials

    // Reference-only: the loader already brought every id. A hold that fails means the
    // resource was not preloaded; the frame path never starts a read.
    for (mesh_id in active_scene.requireMeshs) {
        if (!HoldMeshResource(mesh_id)) {
            LogError("scene mesh {mesh_id:d} is not resident; preload the scene first")
        }
    }
    for (mat_id in active_scene.requireMaterials) {
        if (!HoldMaterialResource(mat_id)) {
            LogError("scene material {mat_id:d} is not resident; preload the scene first")
        }
    }

    var ids <- Ecs::SpawnTemplate(unsafe(*compiled))
    ResolveModels(ids)
    // The editor loads a scene after EngineUpdate has already run this frame, so the first
    // world pass is here; otherwise children would show their local pose for one frame.
    UpdateWorldTransforms()

    LogInfo("scene '{scene_context.scene_path}': {length(ids)} entities, {length(active_scene.requireMeshs)} mesh(es), {length(active_scene.requireMaterials)} material(s)")
    return true
}

//! Writes the runtime mesh/material pointers of the fresh entities. The effective material of
//! a model without an override is the mesh artifact default, so the scene takes its own
//! reference on it as well and releases it on unload together with everything else.
def private ResolveModels(ids : array<EntityId>) {
    for (eid in ids) {
        var model : ModelRender = ModelRender()
        if (!EcsTryGet(eid, type<ModelRender>, model)) {
            continue
        }
        let refs = Model::Resolve(model.mesh, model.material)
        if (refs.mesh != 0ul && !Model::IsReady(refs)) {
            LogError("scene entity mesh {refs.mesh:d} is not resident; preload the scene first")
        }
        // A prefab instance brings entities the scene document does not name, so their
        // meshes and materials are not in the scene's own dependency set. Take the hold here
        // and let `UnloadActiveScene` release it with the rest of the active scene.
        if (refs.mesh != 0ul && !active_scene.requireMeshs.contains(refs.mesh)) {
            if (HoldMeshResource(refs.mesh)) {
                active_scene.requireMeshs |> push(refs.mesh)
            }
        }
        if (refs.material != 0ul && !active_scene.requireMaterials.contains(refs.material)) {
            if (HoldMaterialResource(refs.material)) {
                active_scene.requireMaterials |> push(refs.material)
            }
        }
        Model::WriteRefs(eid, refs)
    }
}

// ---------------------------------------------------------------------------
// Saving
// ---------------------------------------------------------------------------

[async]
def public SaveCurrentScene() : void {
    await(SaveSceneAsync(scene_context.scene_path))
}

//! Result of the last `SaveSceneAsync`: the editor clears its unsaved marker only after a
//! write that actually reached the file.
var private g_last_save_ok : bool = false

def public LastSaveSucceeded() : bool => g_last_save_ok

[async]
def public SaveSceneAsync(path : string) : void {
    g_last_save_ok = false
    let target = ScenePath(path)
    if (empty(target)) {
        LogError("scene has no path; use Save As first")
    } else {
        let config_text = SaveSceneText()
        let written : bool <- await(FileReader::WriteFile(target, config_text))
        if (!written) {
            LogError(LogCategory.FileSystem, "failed to write scene to '{target}'")
        } else {
            // A new scene must have its uid the moment its file exists: the editor registers
            // the path on save, exactly like a prefab does, and the sidecar is written here.
            let id = Assets::RegisterPath(target)
            if (id == 0ul) {
                LogError("scene '{target}' was written but is not registered")
            } else {
                AssetCache::Invalidate(g_values, id)
                g_last_save_ok = true
                LogInfo("scene saved to '{target}'")
            }
        }
    }
}

def private IsFilteredSceneRoot(eid : EntityId) : bool {
    for (filter in g_scene_root_filters) {
        if (!invoke(filter, eid)) {
            return true
        }
    }
    return false
}

//! Roots of the open scene in save order. Registered filters keep out editor-only roots; an
//! entity with no components at all (a freshly spawned empty one, or a runtime bridge holder)
//! is not content either.
def private SceneRoots() : array<EntityId> {
    var roots : array<EntityId>
    query() $(eid : EntityId) {
        if (ParentOf(eid) != ECS_NULL_ENTITY) {
            return
        }
        if (IsFilteredSceneRoot(eid)) {
            return
        }
        let ai = Ecs::ecs_entity_archetype(eid)
        if (ai < 0 || length(Ecs::ecs_archetype(ai).types) == 0) {
            return
        }
        roots |> push(eid)
    }
    return <- roots
}

//! Serialized text of the live world without changing the active resource set. Play Current
//! Scene uses this: the scene is not written to disk, and the editor's resource holds stay
//! intact until the play scene takes over.
def public CaptureSceneText() : string {
    return EcsIO::WriteTemplateRoots(SceneRoots(), EcsIO::EcsTemplateKind.Scene,
                                     Content::Stem(scene_context.scene_path))
}

//! Serialized text of the open scene. The writer walks the live world, so the result is the
//! same format `EcsIO::ReadTemplate` consumes.
def public SaveSceneText() : string {
    // The saved resource set is what the scene needs, not what the editor happens to hold.
    active_scene.requireMeshs |> clear()
    active_scene.requireMaterials |> clear()
    var material_refs : array<uint64>
    query() $(eid : EntityId; model : ModelRender) {
        if (model.mesh != 0ul && !active_scene.requireMeshs.contains(model.mesh)) {
            active_scene.requireMeshs |> push(model.mesh)
        }
        if (model.material != 0ul && !material_refs.contains(model.material)) {
            material_refs |> push(model.material)
        }
        let refs = Model::Resolve(model.mesh, model.material)
        if (refs.material != 0ul && !active_scene.requireMaterials.contains(refs.material)) {
            active_scene.requireMaterials |> push(refs.material)
        }
    }

    return CaptureSceneText()
}

struct SceneHeader {
    name : string
    path : string
    requireMeshs : array<uint64>
    requireMaterials : array<uint64>
}

//! Header of an already loaded scene: stem, path and the resource ids it needs. The caller
//! loads the scene first (a bundle request or `AddDocument`) and reads this from the cache; the
//! build preview requests every scene of a build once and then asks for their headers.
def public GetSceneHeader(path : string) : SceneHeader {
    let resolved = ScenePath(path)
    var header <- SceneHeader()
    header.name = Content::Stem(resolved)
    header.path = resolved

    let id = Assets::IdOf(resolved)
    let compiled = CachedTemplate(id)
    if (compiled == null) {
        LogError("scene '{resolved}' is not loaded; request it before reading its header")
        return <- header
    }

    var deps <- AssetCache::Dependencies(id)
    header.requireMeshs <- deps.meshes
    header.requireMaterials <- deps.materials
    return <- header
}
