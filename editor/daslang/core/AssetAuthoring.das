options gen2
options relaxed_assign = false

module AssetAuthoring shared public

//! Creating game resources from the editor: the file is written, its identity exists
//! immediately (a `.uid` sidecar for authored files, the `.meta` guid for imported ones) and
//! the node is inserted into the Asset Browser tree without a full rescan.
//!
//! Height maps are imported textures: the C++ side writes the PNG, the r16 `.meta` and starts
//! the import; scenes and prefabs are authored text documents whose format is `EcsIO`.

require strings
require daslib/strings_boost
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryeditor/panels/assets/MaterialDocument
require tryResources
require TryEditor
require tryeditor/core/FileSystemUtils

enum public AssetKind {
    Scene
    Prefab
    Heightmap
    Material
    Shader
}

def public AssetKindExtension(kind : AssetKind) : string {
    if (kind == AssetKind.Scene) {
        return ".scene"
    } elif (kind == AssetKind.Prefab) {
        return ".prefab"
    } elif (kind == AssetKind.Material) {
        return ".mat"
    } elif (kind == AssetKind.Shader) {
        return ".slang"
    }
    return ".png"
}

//! Root the Asset Browser uses when the current folder does not belong to the kind's domain.
def public AssetKindRoot(kind : AssetKind) : string {
    if (kind == AssetKind.Scene || kind == AssetKind.Prefab) {
        return "game/content"
    } elif (kind == AssetKind.Material) {
        return "game/data/materials"
    } elif (kind == AssetKind.Shader) {
        return "game/shaders"
    }
    return "game/assets/heightmaps"
}

//! Storage domain (root) of the kind: a folder from another domain does not take a file of
//! this kind, so creation falls back to `AssetKindRoot`.
def public AssetKindDomain(kind : AssetKind) : StorageDomain {
    if (kind == AssetKind.Scene || kind == AssetKind.Prefab) {
        return StorageDomain.Content
    } elif (kind == AssetKind.Material) {
        return StorageDomain.Data
    } elif (kind == AssetKind.Shader) {
        return StorageDomain.GameShaders
    }
    return StorageDomain.Game
}

//! True when a shader in this domain is an engine-owned shader.
def public IsEngineShaderDomain(domain : StorageDomain) : bool {
    return domain == StorageDomain.EngineShaders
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
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tCamera = \{\n\t\t\t\}\n\t\t\tMainCameraTag = \{\n\t\t\t\}\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Game Camera\"\n\t\t\t\}\n\t\t\tTransform = \{\n\t\t\t\tposition: f32x3 = [0 0 5]\n\t\t\t\trotation: f32x4 = [0 0 0 1]\n\t\t\t\tscale: f32x3 = [1 1 1]\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tDirectionalLight = \{\n\t\t\t\}\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Directional Light\"\n\t\t\t\}\n\t\t\tTransform = \{\n\t\t\t\tposition: f32x3 = [3 -4 4]\n\t\t\t\trotation: f32x4 = [0 0 0 1]\n\t\t\t\tscale: f32x3 = [1 1 1]\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("\t\{\n\t\tcomponents: Component[] = [\n\t\t\tName = \{\n\t\t\t\tvalue: string = \"Sky\"\n\t\t\t\}\n\t\t\tSky = \{\n\t\t\t\}\n\t\t]\n\t\}\n")
        w |> write("]\nrelations: Relation[] = []\n")
    }
}

//! Minimal mesh shader with both entry points: vertex `vsMain` feeds fragment `fsMain`
//! through one colour uniform, so the new asset compiles and appears in the material panel
//! right away instead of being an empty file the importer rejects.
def public ShaderTemplateText() : string {
    return build_string() $(var w) {
        w |> write("// Simple lit mesh material. Parameters are reflected into Material panel.\n")
        w |> write("import engine.color;\n")
        w |> write("import engine.common;\n")
        w |> write("import engine.geometry;\n")
        w |> write("import engine.opaque;\n\n")
        w |> write("public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL;\n\n")
        w |> write("[[vk::binding(0, 1)]]\n")
        w |> write("cbuffer MaterialUBO\n\{\n")
        w |> write("    [color]\n")
        w |> write("    uint albedo_color;\n")
        w |> write("\};\n\n")
        w |> write("struct VSOutput\n\{\n")
        w |> write("    float3 worldPosition : TEXCOORD0;\n")
        w |> write("    float3 normal : NORMAL;\n")
        w |> write("    float4 position : SV_Position;\n")
        w |> write("\};\n\n")
        w |> write("[shader(\"vertex\")]\n")
        w |> write("VSOutput vsMain(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)\n\{\n")
        w |> write("    ObjectData* object = &pc.objects[objectIndex];\n")
        w |> write("    VertexContext ctx = VertexContext.create(vertexID, object, pc.fragment->camera);\n")
        w |> write("    VSOutput output;\n")
        w |> write("    output.worldPosition = ctx.getWorldPosition().xyz;\n")
        w |> write("    output.normal = ctx.getNormal(float3(0.0, 0.0, 1.0));\n")
        w |> write("    output.position = ctx.getClipPosition(float4(output.worldPosition, 1.0));\n")
        w |> write("    return output;\n")
        w |> write("\}\n\n")
        w |> write("[shader(\"fragment\")]\n")
        w |> write("float4 fsMain(VSOutput input) : SV_Target\n\{\n")
        w |> write("    float4 albedo = UnpackColor(albedo_color);\n")
        w |> write("    float3 normal = normalize(input.normal);\n")
        w |> write("    float3 toLight = normalize(float3(0.35, 0.5, 0.8));\n")
        w |> write("    float lit = 0.35 + 0.65 * saturate(dot(normal, toLight));\n")
        w |> write("    return float4(albedo.rgb * lit, albedo.a);\n")
        w |> write("\}\n")
    }
}

def private WriteTextAndRegister(path : string; text : string; what : string) : uint64 {
    if (!FileSystemUtils::WriteTextFile(path, text)) {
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
    if (FileSystemUtils::PathExists(path)) {
        LogError("scene '{path}' already exists")
        return 0ul
    }
    return WriteTextAndRegister(path, SceneTemplateText(name), "scene")
}

//! Writes an empty prefab and returns its uid right away; the node is already in the tree.
def public CreatePrefab(path : string; name : string) : uint64 {
    if (FileSystemUtils::PathExists(path)) {
        LogError("prefab '{path}' already exists")
        return 0ul
    }
    return WriteTextAndRegister(path, PrefabTemplateText(name), "prefab")
}

//! Writes a material for the chosen shader with every reflected field at its default.
def public CreateMaterial(path : string; name : string; shader_guid : uint64) : uint64 {
    if (FileSystemUtils::PathExists(path)) {
        LogError("material '{path}' already exists")
        return 0ul
    }
    let text = MaterialDocument::CreateMaterialText(name, shader_guid, GetMaterialSchema(shader_guid))
    return WriteTextAndRegister(path, text, "material")
}

//! Writes a shader with `vsMain`/`fsMain`; C++ writes the `.meta`, inserts the tree node and
//! queues the import so the shader is compiled in the background.
def public CreateShader(path : string; name : string) : uint64 {
    if (FileSystemUtils::PathExists(path)) {
        LogError("shader '{path}' already exists")
        return 0ul
    }
    if (!FileSystemUtils::WriteTextFile(path, ShaderTemplateText())) {
        LogError("shader '{path}' cannot be written")
        return 0ul
    }
    let id = create_imported_asset(path)
    if (id == 0ul) {
        LogError("shader '{path}' was written but is not registered")
        return 0ul
    }
    LogInfo("shader '{path}' created")
    return id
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
