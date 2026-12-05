options gen2
options relaxed_assign = false

module Prefab shared public

//! Prefab cache, spawning and authoring.
//!
//! A prefab *is* an `Ecs::EcsTemplate`, the same spawn plan a scene compiles into: the typed
//! text (`tryengine/EcsIO`) is read once and every later spawn is a plan replay. There is no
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
require tryengine/AssetCache
require tryengine/Assets
require tryengine/Content
require tryengine/Ecs
require tryengine/EcsIO
require tryengine/FileReader
require tryengine/Model
require tryengine/Profiling
require tryengine/TransformSystem
require tryengine/Types

typedef public PrefabTemplate = Ecs::EcsTemplate

// ---------------------------------------------------------------------------
// Compilation
// ---------------------------------------------------------------------------

//! Reads a prefab text into its spawn plan and the resource ids it names.
def public CompilePrefab(path : string; var text : string;
                         var deps : Content::Dependencies) : Ecs::EcsTemplate? {
    var tplDeps : EcsIO::EcsTemplateDeps
    var tpl <- EcsIO::ReadTemplateDeps(text, tplDeps)
    let error = EcsIO::TakeReadError()
    if (!empty(error)) {
        print("[PREFAB ERROR] '{path}': {error}\n")
        return null
    }
    clone(deps.meshes, tplDeps.meshes)
    clone(deps.materials, tplDeps.materials)
    return new Ecs::EcsTemplate(nodes <- tpl.nodes, relations <- tpl.relations)
}

// ---------------------------------------------------------------------------
// AssetCache kind
// ---------------------------------------------------------------------------

var private g_values : table<string; PrefabTemplate?>

//! Starts loading one prefab document. False means the storage layer does not know the path.
def public Request(path : string) : bool {
    return AssetCache::Request("prefab", path)
}

//! One step of the prefab state machine: reads the text once and compiles the spawn plan.
def public Advance(path : string) : AssetCache::AssetState {
    return AssetCache::AdvanceText(g_values, path, @@CompilePrefab)
}

//! Abandons a prefab that is still loading; a compiled template stays cached.
def public Cancel(path : string) {
    AssetCache::Cancel(g_values, path)
}

//! Drops every compiled prefab, ready or failed.
def public Clear() {
    AssetCache::Clear(g_values, "prefab")
}

def public GetPrefabTemplate(name_or_path : string) : PrefabTemplate? {
    let path = Content::ResolvePath(DocumentKind.Prefab, name_or_path)
    if (AssetCache::State(path) != AssetCache::AssetState.Ready) {
        return null
    }
    return g_values[path]
}

def public IsPrefabCached(name_or_path : string) : bool {
    let path = Content::ResolvePath(DocumentKind.Prefab, name_or_path)
    return AssetCache::State(path) == AssetCache::AssetState.Ready
}

//! Drops the compiled prefab so the next load re-reads and re-validates the document.
def public InvalidatePrefab(name_or_path : string) {
    let path = Content::ResolvePath(DocumentKind.Prefab, name_or_path)
    AssetCache::Invalidate(g_values, path)
}

// ---------------------------------------------------------------------------
// Spawning
// ---------------------------------------------------------------------------

// One spawn for both entry points: spawn the plan, move it to `origin`, resolve the models.
// The reservation is the entity's own reference, which outlives the loader's; a model that is
// not resident is a spawn error, because the frame loop never loads.
def private SpawnTemplate(data : PrefabTemplate?; origin : float3;
                          var out_ids : array<EntityId>) : EntityId {
    if (data == null) {
        return INVALID_ENTITY_ID
    }

    var ids <- Ecs::SpawnTemplate(unsafe(*data))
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
            print("[PREFAB ERROR] mesh {refs.mesh:d} / material {refs.material:d} is not loaded; add the prefab to the LoaderRequest first\n")
            Ecs::Destroy(eid)
            return INVALID_ENTITY_ID
        }
        Model::WriteRefs(eid, refs)
    }

    clone(out_ids, ids)
    return ids[0]
}

//! Spawns a compiled prefab and returns its first node.
[profile]
def public SpawnPrefabTemplate(data : PrefabTemplate?; origin : float3) : EntityId {
    var ids : array<EntityId>
    return SpawnTemplate(data, origin, ids)
}

//! Same spawn, plus the created ids in node order: `out_ids[i]` is the entity of
//! `data.nodes[i]`. The editor's undo remaps the ids a deleted subtree was recorded with.
def public SpawnPrefabTemplateIds(data : PrefabTemplate?; origin : float3;
                                  var out_ids : array<EntityId>) : EntityId {
    return SpawnTemplate(data, origin, out_ids)
}

//! Synchronous spawn from the prefab cache. The prefab must have been loaded by a
//! `LoaderRequest` first; an unknown prefab returns INVALID_ENTITY_ID.
def public Spawn(name_or_path : string; origin : float3 = float3(0.0f, 0.0f, 0.0f)) : EntityId {
    let data = GetPrefabTemplate(name_or_path)
    if (data == null) {
        print("[PREFAB ERROR] prefab '{name_or_path}' was not preloaded; add it to the LoaderRequest first\n")
        return INVALID_ENTITY_ID
    }
    return SpawnPrefabTemplate(data, origin)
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
        print("[PREFAB ERROR] cannot save: entity {Ecs::EcsRaw(eid):d} is not alive\n")
        return ""
    }

    var local : Transform = Transform()
    let has_local = EcsTryGet(eid, type<Transform>, local)
    if (has_local) {
        var rebased := local
        rebased.position = float3(0.0f, 0.0f, 0.0f)
        EcsSet(eid, rebased)
    }

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Prefab, name)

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
        print("[PREFAB ERROR] save path must end with .prefab: '{path}'\n")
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
        print("[PREFAB ERROR] failed to write '{canonical}'\n")
        yield false
    }

    var deps : Content::Dependencies
    var data = CompilePrefab(canonical, text, deps)
    if (data == null) {
        yield false
    }

    AssetCache::Store(g_values, "prefab", canonical, data, deps)
    print("[PREFAB] wrote '{canonical}'\n")
    yield true
}
