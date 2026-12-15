options gen2
options relaxed_assign = false

module TerrainTool shared public

//! Terrain sculpting tool of the scene viewport.
//!
//! The runtime terrain reads its CPU heightmap resource; this tool changes that resource in
//! place through the editor-only terrain bindings (`tryTerrainEditor`). The brush touches only
//! the chunks under its rectangle (`Terrain::InvalidateArea`), while the terrain layer bumps
//! the heightmap revision so the rebuilt chunk gets a fresh procedural mesh key. A stroke is
//! one undo operation: the layer records the touched samples and the panel pushes the record
//! into the shared UndoRedo history. The heightmap source PNG is written only by an explicit
//! Save, followed by a normal asset reimport.

require math
require daslib/math_boost
require daslib/linq
require strings
require daslib/strings_boost
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/world/Terrain
require tryResources
require TryEditor
require TryTerrainEditor
require tryeditor/core/EditorInput
require tryeditor/core/EditorWindows
require tryeditor/panels/debug/DebugRender
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/ProBuilder
require tryeditor/panels/scene/SceneViewPort
require tryeditor/panels/scene/UndoRedo
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_boost_v2

let private BRUSH_RAISE : int = 0
let private BRUSH_LOWER : int = 1
let private BRUSH_SMOOTH : int = 2
let private BRUSH_FLATTEN : int = 3
let private SAVE_GENERATION_TIMEOUT : int = 600
let private SCULPT_RADIUS_MIN : float = 0.5f
let private SCULPT_RADIUS_MAX : float = 80.0f
let private SCULPT_STRENGTH_MIN : float = 0.01f
let private SCULPT_STRENGTH_MAX : float = 1.0f
let private MAX_BRUSH_DT : float = 0.1f

var private g_tool_active : bool = false
var private g_tool_eid : EntityId = INVALID_ENTITY_ID
var private g_tool_heightmap : uint64 = 0ul
var private g_brush_index : int = BRUSH_RAISE
var private g_brush : TerrainBrush = TerrainBrush.Raise
var private g_radius : float = 5.0f
var private g_strength : float = 0.25f
var private g_falloff : float = 0.5f
var private g_frame_delta : float = 0.0f
var private g_status : string = ""

var private g_stroke_active : bool = false
var private g_stroke_heightmap : uint64 = 0ul
var private g_flatten_target : float = 0.0f

var private g_save_pending : bool = false
var private g_save_heightmap : uint64 = 0ul
var private g_save_generation : uint64 = 0ul
var private g_save_frames : int = 0

var private g_brush_names : array<string>
var private @safe_when_uninitialized g_brush_combo : ComboState
var private @safe_when_uninitialized g_radius_slider : SliderStateFloat
var private @safe_when_uninitialized g_strength_slider : SliderStateFloat
var private @safe_when_uninitialized g_falloff_slider : SliderStateFloat

//! The editor passes the frame delta from the clock it already reads, so the tool needs no
//! clock tag of its own.
def public SetTerrainToolFrameDelta(dt : float) {
    g_frame_delta = dt
}

def private BrushFromIndex(index : int) : TerrainBrush {
    if (index == BRUSH_LOWER) {
        return TerrainBrush.Lower
    } elif (index == BRUSH_SMOOTH) {
        return TerrainBrush.Smooth
    } elif (index == BRUSH_FLATTEN) {
        return TerrainBrush.Flatten
    }
    return TerrainBrush.Raise
}

def private TerrainOriginOf(eid : EntityId) : float2 {
    var world : WorldTransform = WorldTransform()
    if (EcsTryGet(eid, type<WorldTransform>, world)) {
        return float2(world.position.x, world.position.y)
    }
    var local : Transform = Transform()
    if (EcsTryGet(eid, type<Transform>, local)) {
        return float2(local.position.x, local.position.y)
    }
    return float2(0.0f, 0.0f)
}

//! The selected entity is a terrain and its heightmap is resident. The resource pointer is the
//! same one the runtime builder uses: the layer and the chunk rebuild share one CPU map.
def private SelectedTerrain(var terrain : Terrain&; var origin : float2&) : bool {
    if (selected_eid == INVALID_ENTITY_ID || !EcsIsAlive(selected_eid)) {
        return false
    }
    var found : Terrain = Terrain()
    if (!EcsTryGet(selected_eid, type<Terrain>, found)) {
        return false
    }
    if (GetHeightmapPointer(found.heightmap) == null) {
        return false
    }
    terrain = found
    origin = TerrainOriginOf(selected_eid)
    return true
}

def private FinishStroke() {
    if (!g_stroke_active) {
        return
    }
    g_stroke_active = false
    let patch = TerrainEditEndStroke(g_stroke_heightmap)
    if (!empty(patch)) {
        let path = GetAssetSourcePath(g_stroke_heightmap)
        UndoRedo::PushHeightmapEdit(g_stroke_heightmap, path, patch, "Sculpt terrain")
    }
    g_stroke_heightmap = 0ul
}

def private CancelStroke() {
    if (!g_stroke_active) {
        return
    }
    g_stroke_active = false
    TerrainEditEndStroke(g_stroke_heightmap)
    g_stroke_heightmap = 0ul
}

def private Disarm() {
    g_tool_active = false
    g_tool_eid = INVALID_ENTITY_ID
    g_tool_heightmap = 0ul
    if (!ProBuilder::IsProBuilderActive()) {
        SetPlacementActive(false)
    }
}

def private Arm() : bool {
    if (UndoRedo::IsSuspended()) {
        g_status = "Stop Play before sculpting"
        return false
    }
    if (g_save_pending) {
        g_status = "The heightmap is still saving"
        return false
    }
    var terrain : Terrain = Terrain()
    var origin = float2(0.0f, 0.0f)
    if (!SelectedTerrain(terrain, origin)) {
        g_status = "Select a terrain with a loaded heightmap"
        return false
    }
    if (ProBuilder::IsProBuilderActive()) {
        ProBuilder::StopProBuilder()
    }
    g_tool_active = true
    g_tool_eid = selected_eid
    g_tool_heightmap = terrain.heightmap
    SetPlacementActive(true)
    g_status = "Sculpt armed: drag on the terrain"
    return true
}

def private SetToolActive(value : bool) {
    if (value) {
        Arm()
        return
    }
    FinishStroke()
    Disarm()
}

//! Stops the tool when the editor enters Play or the world is replaced. A live stroke is
//! discarded, not pushed into the history the editor is about to clear.
def public ResetTerrainTool() {
    CancelStroke()
    Disarm()
}

//! The T key arms the tool when the selected entity is a terrain; Escape disarms it.
def public ProcessTerrainToolHotkeys() {
    if (IsGameViewportFocused() || IsEditorTextInputActive()) {
        return
    }
    if (pressed(Key.T) && !is_mouse_down(Mouse.Right)) {
        if (g_tool_active) {
            SetToolActive(false)
        } else {
            SetToolActive(true)
        }
    }
    if (g_tool_active && pressed(Key.Escape)) {
        SetToolActive(false)
    }
}

def private UpdateSavePending() {
    if (!g_save_pending) {
        return
    }
    g_save_frames++
    if (AssetReimportGeneration() != g_save_generation) {
        TerrainEditMarkSaved(g_save_heightmap)
        g_save_pending = false
        g_status = "Heightmap saved"
    } elif (g_save_frames > SAVE_GENERATION_TIMEOUT) {
        g_save_pending = false
        g_status = "Heightmap reimport did not finish; check the log"
    }
}

//! One texel of heightmap resolution: the analytic normal at a chunk vertex samples one
//! texel around it, so a dab must invalidate a little past its own radius.
def private InvalidationPadding(terrain : Terrain) : float {
    let pointer = GetHeightmapPointer(terrain.heightmap)
    let width = max(HeightmapWidth(pointer), 2u)
    let height = max(HeightmapHeight(pointer), 2u)
    let step_x = terrain.size.x / float(width - 1u)
    let step_y = terrain.size.y / float(height - 1u)
    return max(max(step_x, step_y) * 2.0f, 0.05f)
}

def private MousePointInViewport(mouse : float2; viewport : float2) : bool {
    return mouse.x >= 0.0f && mouse.y >= 0.0f && mouse.x <= viewport.x && mouse.y <= viewport.y
}

def private ApplyDab(terrain : Terrain; origin : float2; hit : float3; dt : float) -> bool {
    let target = g_brush == TerrainBrush.Flatten ? g_flatten_target : 0.0f
    return TerrainEditApplyBrush(terrain.heightmap, g_brush, origin.x, origin.y, terrain.size.x, terrain.size.y,
                                 terrain.height_scale, terrain.height_offset, hit.x, hit.y, g_radius, g_strength,
                                 g_falloff, target, min(max(dt, 0.0f), MAX_BRUSH_DT))
}

def private DrawBrushCursor(terrain : Terrain; origin : float2; center : float3) {
    let segments = 48
    let half_x = terrain.size.x * 0.5f
    let half_y = terrain.size.y * 0.5f
    var previous = float3(0.0f, 0.0f, 0.0f)
    var have_previous = false
    for (i in range(segments + 1)) {
        let angle = float(i) / float(segments) * 6.2831853f
        let x = center.x + cos(angle) * g_radius
        let y = center.y + sin(angle) * g_radius
        let inside = abs(x - origin.x) <= half_x && abs(y - origin.y) <= half_y
        if (inside) {
            let point = float3(x, y, Terrain::HeightAtWorld(terrain, origin, x, y))
            if (have_previous) {
                AddLine(previous, point, Color.Orange, 2.0f)
            }
            previous = point
            have_previous = true
        } else {
            have_previous = false
        }
    }
}

//! Called from `EditorUpdate` before the UI pass: keeps placement ownership while armed and
//! consumes the previous frame's delta. Save completion is checked even when the tool is off.
def public UpdateTerrainTool() {
    UpdateSavePending()
    if (!g_tool_active) {
        return
    }
    if (UndoRedo::IsSuspended() || ProBuilder::IsProBuilderActive()) {
        SetToolActive(false)
        return
    }
    if (selected_eid != g_tool_eid) {
        g_status = "Selection changed: sculpting stopped"
        SetToolActive(false)
        return
    }
    var terrain : Terrain = Terrain()
    var origin = float2(0.0f, 0.0f)
    if (!SelectedTerrain(terrain, origin) || terrain.heightmap != g_tool_heightmap) {
        g_status = "The terrain heightmap is no longer available"
        SetToolActive(false)
        return
    }
    if (g_save_pending) {
        return
    }

    let viewport = GetEditorViewportSize()
    if (viewport.x < 1.0f || viewport.y < 1.0f) {
        return
    }
    let mouse = GetSceneViewportMouseState()
    let down = IsMouseDown(ImGuiMouseButton.Left)
    if (!MousePointInViewport(mouse.pos, viewport)) {
        if (g_stroke_active && !down) {
            FinishStroke()
        }
        return
    }

    let ray = GizmoRayFromViewport(mouse.pos, viewport)
    let hit = TerrainEditRaycast(terrain.heightmap, origin, terrain.size, terrain.height_scale, terrain.height_offset,
                                 ray.origin, ray.direction)
    let has_hit = hit.w >= 0.0f
    let clicked = mouse.pressed && IsSceneViewportHovered() && !is_mouse_down(Mouse.Right)
    let pad = InvalidationPadding(terrain)
    if (clicked) {
        ConsumeSceneViewportClick()
    }

    if (g_stroke_active) {
        if (!down) {
            FinishStroke()
        } elif (has_hit) {
            if (ApplyDab(terrain, origin, float3(hit.x, hit.y, hit.z), g_frame_delta)) {
                Terrain::InvalidateArea(hit.x - g_radius - pad, hit.y - g_radius - pad, hit.x + g_radius + pad,
                                       hit.y + g_radius + pad)
            }
        }
    } elif (clicked) {
        if (!has_hit) {
            g_status = "No terrain surface under the cursor"
        } elif (TerrainEditBeginStroke(terrain.heightmap)) {
            g_stroke_active = true
            g_stroke_heightmap = terrain.heightmap
            g_flatten_target = hit.z
            if (ApplyDab(terrain, origin, float3(hit.x, hit.y, hit.z), g_frame_delta)) {
                Terrain::InvalidateArea(hit.x - g_radius - pad, hit.y - g_radius - pad, hit.x + g_radius + pad,
                                       hit.y + g_radius + pad)
            }
        }
    }

    if (has_hit) {
        DrawBrushCursor(terrain, origin, float3(hit.x, hit.y, hit.z))
    }
}

//! The terrain layer's undo hook: applies one recorded stroke and tells the runtime which
//! terrain chunks the changed heightmap invalidates.
def private RestoreHeightmapRecord(guid : uint64; path : string; record : string; redo : bool) : bool {
    if (!TerrainEditApplyPatch(guid, record, redo)) {
        LogError("terrain: could not apply a heightmap undo record for '{path}'")
        return false
    }
    Terrain::InvalidateHeightmap(guid)
    return true
}

def public TerrainToolStart() {
    UndoRedo::SetHeightmapRestoreHook(@@RestoreHeightmapRecord)
    if (empty(g_brush_names)) {
        g_brush_names |> push("Raise")
        g_brush_names |> push("Lower")
        g_brush_names |> push("Smooth")
        g_brush_names |> push("Flatten")
    }
    g_status = "Select a terrain entity"
}

def private SaveHeightmap(heightmap_guid : uint64; path : string) {
    if (g_stroke_active) {
        FinishStroke()
    }
    if (empty(path)) {
        g_status = "The heightmap has no source path"
        return
    }
    if (!ends_with(path, ".png")) {
        g_status = "Sculpting saves the heightmap only as a PNG source"
        return
    }
    if (!TerrainEditSavePng(heightmap_guid, path)) {
        g_status = "Failed to write the heightmap"
        return
    }
    g_save_pending = true
    g_save_heightmap = heightmap_guid
    g_save_generation = AssetReimportGeneration()
    g_save_frames = 0
    if (!RequestReimport(path)) {
        g_save_pending = false
        g_status = "Heightmap written, but reimport was not requested"
        return
    }
    g_status = "Saving heightmap..."
}

[profile]
def DrawTerrainTool() {
    EditorWindows::BeforeWindow(TERRAIN_TOOL_WIN, "Terrain")
    window(TERRAIN_TOOL_WIN, (text = "Terrain", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Terrain")
        var terrain : Terrain = Terrain()
        var origin = float2(0.0f, 0.0f)
        if (!SelectedTerrain(terrain, origin)) {
            text(TERRAIN_TOOL_EMPTY, (text = "Select a Terrain entity with a loaded heightmap."))
        } else {
            let source_path = terrain.heightmap != 0ul ? GetAssetSourcePath(terrain.heightmap) : ""
            text(TERRAIN_TOOL_SOURCE, (text = empty(source_path) ? "heightmap: no source path" : "heightmap: {source_path}"))

            if (button(TERRAIN_TOOL_TOGGLE,
                       (text = g_tool_active ? "Stop sculpting (T)" : "Sculpt terrain (T)"))) {
                SetToolActive(!g_tool_active)
            }
            same_line(TERRAIN_TOOL_TOGGLE_ROW)
            text(TERRAIN_TOOL_STATE, (text = g_tool_active ? "armed" : "tool off"))
            separator(TERRAIN_TOOL_SEP_1)

            g_brush_combo.value = g_brush_index
            if (combo(g_brush_combo, (text = "Brush", items = g_brush_names))) {
                g_brush_index = clamp(g_brush_combo.value, 0, length(g_brush_names) - 1)
                g_brush = BrushFromIndex(g_brush_index)
            }

            g_radius_slider.value = g_radius
            g_radius_slider.bounds = (SCULPT_RADIUS_MIN, SCULPT_RADIUS_MAX)
            if (slider_float(g_radius_slider, (text = "Radius (m)", format = "%.2f"))) {
                g_radius = clamp(g_radius_slider.value, SCULPT_RADIUS_MIN, SCULPT_RADIUS_MAX)
            }

            g_strength_slider.value = g_strength
            g_strength_slider.bounds = (SCULPT_STRENGTH_MIN, SCULPT_STRENGTH_MAX)
            if (slider_float(g_strength_slider, (text = "Strength", format = "%.2f"))) {
                g_strength = clamp(g_strength_slider.value, SCULPT_STRENGTH_MIN, SCULPT_STRENGTH_MAX)
            }

            g_falloff_slider.value = g_falloff
            g_falloff_slider.bounds = (0.0f, 1.0f)
            if (slider_float(g_falloff_slider, (text = "Falloff", format = "%.2f"))) {
                g_falloff = clamp(g_falloff_slider.value, 0.0f, 1.0f)
            }

            text(TERRAIN_TOOL_HINT_1,
                 (text = "Raise/Lower change normalized height per second; Smooth averages neighbours; Flatten melts toward the click height."))
            text(TERRAIN_TOOL_HINT_2,
                 (text = "T toggles the tool, Esc disarms it. A drag is one Undo step; Ctrl+Z restores it."))
            separator(TERRAIN_TOOL_SEP_2)

            let dirty = TerrainEditIsDirty(terrain.heightmap)
            if (button(TERRAIN_TOOL_SAVE,
                       (text = g_save_pending ? "Saving..." : dirty ? "Save heightmap *" : "Save heightmap"))) {
                SaveHeightmap(terrain.heightmap, source_path)
            }
            text(TERRAIN_TOOL_SAVE_HINT,
                 (text = "Writes a 16-bit PNG source and reimports the texture asset."))
        }
        if (!empty(g_status)) {
            text(TERRAIN_TOOL_STATUS, (text = g_status))
        }
    }
}
