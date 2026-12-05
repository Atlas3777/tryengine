options gen2
options relaxed_assign = false

module Catalog shared public

//! Virtual-path catalog of the loaded bundles.
//!
//! A key is a path with an extension (`props/sword.prefab`, `ui/logo.png`); a `bundle::key`
//! form scopes the lookup to that bundle and its ancestors. The catalog itself lives in
//! C++: it is filled when a pak is mounted and survives a script reload, so a screen does not
//! carry an alias table and the loader does not hand one out.
//!
//! A lookup never loads a bundle. `MountBundle` is the explicit (asynchronous) load step;
//! `Texture`/`Prefab`/`Scene` only resolve names against what is already mounted. If the
//! bundle is not loaded, the lookup fails with a message that names it.

require tryengine/core/Log
require tryResources

//! Runtime id of a texture by virtual path (`ui/logo.png` or `hud::ui/logo.png`).
def public Texture(ref : string) : uint64 {
    return CatalogResolve(ref, "texture")
}

//! Runtime id of a font.
def public Font(ref : string) : uint64 {
    return CatalogResolve(ref, "font")
}

//! Runtime id of a material.
def public Material(ref : string) : uint64 {
    return CatalogResolve(ref, "material")
}

//! Runtime id of a mesh.
def public Mesh(ref : string) : uint64 {
    return CatalogResolve(ref, "mesh")
}

//! uid of a scene document. The loader must have parsed it before `Scene::Load`.
def public Scene(ref : string) : uint64 {
    return CatalogResolve(ref, "scene")
}

//! uid of a prefab document. The loader must have parsed it before `Prefab::Spawn`.
def public Prefab(ref : string) : uint64 {
    return CatalogResolve(ref, "prefab")
}

//! True when the virtual path resolves to any kind.
def public Has(ref : string) : bool {
    return CatalogHas(ref)
}

//! Kind of the key (`""` when absent): diagnostics and pickers.
def public KindOf(ref : string) : string {
    return CatalogKindOf(ref)
}

//! Makes a bundle (and its ancestors) visible for lookups. This is the only explicit load
//! step; the loader calls it once per requested bundle. False means the bundle is not built
//! into the mounted set.
def public MountBundle(name : string) : bool {
    return MountAssetBundle(name)
}

//! Number of visible catalog entries. The loader walks them to find documents and resources.
def public Count() : int {
    return CatalogEntryCount()
}

//! Key of the visible entry at `index`; `""` when out of range.
def public KeyAt(index : int) : string {
    return CatalogEntryKeyAt(index)
}

//! Kind of the visible entry at `index`; `""` when out of range.
def public KindAt(index : int) : string {
    return CatalogEntryKindAt(index)
}

//! uid of the visible entry at `index`; `0ul` when out of range.
def public IdAt(index : int) : uint64 {
    return CatalogEntryIdAt(index)
}
