options gen2
options relaxed_assign = false

module Content shared public

//! Authored content paths and the dependency set of one document.
//!
//! `tryengine/content/Assets` answers where the bytes are (a loose file in the editor, a pak chunk
//! in the game). `Content` answers what a document is: which authored root its path belongs
//! to, its file stem, and whether it is registered. Scenes and prefabs are read by
//! `tryengine/ecs/EcsIO`; their dependency set comes from the same typed reader.
//!
//! Bundles are build input only: `game/bundles/*.bundle` is parsed by the editor's builder
//! and never becomes a runtime document. There is no `DocumentKind.Bundle` here, because a
//! bundle is addressed by name, not by a path that the loader resolves.
//!
//! Paths are authored: `content/...` and `data/...` are relative to the game directory, a
//! bare path is relative to the document kind's root, and `game/...` or absolute paths are
//! kept. Extensions are always explicit.

require strings
require math
require daslib/linq
require daslib/strings_boost
require tryengine/content/Assets
require tryengine/core/Log
require tryResources

enum public DocumentKind {
    Scene
    Prefab
}

let public CONTENT_ROOT = "content"
let public DATA_ROOT = "data"

//! Authored root of a kind: scenes and prefabs live under `content/`.
def public RootOf(kind : DocumentKind) : string {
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

// Resource ids one content document needs before it can be shown: meshes, materials and
// animation clips are the asynchronous part of loading. Scenes and prefabs fill this from
// `EcsIO::EcsTemplateDeps`, the same typed reader that builds the spawn plan.
struct public Dependencies {
    //! Prefab documents a scene or prefab instantiates, addressed by uid. The loader queues
    //! them before it applies the plan; they are not resources held by the scene.
    prefabs    : array<uint64>
    meshes     : array<uint64>
    materials  : array<uint64>
    heightmaps : array<uint64>
    //! Baked animation artifacts of the rigs the document names. They are binary reads
    //! through the same asset layer as the other resources; the Loader waits for them.
    clips      : array<uint64>
}
