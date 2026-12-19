options gen2
options relaxed_assign = false

module Loader shared public

//! Asynchronous content loader.
//!
//! The caller builds a `LoaderRequest` naming **bundles** (`hud`, `level1`, ...), starts
//! `Loader::Load(request, @@OnLoaded)` as a task and reads `GetProgress(phase)` while it
//! runs. Mounting a bundle makes its catalog visible; the loader then parses every document
//! the visible catalog lists, collects mesh/material/clip/prefab dependencies and waits for the
//! resources.
//!
//! The request has no paths: a bundle is named and a document is a uid. `AddDocument` is the
//! editor's form: it fills the uid after resolving a file-dialog path; the game never calls it,
//! because the game has no loose documents.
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
require tryengine/animation/Anim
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

// One already-addressed document. The editor resolves a file path to its uid first; the game
// lets a bundle fill the queue from its catalog.
struct public LoaderDocumentRequest {
    kind : Content::DocumentKind
    id : uint64
}

// Builder. The request is consumed by `Loader::Load`.
struct public LoaderRequest {
    bundles : array<string>
    documents : array<LoaderDocumentRequest>

    def static AddBundle(var self : LoaderRequest; name : string) {
        self.bundles |> push(name)
    }

    //! Editor form: a scene/prefab file that was resolved to its uid before the request.
    //! The game never calls this; a bundled document comes from the catalog.
    def static AddDocument(var self : LoaderRequest; kind : Content::DocumentKind; id : uint64) {
        self.documents |> push(LoaderDocumentRequest(kind = kind, id = id))
    }
}

//! Per-kind document operations. The operations are chosen once when the job is queued and
//! carried by the job, so advancing or cancelling never asks the kind again.
typedef private DocumentRequest = function<(id : uint64) : bool>
typedef private DocumentAdvance = function<(id : uint64) : AssetCache::AssetState>
typedef private DocumentCancel = function<(id : uint64) : void>

struct private DocumentOps {
    name    : string
    phase   : LoadPhase
    request : DocumentRequest
    advance : DocumentAdvance
    cancel  : DocumentCancel
}

let private DOC_SCENE = DocumentOps(name = "scene", phase = LoadPhase.Scenes,
    request = @@Scene::Request, advance = @@Scene::Advance, cancel = @@Scene::Cancel)
let private DOC_PREFAB = DocumentOps(name = "prefab", phase = LoadPhase.Prefabs,
    request = @@Prefab::Request, advance = @@Prefab::Advance, cancel = @@Prefab::Cancel)

def private DocumentOpsOf(kind : Content::DocumentKind) : DocumentOps {
    if (kind == Content::DocumentKind.Scene) {
        return DOC_SCENE
    }
    return DOC_PREFAB
}

enum private ResourceJobKind {
    Mesh
    Material
    Texture
    Font
    Heightmap
    Clip
}

//! One additional resource a loaded resource names. A mesh names the material baked into its
//! artifact; any other kind can name its own follow-up resources the same way.
struct private ResourceDep {
    kind : ResourceJobKind
    id   : uint64
}

typedef private ResourceRequest = lambda<(id : uint64) : void>
typedef private ResourceRelease = lambda<(id : uint64) : void>
typedef private ResourceBool = lambda<(id : uint64) : bool>
typedef private ResourceAfterReady = function<(id : uint64) : array<ResourceDep>>

struct private ResourceOps {
    name        : string
    request     : ResourceRequest
    release     : ResourceRelease
    ready       : ResourceBool
    failed      : ResourceBool
    after_ready : ResourceAfterReady
}

//! One queued document. `phase` and the operations are fixed when the job is queued: the queue
//! is the plan, so no pass has to ask a kind what it is.
struct private AssetJob {
    phase : LoadPhase
    kind  : Content::DocumentKind
    ops   : DocumentOps
    id    : uint64
    done  : bool
}

//! One mesh/material/texture/font/heightmap/clip the requested documents depend on.
struct private ResourceJob {
    kind : ResourceJobKind
    ops  : ResourceOps
    id   : uint64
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

//! Queues one document by uid. A record that already exists (loading, ready or failed) is not
//! requested again, so a repeated load of unchanged content does no I/O.
def private QueueDocument(kind : Content::DocumentKind; id : uint64) : bool {
    if (id == 0ul || !Assets::Known(id)) {
        return false
    }

    let ops = DocumentOpsOf(kind)
    for (job in g_asset_jobs) {
        if (job.kind == kind && job.id == id) {
            return true
        }
    }

    if (!ops.request(id)) {
        return false
    }

    g_asset_jobs |> push(AssetJob(phase = ops.phase, kind = kind, ops = ops, id = id))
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
            if (!QueueDocument(Content::DocumentKind.Scene, id)) {
                LogError("scene '{Catalog::KeyAt(index)}' is not readable")
                return false
            }
        } elif (kind == "prefab") {
            if (!QueueDocument(Content::DocumentKind.Prefab, id)) {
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

        let state = job.ops.advance(job.id)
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
            if (!QueueDocument(Content::DocumentKind.Prefab, prefab_id)) {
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
// Each kind names its operations once. The operations are chosen when the job is queued and
// carried by the job; nothing asks the kind again while the queue advances.

[unused_argument(id)]
def private NoResourceDeps(id : uint64) : array<ResourceDep> {
    return <- array<ResourceDep>()
}

//! The default material is baked into the mesh artifact, so it is known only once the mesh is
//! loaded. It is an ordinary follow-up dependency, not a special kind of resource.
def private MeshResourceDeps(id : uint64) : array<ResourceDep> {
    var deps : array<ResourceDep>
    let material = MeshDefaultMaterial(id)
    if (material != 0ul) {
        deps |> push(ResourceDep(kind = ResourceJobKind.Material, id = material))
    }
    return <- deps
}

let private OPS_MESH = ResourceOps(
    name = "mesh",
    request = @(id : uint64) => RequestLoadMesh(id),
    release = @(id : uint64) => ReleaseMeshResource(id),
    ready = @(id : uint64) => ResourceIsReadyMesh(id),
    failed = @(id : uint64) => ResourceIsFailedMesh(id),
    after_ready = @@MeshResourceDeps)
let private OPS_MATERIAL = ResourceOps(
    name = "material",
    request = @(id : uint64) => RequestLoadMaterial(id),
    release = @(id : uint64) => ReleaseMaterialResource(id),
    ready = @(id : uint64) => ResourceIsReadyMaterial(id),
    failed = @(id : uint64) => ResourceIsFailedMaterial(id),
    after_ready = @@NoResourceDeps)
let private OPS_TEXTURE = ResourceOps(
    name = "texture",
    request = @(id : uint64) => RequestLoadTexture(id),
    release = @(id : uint64) => ReleaseTextureResource(id),
    ready = @(id : uint64) => ResourceIsReadyTexture(id),
    failed = @(id : uint64) => ResourceIsFailedTexture(id),
    after_ready = @@NoResourceDeps)
let private OPS_FONT = ResourceOps(
    name = "font",
    request = @(id : uint64) => RequestLoadFont(id),
    release = @(id : uint64) => ReleaseFontResource(id),
    ready = @(id : uint64) => ResourceIsReadyFont(id),
    failed = @(id : uint64) => ResourceIsFailedFont(id),
    after_ready = @@NoResourceDeps)
let private OPS_HEIGHTMAP = ResourceOps(
    name = "heightmap",
    request = @(id : uint64) => RequestLoadHeightmap(id),
    release = @(id : uint64) => ReleaseHeightmapResource(id),
    ready = @(id : uint64) => ResourceIsReadyHeightmap(id),
    failed = @(id : uint64) => ResourceIsFailedHeightmap(id),
    after_ready = @@NoResourceDeps)

def private RequestClipResource(id : uint64) {
    Anim::RequestClips(id)
}

def private ReadyClipResource(id : uint64) : bool {
    return Anim::AdvanceClips(id) == AssetCache::AssetState.Ready
}

def private FailedClipResource(id : uint64) : bool {
    return AssetCache::State(id) == AssetCache::AssetState.Failed
}

let private OPS_CLIP = ResourceOps(
    name = "clip",
    request = @(id : uint64) => RequestClipResource(id),
    release = @(id : uint64) => Anim::CancelClips(id),
    ready = @(id : uint64) => ReadyClipResource(id),
    failed = @(id : uint64) => FailedClipResource(id),
    after_ready = @@NoResourceDeps)

def private ResourceOpsOf(kind : ResourceJobKind) : ResourceOps {
    if (kind == ResourceJobKind.Mesh) {
        return OPS_MESH
    }
    if (kind == ResourceJobKind.Material) {
        return OPS_MATERIAL
    }
    if (kind == ResourceJobKind.Texture) {
        return OPS_TEXTURE
    }
    if (kind == ResourceJobKind.Font) {
        return OPS_FONT
    }
    if (kind == ResourceJobKind.Heightmap) {
        return OPS_HEIGHTMAP
    }
    return OPS_CLIP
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
    g_resource_jobs |> push(ResourceJob(kind = kind, ops = ResourceOpsOf(kind), id = id, source = source))
}

def private AddDependencies(deps : Dependencies; source : string) {
    for (mesh in deps.meshes) {
        AddResourceJob(ResourceJobKind.Mesh, mesh, source)
    }
    for (material in deps.materials) {
        AddResourceJob(ResourceJobKind.Material, material, source)
    }
    for (heightmap in deps.heightmaps) {
        AddResourceJob(ResourceJobKind.Heightmap, heightmap, source)
    }
    for (clip in deps.clips) {
        AddResourceJob(ResourceJobKind.Clip, clip, source)
    }
}

def private RequestResources() {
    for (index in range(length(g_resource_jobs))) {
        if (g_resource_jobs[index].held) {
            continue
        }
        g_resource_jobs[index].ops.request(g_resource_jobs[index].id)
        g_resource_jobs[index].held = true
    }
}

def private ReleaseAll() {
    for (index in range(length(g_asset_jobs))) {
        if (g_asset_jobs[index].done) {
            continue
        }
        g_asset_jobs[index].ops.cancel(g_asset_jobs[index].id)
    }
    for (index in range(length(g_resource_jobs))) {
        if (!g_resource_jobs[index].held) {
            continue
        }
        g_resource_jobs[index].ops.release(g_resource_jobs[index].id)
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
        let ops = DocumentOpsOf(document.kind)
        if (!QueueDocument(document.kind, document.id)) {
            Fail("document '{ops.name}' {document.id:d} is not readable")
            return false
        }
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
            let ops = g_resource_jobs[index].ops
            if (ops.failed(id)) {
                Fail("{ops.name} {id} (from {g_resource_jobs[index].source}) failed to load")
                return
            }
            if (!ops.ready(id)) {
                complete = false
                continue
            }

            g_resource_jobs[index].done = true
            let extra <- ops.after_ready(id)
            for (dep in extra) {
                AddResourceJob(dep.kind, dep.id, "{ops.name} {id}")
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
