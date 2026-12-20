options gen2
options relaxed_assign = false

module Prefab shared public

//! Prefab cache, spawning and authoring.
//!
//! A prefab *is* an `Ecs::EcsTemplate`, the same spawn plan a scene compiles into: the typed
//! text (`tryengine/ecs/EcsIO`) is read once and every later spawn is a plan replay. There is no
//! separate prefab format and no second parser; the file stores `parent` indices and
//! components, and the world gets `ChildOf` links from them.
//!
//! Prefabs are addressed by a path relative to `content/` (`prefabl.prefab`,
//! `props/sword.prefab`), a `content/...` path, or a repo-relative/absolute `.prefab` path.
//! The extension is required: nothing is appended. Only `Loader::Load` reads a prefab; the
//! cache holds exactly the prefabs a `LoaderRequest` asked for, and `Spawn` is a synchronous
//! cache hit that returns the root `EntityId`.

require strings
require daslib/async_boost
require daslib/linq
require daslib/strings_boost
require tryengine/content/AssetCache
require tryengine/content/Assets
require tryengine/content/Catalog
require tryengine/content/Content
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require tryengine/content/FileReader
require tryengine/core/Log
require tryengine/render/Model
require tryengine/core/Profiling
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

typedef public PrefabTemplate = Ecs::EcsTemplate

// ---------------------------------------------------------------------------
// Compilation
// ---------------------------------------------------------------------------

//! Reads a prefab text into its spawn plan and the resource ids it names.
def public CompilePrefab(id : uint64; var text : string;
                         var deps : Content::Dependencies) : Ecs::EcsTemplate? {
    var tpl <- EcsIO::ReadTemplateDeps(text, deps)
    let error = EcsIO::TakeReadError()
    if (!empty(error)) {
        LogError("prefab {id:d}: {error}")
        return null
    }
    return new Ecs::EcsTemplate(nodes <- tpl.nodes, relations <- tpl.relations)
}

// ---------------------------------------------------------------------------
// AssetCache kind
// ---------------------------------------------------------------------------

var private g_values : table<uint64; PrefabTemplate?>

//! Document id an instance root came from. Runtime-only: the scene text carries the same id
//! as the node's `prefab` field, and capture reads this marker to write the reference back.
[Component(hidden, transient)]
struct PrefabInstance {
    prefab : uint64 = 0ul
}

//! Identity of an entity expanded from a prefab document: the document and the node path
//! from its root. Runtime-only; capture reads it to key descendant overrides, and a scene
//! still writes only the instance reference.
[Component(hidden, transient)]
struct PrefabNode {
    //! `<prefab id>|<node index>/<node index>/...`: one string field keeps the component
    //! storage simple while carrying both the document and the path from its root.
    value : string = ""
}

def private EncodeNodePath(prefab : uint64; path : array<int>) : string {
    return build_string() $(var w) {
        w |> write("{prefab:d}|")
        for (i in range(length(path))) {
            if (i > 0) {
                w |> write("/")
            }
            w |> write("{path[i]}")
        }
    }
}

def private DecodeNodePath(text : string; var outPrefab : uint64&; var outPath : array<int>&) {
    let bar = find(text, "|")
    if (bar < 0) {
        outPrefab = 0ul
        return
    }
    outPrefab = to_uint64(slice(text, 0, bar))
    for (part in split(slice(text, bar + 1, length(text)), "/")) {
        if (empty(part)) continue
        outPath |> push(int(part))
    }
}

//! Wires `Ecs` to content: how to read/store the instance id and how to find a template by
//! document id. Ecs would otherwise need Prefab, and Prefab already requires Ecs.
[init]
def prefab_instance_support() {
    Ecs::RegisterPrefabInstanceSupport(
        @(eid : EntityId) : uint64 {
            if (!EcsHas(eid, type<PrefabInstance>)) {
                return 0ul
            }
            return EcsGet(eid, type<PrefabInstance>).prefab
        },
        @(eid : EntityId; id : uint64) : void {
            EcsSet(eid, PrefabInstance(prefab = id))
        },
        @(id : uint64; depth : int) : PrefabTemplate? {
            // A prefab that references itself through another document recurses forever
            // without the bound; the loader cannot see the cycle because it queues by id.
            if (depth > 16) {
                LogError("prefab instance chain is too deep at prefab {id:d}; a prefab may reference itself")
                return null
            }
            // The cache key is the document uid; the path is diagnostics only.
            if (!key_exists(g_values, id)) {
                LogError("prefab {id:d} was not preloaded; load its bundle first")
                return null
            }
            var roots = 0
            for (node in g_values[id].nodes) {
                if (unsafe((*node).parent) < 0) {
                    roots += 1
                }
            }
            if (roots != 1) {
                LogError("prefab {id:d} has {roots} roots; an instance needs exactly one")
                return null
            }
            return g_values[id]
        })
    Ecs::RegisterPrefabNodeSupport(
        @(eid : EntityId; prefab : uint64; path : array<int>) : void {
            EcsSet(eid, PrefabNode(value = EncodeNodePath(prefab, path)))
        },
        @(eid : EntityId; var out : Ecs::PrefabNodeInfo) : bool {
            if (!EcsHas(eid, type<PrefabNode>)) {
                return false
            }
            var node <- default<PrefabNode>
            EcsTryGet(eid, type<PrefabNode>, node)
            DecodeNodePath(node.value, out.prefab, out.path)
            return true
        })
}

//! Starts loading one prefab document by uid. False means the storage layer does not know the
//! id: the prefab text is not in a loose file or a mounted pak.
def public Request(id : uint64) : bool {
    return AssetCache::Request("prefab", id)
}

//! One step of the prefab state machine: reads the text once and compiles the spawn plan.
def public Advance(id : uint64) : AssetCache::AssetState {
    return AssetCache::AdvanceText(g_values, id, @@CompilePrefab)
}

//! Abandons a prefab that is still loading; a compiled template stays cached.
def public Cancel(id : uint64) {
    AssetCache::Cancel(g_values, id)
}

//! Drops every compiled prefab, ready or failed.
def public Clear() {
    AssetCache::Clear(g_values, "prefab")
}

def public GetPrefabTemplate(ref : string) : PrefabTemplate? {
    return GetPrefabTemplateById(Catalog::Prefab(ref))
}

def public GetPrefabTemplateById(id : uint64) : PrefabTemplate? {
    if (AssetCache::State(id) != AssetCache::AssetState.Ready) {
        return null
    }
    return g_values[id]
}

def public IsPrefabCached(ref : string) : bool {
    return AssetCache::State(Catalog::Prefab(ref)) == AssetCache::AssetState.Ready
}

//! Drops the compiled prefab so the next load re-reads and re-validates the document.
def public InvalidatePrefab(ref : string) {
    InvalidatePrefabById(Catalog::Prefab(ref))
}

def public InvalidatePrefabById(id : uint64) {
    AssetCache::Invalidate(g_values, id)
}

// ---------------------------------------------------------------------------
// Spawning
// ---------------------------------------------------------------------------

// One spawn for both entry points: spawn the plan, move it to `origin`, resolve the models.
// The reservation is the entity's own reference, which outlives the loader's; a model that is
// not resident is a spawn error, because the frame loop never loads.
def private SpawnIds(tpl : Ecs::EcsTemplate; origin : float3;
                     var out_ids : array<EntityId>) : EntityId {
    var ids <- Ecs::SpawnTemplate(tpl)
    if (empty(ids)) {
        return INVALID_ENTITY_ID
    }

    // The plan stores the authored local transform. The spawn point translates the whole
    // subtree: every root's local position moves, and the transform pass then composes the
    // children from it.
    for (eid in ids) {
        if (ParentOf(eid) != ECS_NULL_ENTITY) {
            continue
        }
        var local : Transform = Transform()
        if (EcsTryGet(eid, type<Transform>, local)) {
            local.position = local.position + origin
            EcsSet(eid, local)
            UpdateWorldTransformsFor(eid)
        }
    }

    for (eid in ids) {
        var model : ModelRender = ModelRender()
        if (!EcsTryGet(eid, type<ModelRender>, model)) {
            continue
        }
        let refs = Model::Resolve(model.mesh, model.material)
        if (refs.mesh != 0ul && !Model::Hold(refs)) {
            LogError("prefab mesh {refs.mesh:d} / material {refs.material:d} is not loaded; add the prefab to the LoaderRequest first")
            Ecs::Destroy(eid)
            return INVALID_ENTITY_ID
        }
        Model::WriteRefs(eid, refs)
    }

    clone(out_ids, ids)
    return ids[0]
}

def private SpawnTemplate(data : PrefabTemplate?; origin : float3;
                          var out_ids : array<EntityId>) : EntityId {
    if (data == null) {
        return INVALID_ENTITY_ID
    }
    return SpawnIds(unsafe(*data), origin, out_ids)
}

//! Spawns a compiled prefab and returns its first node.
[profile]
def public SpawnPrefabTemplate(data : PrefabTemplate?; origin : float3) : EntityId {
    var ids : array<EntityId>
    return SpawnTemplate(data, origin, ids)
}

//! Same spawn, plus the created ids in node order: `out_ids[i]` is the entity of
//! `data.nodes[i]`; the entities a nested prefab instance expanded into are appended after
//! the plan's own nodes. The editor's undo remaps the ids a deleted subtree was recorded with.
def public SpawnPrefabTemplateIds(data : PrefabTemplate?; origin : float3;
                                  var out_ids : array<EntityId>) : EntityId {
    return SpawnTemplate(data, origin, out_ids)
}

//! Synchronous spawn from the prefab cache. The prefab must have been loaded by a
//! `LoaderRequest` first; an unknown prefab returns INVALID_ENTITY_ID.
//!
//! The spawn is an *instance*: one node that names the prefab document. The expanded
//! entities belong to the prefab, so saving the scene keeps the reference and re-reads the
//! document on the next load.
def public Spawn(ref : string; origin : float3 = float3(0.0f, 0.0f, 0.0f)) : EntityId {
    let id = Catalog::Prefab(ref)
    if (id == 0ul) {
        LogError("prefab '{ref}' is not in a loaded bundle")
        return INVALID_ENTITY_ID
    }
    return SpawnById(id, origin)
}

//! Synchronous spawn of an already addressed prefab document. The loader's callback uses this
//! form; a catalog key is only one way to name the document.
def public SpawnById(id : uint64; origin : float3 = float3(0.0f, 0.0f, 0.0f)) : EntityId {
    let data = GetPrefabTemplateById(id)
    if (data == null) {
        LogError("prefab {id:d} was not preloaded; load its bundle first")
        return INVALID_ENTITY_ID
    }

    // An imported prefab (the editor artifact of a model drop) is not packed, and a pak chunk
    // cannot be edited as a document. Both spawn flat, so the scene owns the entities; only
    // an authored content prefab becomes a reference the scene can save.
    if (Assets::IsDerived(id)) {
        return SpawnPrefabTemplate(data, origin)
    }

    var plan <- Ecs::EcsTemplate()
    let idx = Ecs::AddTemplateNode(plan)
    unsafe {
        (*plan.nodes[idx]).prefab = id
    }
    var ids : array<EntityId>
    return SpawnIds(plan, origin, ids)
}

// ---------------------------------------------------------------------------
// Saving authored prefabs
// ---------------------------------------------------------------------------

//! Serializes the selected entity and its subtree into prefab text. The root position is
//! rebased to the origin (rotation and scale are kept), so spawning at origin places the
//! prefab exactly where it was spawned from. Returns "" on error.
//!
//! The rebase is a temporary edit of the live root: the writer reads the world, not a
//! template, so the root is moved for the duration of the capture and put back right after.
//! Nothing else observes the world in between — this is a synchronous editor call.
def public BuildPrefabTextFromEntity(eid : EntityId; name : string) : string {
    if (!EcsIsAlive(eid)) {
        LogError("cannot save prefab: entity {Ecs::EcsRaw(eid):d} is not alive")
        return ""
    }

    var local : Transform = Transform()
    let has_local = EcsTryGet(eid, type<Transform>, local)
    if (has_local) {
        var rebased := local
        rebased.position = float3(0.0f, 0.0f, 0.0f)
        EcsSet(eid, rebased)
    }

    var tpl <- Ecs::CaptureTemplate(eid)
    // The root of a prefab document *is* the document. Keeping the instance link of a root that
    // was itself spawned from this prefab writes `prefab: <own uid>`, and the loader then
    // refuses every spawn of it as a self-reference. Nested instances keep their links.
    if (length(tpl.nodes) > 0) {
        unsafe {
            (*tpl.nodes[0]).prefab = 0ul
        }
    }

    let text = EcsIO::WriteTemplateOf(tpl, EcsIO::EcsTemplateKind.Prefab, name)

    if (has_local) {
        EcsSet(eid, local)
    }
    return text
}

//! Serializes the selected entity subtree and overwrites `path`.
//! The saved text is parsed and cached immediately, so Spawn() sees the new version.
[async]
def public SavePrefabFromEntity(eid : EntityId; path : string) : bool {
    let canonical = Content::ResolvePath(DocumentKind.Prefab, path)
    if (!ends_with(canonical, ".prefab")) {
        LogError("prefab save path must end with .prefab: '{path}'")
        yield false
    }

    let name = Content::Stem(canonical)
    let text = BuildPrefabTextFromEntity(eid, name)
    if (empty(text)) {
        yield false
    }

    // The file manager creates parent directories itself; scripts never call the
    // filesystem directly (editor-only operation).
    let written : bool <- await(FileReader::WriteFile(canonical, text))
    if (!written) {
        LogError(LogCategory.FileSystem, "failed to write prefab '{canonical}'")
        yield false
    }

    let id = Assets::RegisterPath(canonical)
    if (id == 0ul) {
        LogError("prefab '{canonical}' was written but is not registered")
        yield false
    }

    var deps : Content::Dependencies
    var data = CompilePrefab(id, text, deps)
    if (data == null) {
        yield false
    }

    AssetCache::Store(g_values, "prefab", id, data, deps)
    LogInfo("prefab '{canonical}' written")
    yield true
}
