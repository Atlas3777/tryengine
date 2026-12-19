options gen2
options relaxed_assign = false

module AssetAuthoring shared public

//! Creating game resources from the editor: the file is written, its identity exists
//! immediately (a `.uid` sidecar for authored files, the `.meta` guid for imported ones) and
//! the node is inserted into the Asset Browser tree without a full rescan.
//!
//! Height maps are imported textures: the C++ side writes the PNG, the r16 `.meta` and starts
//! the import; scenes and prefabs are authored text documents whose format is `EcsIO`.

require daslib/fio
require strings
require daslib/strings_boost
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require TryEditor

enum public AssetKind {
    Scene
    Prefab
    Heightmap
}

def public AssetKindExtension(kind : AssetKind) : string {
    if (kind == AssetKind.Scene) {
        return ".scene"
    } elif (kind == AssetKind.Prefab) {
        return ".prefab"
    }
    return ".png"
}

//! Root the Asset Browser uses when the current folder does not belong to the kind's domain.
def public AssetKindRoot(kind : AssetKind) : string {
    if (kind == AssetKind.Scene || kind == AssetKind.Prefab) {
        return "game/content"
    }
    return "game/assets/heightmaps"
}

def public CleanAssetName(raw : string; kind : AssetKind) : string {
    var name = trim(raw)
    let ext = AssetKindExtension(kind)
    if (ends_with(name, ext)) {
        name = trim(slice(name, 0, length(name) - length(ext)))
    }
    return name
}

def public AssetNameProblem(name : string) : string {
    if (empty(name)) {
        return "enter a name"
    }
    if (contains(name, "/") || contains(name, "\\") || contains(name, "\"")) {
        return "a name cannot contain path separators or quotes"
    }
    if (name == "." || name == "..") {
        return "invalid name"
    }
    return ""
}

def public NewAssetPath(kind : AssetKind; folder : string; name : string) : string {
    return "{folder}/{name}{AssetKindExtension(kind)}"
}

def public PrefabTemplateText(name : string) : string {
    var roots : array<Ecs::Entity>
    return EcsIO::WriteTemplateRoots(roots, EcsIO::EcsTemplateKind.Prefab, name)
}

//! A new scene starts like the editor's New Scene: a game camera, a sun and a sky, so it is
//! lit and playable without hand-adding the three components. Empty component blocks use the
//! defaults declared by the components themselves.
def public SceneTemplateText(name : string) : string {
    return build_string() $(var w) {
        w |> write("version: u32 = {EcsIO::TEMPLATE_VERSION}\n")
        w |> write("kind: string = \"scene\"\n")
        w |> write("name: string = \"{name}\"\n")
        w |> write("nodes: Node[] = [\n")
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tCamera = \{\n\t\t\t\}\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Game Camera\"\n\t\t\t\}\n\t\t\tTransform = \{\n\t\t\t\tposition: f32x3 = [0 0 5]\n\t\t\t\trotation: f32x4 = [0 0 0 1]\n\t\t\t\tscale: f32x3 = [1 1 1]\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tDirectionalLight = \{\n\t\t\t\}\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Directional Light\"\n\t\t\t\}\n\t\t\tTransform = \{\n\t\t\t\tposition: f32x3 = [3 -4 4]\n\t\t\t\trotation: f32x4 = [0 0 0 1]\n\t\t\t\tscale: f32x3 = [1 1 1]\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Sky\"\n\t\t\t\}\n\t\t\tSky = \{\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("]\nrelations: Relation[] = []\n")
    }
}

def private WriteTextAndRegister(path : string; text : string; what : string) : uint64 {
    if (!fio::fwrite(path, text)) {
        LogError("{what} '{path}' cannot be written")
        return 0ul
    }
    let id = register_created_asset(path)
    if (id == 0ul) {
        LogError("{what} '{path}' was written but is not registered")
        return 0ul
    }
    LogInfo("{what} '{path}' created")
    return id
}

//! Writes a scene with the default game camera, sun and sky and returns its uid right away;
//! the node is already in the tree.
def public CreateScene(path : string; name : string) : uint64 {
    if (fio::stat(path).is_valid) {
        LogError("scene '{path}' already exists")
        return 0ul
    }
    return WriteTextAndRegister(path, SceneTemplateText(name), "scene")
}

//! Writes an empty prefab and returns its uid right away; the node is already in the tree.
def public CreatePrefab(path : string; name : string) : uint64 {
    if (fio::stat(path).is_valid) {
        LogError("prefab '{path}' already exists")
        return 0ul
    }
    return WriteTextAndRegister(path, PrefabTemplateText(name), "prefab")
}

//! Creates a flat 16-bit height map. The guid is returned now; its runtime artifact is baked
//! by the import queued from C++ and appears in the tree with the source file.
def public CreateHeightmap(path : string; width : uint; height : uint) : uint64 {
    let id = create_heightmap_asset(path, width, height)
    if (id == 0ul) {
        LogError("heightmap '{path}' was not created")
        return 0ul
    }
    LogInfo("heightmap '{path}' created")
    return id
}

//! Writes a generated height field (normalized 0..1, row-major) as a 16-bit PNG with the same
//! meta and queued import as the flat creation. The source file must not exist yet.
def public CreateHeightmapFromHeights(path : string; width, height : uint; heights : array<float>) : uint64 {
    let id = create_heightmap_asset_from_heights(path, width, height, heights)
    if (id == 0ul) {
        LogError("heightmap '{path}' was not created")
        return 0ul
    }
    LogInfo("heightmap '{path}' created from generated heights")
    return id
}

//! Gives any file the editor just wrote its uid and tree node (used after a scene or prefab
//! save writes an existing-but-unregistered path).
def public RegisterCreatedAsset(path : string) : uint64 {
    return register_created_asset(path)
}
