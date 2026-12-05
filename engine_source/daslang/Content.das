options gen2
options relaxed_assign = false

module Content shared public

//! Authored content documents above the storage layer.
//!
//! `tryengine/Assets` answers where the bytes are (a loose file in the editor, a pak chunk
//! in the game). `Content` answers what a document is: which root its authored path belongs
//! to, its file stem, whether it is registered, and — for a bundle — how its ConfigFormat
//! text is parsed and which resources it names.
//!
//! Scenes and prefabs are *not* ConfigFormat documents any more: `tryengine/EcsIO` reads and
//! writes them, and the dependency set of one comes from the same typed reader that builds
//! the spawn plan (`EcsIO::EcsTemplateDeps`). Only the bundle manifest is still parsed here.
//!
//! Paths are authored: `content/...` and `data/...` are relative to the game directory, a
//! bare path is relative to the document kind's root, and `game/...` or absolute paths are
//! kept. Extensions are always explicit.

require strings
require math
require daslib/linq
require daslib/strings_boost
require tryengine/Assets
require tryengine/ConfigFormat
require tryengine/ConfigFormatBoost
require tryengine/Log
require tryResources

enum public DocumentKind {
    Scene
    Prefab
    Bundle
}

let public CONTENT_ROOT = "content"
let public DATA_ROOT = "data"

//! Authored root of a kind: scenes and prefabs live under `content/`, bundles under `data/`.
def public RootOf(kind : DocumentKind) : string {
    if (kind == DocumentKind.Bundle) {
        return DATA_ROOT
    }
    return CONTENT_ROOT
}

//! Authored path -> canonical registry path. A bare path is relative to the kind's root;
//! the extension is never guessed or appended.
def public ResolvePath(kind : DocumentKind; path : string) : string {
    return Assets::ResolveGamePath(path, RootOf(kind))
}

//! File name without directory and extension.
def public Stem(path : string) : string {
    var name = path
    let slash = max(rfind(name, "/"), rfind(name, "\\"))
    if (slash >= 0) {
        name = slice(name, slash + 1, length(name))
    }
    let dot = rfind(name, ".")
    if (dot > 0) {
        name = slice(name, 0, dot)
    }
    return name
}

//! Canonical path of a registered document, or "" when the storage layer does not know it.
def public Find(kind : DocumentKind; path : string) : string {
    let resolved = ResolvePath(kind, path)
    if (empty(resolved) || !Assets::Exists(resolved)) {
        return ""
    }
    return resolved
}

//! Human name of a kind, used in diagnostics and in a loading screen.
def public KindName(kind : DocumentKind) : string {
    if (kind == DocumentKind.Scene) {
        return "scene"
    } elif (kind == DocumentKind.Prefab) {
        return "prefab"
    }
    return "bundle"
}

// Resource ids one content document needs before it can be shown: meshes and materials are
// the heavy, asynchronous part of loading, and a bundle adds textures and fonts of its own
// asset table. Scenes and prefabs fill this from `EcsIO::EcsTemplateDeps`, a bundle from its
// `assets` table.
struct public Dependencies {
    //! Prefab documents a scene or prefab instantiates, addressed by uid. The loader queues
    //! them before it applies the plan; they are not resources held by the scene.
    prefabs   : array<uint64>
    meshes    : array<uint64>
    materials : array<uint64>
    textures  : array<uint64>
    fonts     : array<uint64>
}

def public AddPrefabDependency(var deps : Dependencies; id : uint64) {
    if (id != 0ul && !deps.prefabs.contains(id)) {
        deps.prefabs |> push(id)
    }
}

def public AddMeshDependency(var deps : Dependencies; id : uint64) {
    if (id != 0ul && !deps.meshes.contains(id)) {
        deps.meshes |> push(id)
    }
}

def public AddMaterialDependency(var deps : Dependencies; id : uint64) {
    if (id != 0ul && !deps.materials.contains(id)) {
        deps.materials |> push(id)
    }
}

def public AddTextureDependency(var deps : Dependencies; id : uint64) {
    if (id != 0ul && !deps.textures.contains(id)) {
        deps.textures |> push(id)
    }
}

def public AddFontDependency(var deps : Dependencies; id : uint64) {
    if (id != 0ul && !deps.fonts.contains(id)) {
        deps.fonts |> push(id)
    }
}

//! Authored reference -> runtime id. `guid:<u64>` is a pure parse and needs no registry, so a
//! bundle's asset table resolves even in a headless context; anything else is an authored path
//! resolved through the asset registry.
def public ResolveRef(ref : string) : uint64 {
    if (empty(ref)) {
        return 0ul
    }
    if (starts_with(ref, "guid:")) {
        return ParseAssetGuid(ref)
    }
    return ResolveAssetRef(ref)
}

// Resource buckets of an `assets` table (`{name, kind, ref}`). The names are the bundle's
// runtime lookup keys and are read by `tryengine/Bundle`; the loader only needs the ids, so
// this collector groups them by kind. An unknown kind is skipped here and rejected by the
// bundle parser, which owns the format.
def private CollectAssetTable(var deps : Dependencies; cf : StructField?) {
    if (cf == null || !(cf.value is _array)) {
        return
    }

    assume arr = cf.value as _array
    for (elem in arr) {
        if (elem == null || !(elem.value is _object)) {
            continue
        }
        assume obj = elem.value as _object

        let kind = from_CF(obj?["kind"] ?? null, type<string>)
        let id = ResolveRef(from_CF(obj?["ref"] ?? null, type<string>))
        if (kind == "texture") {
            AddTextureDependency(deps, id)
        } elif (kind == "font") {
            AddFontDependency(deps, id)
        } elif (kind == "material") {
            AddMaterialDependency(deps, id)
        } elif (kind == "mesh") {
            AddMeshDependency(deps, id)
        }
    }
}

//! Parsed dependency set of a bundle: its asset table. Scenes and prefabs get theirs from the
//! typed template reader, so this is not called for them.
def public CollectDependencies(root : StructField?) : Dependencies {
    var deps : Dependencies
    if (root == null || !(root.value is _object)) {
        return <- deps
    }
    assume root_obj = root.value as _object
    CollectAssetTable(deps, root_obj?["assets"] ?? null)
    return <- deps
}

//! One parsed bundle document. `root` owns the ConfigFormat tree the bundle parser reads;
//! `deps` is the dependency set collected while parsing. The source text is not kept.
struct public Document {
    path : string
    root : StructField?
    deps : Dependencies
}

//! Parses a bundle manifest. Returns null when the text is not a ConfigFormat object.
def public Parse(path : string; text : string) : Document? {
    var error : string
    var root = read_config(text, error)
    if (!empty(error) || root == null || !(root.value is _object)) {
        LogError("content '{path}' is not a valid document: {error}")
        return null
    }

    return new Document(
        path = path,
        root = root,
        deps <- CollectDependencies(root)
    )
}

//! Same parse for the authored kinds. Only a bundle is a ConfigFormat document; a scene or a
//! prefab is read by `tryengine/EcsIO`.
def public ParseFor(kind : DocumentKind; path : string; text : string) : Document? {
    return Parse(path, text)
}
