options gen2
options relaxed_assign = false

module Loader shared public

//! Asynchronous content loader.
//!
//! The caller builds a `LoaderRequest` naming **bundles** (`hud`, `level1`, ...), starts
//! `Loader::Load(request, @@OnLoaded)` as a task and reads `GetProgress(phase)` while it
//! runs. Mounting a bundle makes its catalog visible; the loader then parses every document
//! the visible catalog lists, collects mesh/material/prefab dependencies and waits for the
//! resources.
//!
//! The request has no paths: a bundle is named, a document is a uid the catalog produced. The
//! only path-addressed entry is `AddDocument`, which the editor fills after it resolves a file
//! dialog path; the game never calls it, because the game has no loose documents.
//!
//! Every document kind is served by `tryengine/content/AssetCache`; the kind modules own their public
//! `Request`/`Advance`/`Cancel`, and this module names them explicitly. There is no registry
//! of kinds and no string dispatch: a new document kind is a compile error until it is named
//! here.
//!
//! A job carries the phase it belongs to from the moment it is queued, so `LoadPhase` is
//! output for the loading screen, not a state machine over kind names: progress and
//! `CurrentItem` read the queue.
//!
//! It never applies a scene and never switches what the player sees: scene entry is
//! `Scene::Load` and belongs to the callback.
//!
//! `Load` owns the request lifetime: it invokes the callback once on `Ready` and then
//! releases its references. On failure the phase stays `Failed`, `Error()` is available
//! and the callback is not called.

require daslib/async_boost
require strings
require tryengine/content/AssetCache
require tryengine/content/Assets
require tryengine/content/Catalog
require tryengine/content/Content
require tryengine/core/Log
require tryengine/world/Prefab
require tryengine/core/Profiling
require tryengine/world/Scene
require tryResources

enum public LoadPhase {
    Idle
    Bundles
    Scenes
    Prefabs
    Resources
    Ready
    Failed
}

//! Called once when every requested document and resource is ready. The catalog is already
//! visible and the cache is warm, so `Scene::Load`/`Prefab::Spawn`/`Catalog::Texture` are
//! synchronous hits inside it. No alias table is handed out: names live in the catalog.
typedef public LoaderCallback = function<() : void>

// One already-addressed resource (mesh/material/texture/font). Content dependencies are
// collected automatically; this is for engine-owned ids that no document names, such as the
// fixed UI material.
struct public LoaderResourceRequest {
    kind : string
    id : uint64
}

// One already-addressed document. The editor resolves a file path to its uid first; the game
// lets a bundle fill the queue from its catalog.
struct public LoaderDocumentRequest {
    kind : string
    id : uint64
}

// Builder. The request is consumed by `Loader::Load`.
struct public LoaderRequest {
    bundles : array<string>
    documents : array<LoaderDocumentRequest>
    resources : array<LoaderResourceRequest>

    def static AddBundle(var self : LoaderRequest; name : string) {
        self.bundles |> push(name)
    }

    //! Editor form: a scene/prefab file that was resolved to its uid before the request.
    //! The game never calls this; a bundled document comes from the catalog.
    def static AddDocument(var self : LoaderRequest; kind : string; id : uint64) {
        self.documents |> push(LoaderDocumentRequest(kind = kind, id = id))
    }

    def static AddResource(var self : LoaderRequest; kind : string; id : uint64) {
        self.resources |> push(LoaderResourceRequest(kind = kind, id = id))
    }
}

enum private ResourceJobKind {
    Mesh
    Material
    Texture
    Font
}

//! One queued document. `phase` is fixed when the job is queued: the queue is the plan, so no
//! pass has to ask a kind what it is.
struct private AssetJob {
    phase : LoadPhase
    id    : uint64
    done  : bool
}

//! One mesh/material/texture/font the requested documents depend on.
struct private ResourceJob {
    kind : ResourceJobKind
    id : uint64
    //! Asset that named this resource (a document path), or "request"/"catalog". Diagnostics
    //! only.
    source : string
    held : bool
    done : bool
}

var private g_active = false
var private g_phase = LoadPhase.Idle
// Incremented whenever a request starts or is released. A running `Load` task carries
// its own value, so an aborted request cannot advance the next one.
var private g_generation : uint64 = 0ul
var private g_asset_jobs : array<AssetJob>
var private g_resource_jobs : array<ResourceJob>
var private g_error = ""
var private g_on_loaded : LoaderCallback = @@LoaderNoop
var private g_notified = false

def private LoaderNoop() {
}

def private HasJobs(phase : LoadPhase) : bool {
    for (job in g_asset_jobs) {
        if (job.phase == phase) {
            return true
        }
    }
    return false
}

def private AllJobsDone(phase : LoadPhase) : bool {
    for (job in g_asset_jobs) {
        if (job.phase == phase && !job.done) {
            return false
        }
    }
    return true
}

//! Items done and total for one phase. A phase that has not started yet returns
//! `float2(0, total)` as soon as its items are known; a phase with no items, and
//! `Idle`/`Failed`, returns `float2(0, 0)`. Mounting is synchronous and happens before the
//! first phase, so `Bundles` reports no items.
def public GetProgress(phase : LoadPhase) : float2 {
    var done = 0
    var total = 0

    for (job in g_asset_jobs) {
        if (job.phase != phase) {
            continue
        }
        total++
        if (job.done) {
            done++
        }
    }

    if (phase == LoadPhase.Resources) {
        total = length(g_resource_jobs)
        for (job in g_resource_jobs) {
            if (job.done) {
                done++
            }
        }
    }

    return float2(float(done), float(total))
}

def public PhaseName(phase : LoadPhase) : string {
    if (phase == LoadPhase.Bundles) {
        return "Bundles"
    }
    if (phase == LoadPhase.Scenes) {
        return "Scenes"
    }
    if (phase == LoadPhase.Prefabs) {
        return "Prefabs"
    }
    if (phase == LoadPhase.Resources) {
        return "Resources"
    }
    if (phase == LoadPhase.Ready) {
        return "Ready"
    }
    if (phase == LoadPhase.Failed) {
        return "Failed"
    }
    return "Idle"
}

//! Authored path of the document the request is working on, or "" when every document is
//! ready. A loading screen shows `PhaseName(Phase())`, `GetProgress(Phase())` and this.
def public CurrentItem() : string {
    for (job in g_asset_jobs) {
        if (!job.done) {
            return Assets::PathOf(job.id)
        }
    }
    return ""
}

// Scenes wait for no documents, prefabs depend on scenes only through the queue, and resources
// wait for every document. `NextPhase` returns the first phase that has work left, and
// `Resources` when there is none.
def private NextPhase(phase : LoadPhase) : LoadPhase {
    if ((phase == LoadPhase.Idle || phase == LoadPhase.Bundles) && HasJobs(LoadPhase.Scenes)) {
        return LoadPhase.Scenes
    }
    if ((phase == LoadPhase.Idle || phase == LoadPhase.Bundles || phase == LoadPhase.Scenes) &&
        HasJobs(LoadPhase.Prefabs)) {
        return LoadPhase.Prefabs
    }
    return LoadPhase.Resources
}

// ---------------------------------------------------------------------------
// Document jobs
// ---------------------------------------------------------------------------

//! Queues one document by uid in its phase. A record that already exists (loading, ready or
//! failed) is not requested again, so a repeated load of unchanged content does no I/O.
def private QueueDocument(phase : LoadPhase; id : uint64) : bool {
    if (id == 0ul || !Assets::Known(id)) {
        return false
    }

    for (job in g_asset_jobs) {
        if (job.phase == phase && job.id == id) {
            return true
        }
    }

    var requested = false
    if (phase == LoadPhase.Scenes) {
        requested = Scene::Request(id)
    } elif (phase == LoadPhase.Prefabs) {
        requested = Prefab::Request(id)
    } else {
        LogError("loader phase '{PhaseName(phase)}' is not a document phase")
        return false
    }
    if (!requested) {
        return false
    }

    g_asset_jobs |> push(AssetJob(phase = phase, id = id))
    return true
}

//! Mounts a bundle and queues everything its visible catalog lists. Mounting is a C++ table
//! merge (no I/O): the pak was opened when the process started, so this is the synchronous
//! half of "load a bundle". False means the bundle is not built into the mounted set.
def private QueueBundle(name : string) : bool {
    if (!Catalog::MountBundle(name)) {
        LogError("bundle '{name}' is not built into the mounted set")
        return false
    }

    let count = Catalog::Count()
    for (index in range(count)) {
        let kind = Catalog::KindAt(index)
        let id = Catalog::IdAt(index)
        if (id == 0ul) {
            continue
        }
        if (kind == "scene") {
            if (!QueueDocument(LoadPhase.Scenes, id)) {
                LogError("scene '{Catalog::KeyAt(index)}' is not readable")
                return false
            }
        } elif (kind == "prefab") {
            if (!QueueDocument(LoadPhase.Prefabs, id)) {
                LogError("prefab '{Catalog::KeyAt(index)}' is not readable")
                return false
            }
        } elif (kind == "texture") {
            AddResourceJob(ResourceJobKind.Texture, id, "catalog")
        } elif (kind == "font") {
            AddResourceJob(ResourceJobKind.Font, id, "catalog")
        } elif (kind == "material") {
            AddResourceJob(ResourceJobKind.Material, id, "catalog")
        } elif (kind == "mesh") {
            AddResourceJob(ResourceJobKind.Mesh, id, "catalog")
        }
    }
    return true
}

def private AdvanceDocument(job : AssetJob) : AssetCache::AssetState {
    if (job.phase == LoadPhase.Scenes) {
        return Scene::Advance(job.id)
    }
    if (job.phase == LoadPhase.Prefabs) {
        return Prefab::Advance(job.id)
    }
    return AssetCache::AssetState.Failed
}

def private CancelDocument(job : AssetJob) {
    if (job.phase == LoadPhase.Scenes) {
        Scene::Cancel(job.id)
    } elif (job.phase == LoadPhase.Prefabs) {
        Prefab::Cancel(job.id)
    }
}

// Polls one phase: advances its records, adds dependencies of ready documents and queues the
// prefab documents a document instantiates. Kind-specific validation and error printing live
// in the kind's compile function.
def private ProcessJobs(phase : LoadPhase) {
    let count = length(g_asset_jobs)
    for (index in range(count)) {
        let job = g_asset_jobs[index]
        if (job.phase != phase || job.done) {
            continue
        }

        let state = AdvanceDocument(job)
        if (state == AssetCache::AssetState.Failed) {
            Fail("'{Assets::PathOf(job.id)}' failed to load")
            return
        }
        if (state == AssetCache::AssetState.Loading) {
            continue
        }

        let path = Assets::PathOf(job.id)
        let deps <- AssetCache::Dependencies(job.id)
        AddDependencies(deps, path)

        // Scenes and prefabs may instantiate other prefab documents by uid. The build
        // guarantees the document is in this bundle or an ancestor, so the id is already
        // registered; the queue dedups by uid.
        for (prefab_id in deps.prefabs) {
            if (prefab_id == 0ul) {
                continue
            }
            if (!Assets::Known(prefab_id)) {
                Fail("'{path}': prefab {prefab_id:d} is not in the loaded bundles")
                return
            }
            if (!QueueDocument(LoadPhase.Prefabs, prefab_id)) {
                Fail("'{path}': prefab '{Assets::PathOf(prefab_id)}' was not found")
                return
            }
        }

        g_asset_jobs[index].done = true
    }
}

def private NotifyReady() {
    if (g_notified) {
        return
    }
    g_notified = true
    invoke(g_on_loaded)
}

// ---------------------------------------------------------------------------
// Resource jobs
// ---------------------------------------------------------------------------
// Four resource kinds, four operations each. The loader owns the whole table so "where is a
// texture requested" is one place; a new kind is a compile error until every operation
// handles it.

def private RequestResource(kind : ResourceJobKind; id : uint64) {
    if (kind == ResourceJobKind.Mesh) {
        RequestLoadMesh(id)
    } elif (kind == ResourceJobKind.Material) {
        RequestLoadMaterial(id)
    } elif (kind == ResourceJobKind.Texture) {
        RequestLoadTexture(id)
    } else {
        RequestLoadFont(id)
    }
}

def private ReleaseResource(kind : ResourceJobKind; id : uint64) {
    if (kind == ResourceJobKind.Mesh) {
        ReleaseMeshResource(id)
    } elif (kind == ResourceJobKind.Material) {
        ReleaseMaterialResource(id)
    } elif (kind == ResourceJobKind.Texture) {
        ReleaseTextureResource(id)
    } else {
        ReleaseFontResource(id)
    }
}

def private ResourceReady(kind : ResourceJobKind; id : uint64) : bool {
    if (kind == ResourceJobKind.Mesh) {
        return ResourceIsReadyMesh(id)
    }
    if (kind == ResourceJobKind.Material) {
        return ResourceIsReadyMaterial(id)
    }
    if (kind == ResourceJobKind.Texture) {
        return ResourceIsReadyTexture(id)
    }
    return ResourceIsReadyFont(id)
}

def private ResourceFailed(kind : ResourceJobKind; id : uint64) : bool {
    if (kind == ResourceJobKind.Mesh) {
        return ResourceIsFailedMesh(id)
    }
    if (kind == ResourceJobKind.Material) {
        return ResourceIsFailedMaterial(id)
    }
    if (kind == ResourceJobKind.Texture) {
        return ResourceIsFailedTexture(id)
    }
    return ResourceIsFailedFont(id)
}

//! Default material baked into a mesh artifact, 0 for every other kind. A mesh default is
//! known only once the mesh is loaded, so the queue grows while the phase is checked.
def private ResourceDefaultMaterial(kind : ResourceJobKind; id : uint64) : uint64 {
    if (kind != ResourceJobKind.Mesh) {
        return 0ul
    }
    return MeshDefaultMaterial(id)
}

def private AddResourceJob(kind : ResourceJobKind; id : uint64; source : string = "") {
    if (id == 0ul) {
        return
    }
    for (index in range(length(g_resource_jobs))) {
        if (g_resource_jobs[index].kind == kind && g_resource_jobs[index].id == id) {
            if (empty(g_resource_jobs[index].source) && !empty(source)) {
                g_resource_jobs[index].source = source
            }
            return
        }
    }
    g_resource_jobs |> push(ResourceJob(kind = kind, id = id, source = source))
}

def private AddDependencies(deps : Dependencies; source : string) {
    for (mesh in deps.meshes) {
        AddResourceJob(ResourceJobKind.Mesh, mesh, source)
    }
    for (material in deps.materials) {
        AddResourceJob(ResourceJobKind.Material, material, source)
    }
    for (texture in deps.textures) {
        AddResourceJob(ResourceJobKind.Texture, texture, source)
    }
    for (font in deps.fonts) {
        AddResourceJob(ResourceJobKind.Font, font, source)
    }
}

def private RequestResources() {
    for (index in range(length(g_resource_jobs))) {
        if (g_resource_jobs[index].held) {
            continue
        }
        RequestResource(g_resource_jobs[index].kind, g_resource_jobs[index].id)
        g_resource_jobs[index].held = true
    }
}

def private ReleaseAll() {
    for (index in range(length(g_asset_jobs))) {
        if (g_asset_jobs[index].done) {
            continue
        }
        CancelDocument(g_asset_jobs[index])
    }
    for (index in range(length(g_resource_jobs))) {
        if (!g_resource_jobs[index].held) {
            continue
        }
        ReleaseResource(g_resource_jobs[index].kind, g_resource_jobs[index].id)
        g_resource_jobs[index].held = false
    }
}

def private ResetState() {
    g_active = false
    g_phase = LoadPhase.Idle
    g_generation++
    g_error = ""
    g_on_loaded = @@LoaderNoop
    g_notified = false
    clear(g_asset_jobs)
    clear(g_resource_jobs)
}

// ---------------------------------------------------------------------------
// Request
// ---------------------------------------------------------------------------

// Starts a request and records its callback. The loader must be idle. Bundles are mounted
// immediately (a synchronous catalog merge), and every visible entry is queued; a record that
// is already cached needs no read at all.
def private Begin(var request : LoaderRequest; on_loaded : LoaderCallback) : bool {
    if (g_active) {
        LogError("loader: a request is already active; call Abort first")
        return false
    }

    ResetState()
    g_active = true
    g_on_loaded = on_loaded

    for (bundle_name in request.bundles) {
        if (!QueueBundle(bundle_name)) {
            Fail("bundle '{bundle_name}' is not built; check game/bundles")
            return false
        }
    }

    for (document in request.documents) {
        var phase = LoadPhase.Scenes
        if (document.kind == "prefab") {
            phase = LoadPhase.Prefabs
        } elif (document.kind != "scene") {
            Fail("document of unknown kind '{document.kind}'")
            return false
        }
        if (!QueueDocument(phase, document.id)) {
            Fail("document '{document.kind}' {document.id:d} is not readable")
            return false
        }
    }

    for (resource in request.resources) {
        // Map the name inline: an enum passed as `var out` does not write back in this
        // daslang version (checked with a minimal probe), so a helper would leave the
        // default Mesh and request a material as a mesh.
        var kind = ResourceJobKind.Mesh
        if (resource.kind == "material") {
            kind = ResourceJobKind.Material
        } elif (resource.kind == "texture") {
            kind = ResourceJobKind.Texture
        } elif (resource.kind == "font") {
            kind = ResourceJobKind.Font
        } elif (resource.kind != "mesh") {
            Fail("resource of unknown kind '{resource.kind}'")
            return false
        }
        if (resource.id == 0ul) {
            Fail("resource of kind '{resource.kind}' has id 0")
            return false
        }
        AddResourceJob(kind, resource.id, "request")
    }

    g_phase = NextPhase(LoadPhase.Idle)
    return true
}

//! Starts one request and returns its task. Use it with `StartTask`:
//!
//!     var request <- LoaderRequest()
//!     request.AddBundle("game")
//!     StartTask(Loader::Load(request, @@OnLoaded))
//!
//! `on_loaded` runs once when every requested document and resource is ready; `Scene::Load`
//! and `Prefab::Spawn` are synchronous cache hits there. After the callback returns, the
//! loader releases its references. On failure the callback is not called and the phase
//! stays `Failed` for `IsFailed()`/`Error()`.
def public Load(var request : LoaderRequest; on_loaded : LoaderCallback) : auto {
    if (!Begin(request, on_loaded)) {
        return <- NoopTask()
    }
    let generation = g_generation
    return <- LoadTask(generation)
}

//! Same request without a callback: the caller awaits the task and then reads the cache
//! itself (`Scene::Load`, `Prefab::Spawn`). This is the editor's on-demand form — opening a
//! file or previewing a build — where the read is what was asked for, and the apply that
//! follows is synchronous.
def public Load(var request : LoaderRequest) : auto {
    return <- Load(request, @@LoaderNoop)
}

[async]
def private NoopTask() : void {
}

// The task carries the generation of the request it started. `Abort` and `Finish` bump
// the loader generation, so a task that was queued before a Stop or a new request exits
// without touching the next session.
[async]
def private LoadTask(generation : uint64) : void {
    while (g_generation == generation && g_active && g_phase != LoadPhase.Ready && g_phase != LoadPhase.Failed) {
        Advance()
        if (g_phase == LoadPhase.Ready || g_phase == LoadPhase.Failed) {
            break
        }
        await_next_frame()
    }
    if (g_generation == generation && g_phase == LoadPhase.Ready) {
        Finish()
    }
}

// One frame of loading. Document polling, dependency collection and resource polling all
// happen here. Does nothing after Ready/Failed.
[profile]
def private Advance() {
    if (!g_active || g_phase == LoadPhase.Ready || g_phase == LoadPhase.Failed) {
        return
    }

    if (g_phase == LoadPhase.Scenes) {
        ProcessJobs(LoadPhase.Scenes)
        if (g_phase == LoadPhase.Failed) {
            return
        }
        if (AllJobsDone(LoadPhase.Scenes)) {
            g_phase = NextPhase(g_phase)
        }
    }

    if (g_phase == LoadPhase.Prefabs) {
        ProcessJobs(LoadPhase.Prefabs)
        if (g_phase == LoadPhase.Failed) {
            return
        }
        if (AllJobsDone(LoadPhase.Prefabs)) {
            g_phase = NextPhase(g_phase)
        }
    }

    if (g_phase == LoadPhase.Resources) {
        RequestResources()

        var complete = true
        for (index in range(length(g_resource_jobs))) {
            if (g_resource_jobs[index].done) {
                continue
            }
            let id = g_resource_jobs[index].id
            let kind = g_resource_jobs[index].kind
            let source = g_resource_jobs[index].source
            if (ResourceFailed(kind, id)) {
                Fail("{ResourceKindName(kind)} {id} (from {source}) failed to load")
                return
            }
            if (!ResourceReady(kind, id)) {
                complete = false
                continue
            }

            g_resource_jobs[index].done = true
            // Материал по умолчанию лежит в артефакте меша, поэтому он известен только
            // теперь: очередь ресурсов пополняется по ходу проверки, и загрузка не
            // считается законченной, пока он не готов.
            let default_material = ResourceDefaultMaterial(kind, id)
            if (default_material != 0ul) {
                AddResourceJob(ResourceJobKind.Material, default_material, "mesh {id}")
                complete = false
            }
        }

        if (complete) {
            g_phase = LoadPhase.Ready
        }
    }

    if (g_phase == LoadPhase.Ready) {
        NotifyReady()
    }
}

def private ResourceKindName(kind : ResourceJobKind) : string {
    if (kind == ResourceJobKind.Mesh) {
        return "mesh"
    }
    if (kind == ResourceJobKind.Material) {
        return "material"
    }
    if (kind == ResourceJobKind.Texture) {
        return "texture"
    }
    return "font"
}

// Releases the loader's references after the callback. Text requests are one-shot and are
// already gone; ready values stay in `AssetCache`, so a later `Scene::Load` /
// `Prefab::Spawn` still works.
def private Finish() {
    if (!g_active) {
        return
    }
    ReleaseAll()
    ResetState()
}

//! Cancels the request. Documents that already became ready stay in `AssetCache`; pending
//! text reads are cancelled. Also invalidates a task that was started but has not run yet.
def public Abort() {
    if (g_active) {
        ReleaseAll()
    }
    ResetState()
}

// Marks the request failed and releases its references. The phase stays `Failed` so the
// caller can read `Error`; `Finish`/`Abort` clear it.
def private Fail(reason : string) {
    if (!g_active) {
        return
    }
    g_phase = LoadPhase.Failed
    g_error = reason
    ReleaseAll()
    LogError("loader: {reason}")
}

def public IsActive() : bool {
    return g_active
}

def public IsReady() : bool {
    return g_active && g_phase == LoadPhase.Ready
}

def public IsFailed() : bool {
    return g_active && g_phase == LoadPhase.Failed
}

def public Phase() : LoadPhase {
    return g_phase
}

def public Error() : string {
    return g_error
}
