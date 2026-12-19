options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

module WorldGenerator shared public

//! Heightmap world generator: a separate tool window with the three land presets, a seed,
//! resolution, sea level, relief and roughness. Generate builds the field, writes it as a
//! 16-bit heightmap asset and keeps the same samples as an inline 2D preview. A second button
//! turns the generated map into a bare Terrain entity so the editable heightmap can be tried
//! immediately; the optional snow component is not added.
//!
//! The algorithm is pure script (`tryeditor/core/WorldGen`); this module only owns the window,
//! the preview and the asset/entity actions.

require math
require strings
require daslib/fio
require daslib/strings_boost
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require imgui/imgui_scope_builtin
require imgui/imgui_drawlist_builtin
require TryEditor
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/world/Terrain
require tryengine/core/Log
require tryengine/core/Profiling
require tryeditor/core/EditorWindows
require tryeditor/core/AssetAuthoring
require tryeditor/core/FileSystemUtils
require tryeditor/core/WorldGen
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/UndoRedo

let private kPreviewCells : int = 80
let private kMinWorldSize : float = 60.0f
let private kMaxWorldSize : float = 2000.0f
let private kMinHeightScale : float = 10.0f
let private kMaxHeightScale : float = 400.0f
let private kMaterialPath : string = "editor/assets/materials/default.mat"

var private g_template_names : array<string>
var private g_template_notes : array<string>
var private g_template_short : array<string>
var private g_resolution_names : array<string>
var private g_resolutions : array<uint>

var private @safe_when_uninitialized g_template_combo : ComboState
var private @safe_when_uninitialized g_resolution_combo : ComboState
var private @live g_seed_input <- InputStateInt()
var private @safe_when_uninitialized g_sea_slider : SliderStateFloat
var private @safe_when_uninitialized g_relief_slider : SliderStateFloat
var private @safe_when_uninitialized g_roughness_slider : SliderStateFloat
var private @safe_when_uninitialized g_world_size_slider : SliderStateFloat
var private @safe_when_uninitialized g_height_scale_slider : SliderStateFloat

var private @live g_sea : float = 0.65f
var private @live g_relief : float = 0.70f
var private @live g_roughness : float = 0.55f
var private @live g_world_size : float = 200.0f
var private @live g_height_scale : float = 80.0f

var private g_preview : array<float>
var private g_preview_width : uint = 0u
var private g_preview_height : uint = 0u
var private g_preview_stale : bool = false
var private g_heightmap_guid : uint64 = 0ul
var private g_generated_seed : uint = 1u
var private g_status : string = ""
var private g_land_fraction : float = 0.0f

def private InitWorldGeneratorWindow() {
    g_template_names |> push("Tall island")
    g_template_names |> push("Old world")
    g_template_names |> push("Continents")
    g_template_notes |> push("One high island with a central ridge, broad shelves and scattered skerries.")
    g_template_notes |> push("An old continent, a southern landmass, island chains and an inland sea.")
    g_template_notes |> push("Several separate continents with mountain spines and open ocean between them.")
    g_template_short |> push("island")
    g_template_short |> push("oldworld")
    g_template_short |> push("continents")
    g_resolution_names |> push("128")
    g_resolution_names |> push("256")
    g_resolution_names |> push("512")
    g_resolutions |> push(128u)
    g_resolutions |> push(256u)
    g_resolutions |> push(512u)
    g_template_combo.value = 0
    g_resolution_combo.value = 1
    g_seed_input.value = 5
}

[init]
def private init_world_generator_window() {
    InitWorldGeneratorWindow()
}def private TemplateIndex() : int {
    return clamp(g_template_combo.value, 0, length(g_template_names) - 1)
}

def private ResolutionIndex() : int {
    return clamp(g_resolution_combo.value, 0, length(g_resolutions) - 1)
}

def private SeedValue() : uint {
    return uint(max(g_seed_input.value, 1))
}

def private SettingsChanged() {
    g_preview_stale = true
}

def private UniquePath(template_index : int; seed : uint) : string {
    let folder = AssetAuthoring::AssetKindRoot(AssetAuthoring::AssetKind.Heightmap)
    let base = "world_{g_template_short[template_index]}_{seed:d}"
    var path = "{folder}/{base}.png"
    var suffix = 2
    while (fio::stat(path).is_valid || fio::stat("{path}.meta").is_valid) {
        path = "{folder}/{base}_{suffix}.png"
        suffix++
    }
    return path
}

def private FindMaterial() : uint64 {
    var result = 0ul
    for (ref in FindFiles(StorageDomain.Editor, asset_ext_key(".mat"))) {
        let file = TreeFile(StorageDomain.Editor, ref)
        if (file.path == kMaterialPath) {
            result = file.guid
        }
    }
    return result
}

def private CreateHeightmap() {
    let template_index = TemplateIndex()
    let resolution = g_resolutions[ResolutionIndex()]
    let seed = SeedValue()
    g_generated_seed = seed
    let t0 = get_time_nsec(0l)
    g_preview <- WorldGen::GenerateWorld(template_index, seed, resolution, resolution, g_sea, g_relief, g_roughness)
    g_preview_width = resolution
    g_preview_height = resolution
    g_preview_stale = false
    var land = 0
    for (height in g_preview) {
        if (height > 0.0f) {
            land++
        }
    }
    g_land_fraction = float(land) / float(length(g_preview))
    let path = UniquePath(template_index, seed)
    g_heightmap_guid = AssetAuthoring::CreateHeightmapFromHeights(path, resolution, resolution, g_preview)
    let seconds = double(get_time_nsec(t0)) / 1000000000.0lf
    if (g_heightmap_guid == 0ul) {
        g_status = "Generated in {seconds:.2f} s, but the heightmap asset was not created; see the Log."
    } else {
        g_status = "Generated in {seconds:.2f} s and saved as {path}."
    }
    LogInfo("world generator: {g_status}")
}

def private CreateTerrainEntity() : EntityId {
    let material = FindMaterial()
    if (material == 0ul) {
        g_status = "Default material was not found; add a material to the Terrain component by hand."
        return INVALID_ENTITY_ID
    }
    if (g_heightmap_guid == 0ul) {
        g_status = "Generate a heightmap first."
        return INVALID_ENTITY_ID
    }
    let eid = Spawn()
    ApplyEntityTransform(eid, float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "World terrain"))
    let chunk = max(10.0f, g_world_size / 20.0f)
    EcsSet(eid, Terrain(heightmap = g_heightmap_guid, material = material, size = float2(g_world_size, g_world_size),
                        height_scale = g_height_scale, chunk_size = chunk, chunk_cells = 128u, lod_count = 6u,
                        near_distance = 15.0f, skirt = 0.5f))
    selected_eid = eid
    UndoRedo::RecordCreated(eid, "World terrain")
    g_status = "Terrain created with the generated heightmap."
    LogInfo("world generator: {g_status}")
    return eid
}

def private PackColor(r, g, b : float) : uint {
    let rr = uint(clamp(r, 0.0f, 1.0f) * 255.0f)
    let gg = uint(clamp(g, 0.0f, 1.0f) * 255.0f)
    let bb = uint(clamp(b, 0.0f, 1.0f) * 255.0f)
    return rr | (gg << 8u) | (bb << 16u) | (255u << 24u)
}

def private DrawPreview() {
    if (length(g_preview) == 0 || g_preview_width == 0u || g_preview_height == 0u) {
        text_disabled(WORLDGEN_PREVIEW_EMPTY, (text = "Generated heightmap preview appears here."))
        return
    }
    let available = GetContentRegionAvail()
    let side = clamp(min(available.x, 360.0f), 96.0f, 360.0f)
    let origin = GetCursorScreenPos()
    let cell = side / float(kPreviewCells)
    let width = int(g_preview_width)
    let height = int(g_preview_height)
    with_window_drawlist() $(var dl) {
        for (py in range(kPreviewCells)) {
            let sy = clamp(int((float(py) + 0.5f) * float(height) / float(kPreviewCells)), 0, height - 1)
            for (px in range(kPreviewCells)) {
                let sx = clamp(int((float(px) + 0.5f) * float(width) / float(kPreviewCells)), 0, width - 1)
                let h = g_preview[sy * width + sx]
                let left = g_preview[sy * width + max(sx - 1, 0)]
                let right = g_preview[sy * width + min(sx + 1, width - 1)]
                let up = g_preview[max(sy - 1, 0) * width + sx]
                let down = g_preview[min(sy + 1, height - 1) * width + sx]
                var color = uint(0)
                if (h <= 0.0f) {
                    color = PackColor(0.08f, 0.20f, 0.33f)
                } else {
                    var r = 0.0f
                    var g = 0.0f
                    var b = 0.0f
                    if (h < 0.12f) {
                        let t = h / 0.12f
                        r = lerp(0.58f, 0.37f, t)
                        g = lerp(0.55f, 0.45f, t)
                        b = lerp(0.37f, 0.26f, t)
                    } elif (h < 0.58f) {
                        let t = (h - 0.12f) / 0.46f
                        r = lerp(0.37f, 0.46f, t)
                        g = lerp(0.45f, 0.40f, t)
                        b = lerp(0.26f, 0.30f, t)
                    } else {
                        let t = (h - 0.58f) / 0.42f
                        r = lerp(0.46f, 0.82f, t)
                        g = lerp(0.40f, 0.83f, t)
                        b = lerp(0.30f, 0.85f, t)
                    }
                    let shade = clamp(0.78f + (left - right) * 2.6f + (up - down) * 1.3f, 0.42f, 1.20f)
                    color = PackColor(r * shade, g * shade, b * shade)
                }
                let a = origin + float2(float(px) * cell, float(py) * cell)
                let b2 = a + float2(cell + 0.2f, cell + 0.2f)
                dl |> add_rect_filled(a, b2, color)
            }
        }
    }
    dummy(WORLDGEN_PREVIEW_SPACE, float2(side, side))
}

def private DrawSettings() {
    combo(g_template_combo, (text = "Template", items = g_template_names))
    if (g_template_combo.changed) {
        SettingsChanged()
    }
    let template_index = TemplateIndex()
    text_disabled(WORLDGEN_TEMPLATE_NOTE, (text = g_template_notes[template_index]))

    input_int(g_seed_input, (text = "Seed"))
    if (g_seed_input.changed) {
        g_seed_input.value = max(g_seed_input.value, 1)
        SettingsChanged()
    }

    combo(g_resolution_combo, (text = "Heightmap resolution", items = g_resolution_names))
    if (g_resolution_combo.changed) {
        SettingsChanged()
    }

    g_sea_slider.bounds = (0.20f, 0.92f)
    g_sea_slider.value = g_sea
    if (slider_float(g_sea_slider, (text = "Sea level", format = "%.2f"))) {
        g_sea = clamp(g_sea_slider.value, 0.20f, 0.92f)
        SettingsChanged()
    }
    g_relief_slider.bounds = (0.10f, 1.20f)
    g_relief_slider.value = g_relief
    if (slider_float(g_relief_slider, (text = "Relief", format = "%.2f"))) {
        g_relief = clamp(g_relief_slider.value, 0.10f, 1.20f)
        SettingsChanged()
    }
    g_roughness_slider.bounds = (0.0f, 1.0f)
    g_roughness_slider.value = g_roughness
    if (slider_float(g_roughness_slider, (text = "Roughness", format = "%.2f"))) {
        g_roughness = clamp(g_roughness_slider.value, 0.0f, 1.0f)
        SettingsChanged()
    }

    separator(WORLDGEN_SETTINGS_SEPARATOR)
    g_world_size_slider.bounds = (kMinWorldSize, kMaxWorldSize)
    g_world_size_slider.value = g_world_size
    if (slider_float(g_world_size_slider, (text = "Terrain size (m)", format = "%.0f"))) {
        g_world_size = clamp(g_world_size_slider.value, kMinWorldSize, kMaxWorldSize)
    }
    g_height_scale_slider.bounds = (kMinHeightScale, kMaxHeightScale)
    g_height_scale_slider.value = g_height_scale
    if (slider_float(g_height_scale_slider, (text = "Max height (m)", format = "%.0f"))) {
        g_height_scale = clamp(g_height_scale_slider.value, kMinHeightScale, kMaxHeightScale)
    }
}

[profile]
def DrawWorldGenerator() {
    EditorWindows::BeforeWindow(WORLDGEN_WINDOW, "World Generator")
    window(WORLDGEN_WINDOW, (text = "World Generator", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("World Generator")
        text_disabled(WORLDGEN_INTRO,
                      (text = "A miniature fantasy-map generator: choose a land layout, tune the height field and generate a real heightmap asset."))
        DrawSettings()

        separator(WORLDGEN_ACTION_SEPARATOR)
        if (button(WORLDGEN_GENERATE, (text = "Generate heightmap"))) {
            CreateHeightmap()
        }
        text_disabled(WORLDGEN_GENERATE_HINT,
                      (text = "256 takes about a second; 512 takes several. The PNG is written to game/assets/heightmaps."))
        if (!empty(g_status)) {
            text(WORLDGEN_STATUS, (text = g_status))
        }

        separator(WORLDGEN_PREVIEW_SEPARATOR)
        if (g_preview_stale) {
            text_disabled(WORLDGEN_PREVIEW_STALE,
                          (text = "Settings changed; press Generate to rebuild the preview and the asset."))
        }
        DrawPreview()
        if (length(g_preview) > 0) {
            text_disabled(WORLDGEN_PREVIEW_INFO,
                          (text = "{g_preview_width}x{g_preview_height}, {g_land_fraction * 100.0f:.0f}% land, seed {g_generated_seed}"))
        }

        separator(WORLDGEN_TERRAIN_SEPARATOR)
        with_disabled(g_heightmap_guid == 0ul) {
            if (button(WORLDGEN_CREATE_TERRAIN, (text = "Create terrain in scene"))) {
                CreateTerrainEntity()
            }
        }
        text_disabled(WORLDGEN_TERRAIN_HINT,
                      (text = "Adds a Terrain entity with the generated heightmap. Terrain size and height use the fields above."))
    }
}
