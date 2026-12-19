options gen2
options relaxed_assign = false

module Inspector shared

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_scope_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/inspect/Inspect
require tryengine/ecs/Types
require strings
require math
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/assets/AssetPicker
require tryengine/core/Profiling
require tryengine/content/AssetKind
require tryengine/render/Model
require tryeditor/panels/scene/TerrainSnowUI
require tryeditor/panels/scene/UndoRedo
require daslib/rtti
require TryEditor
require tryResources
require tryeditor/core/EditorWindows

var W_BOOL   : table<string; ToggleState>
var W_STRING : table<string; InputTextState>

// A field annotated `@asset = "kind:ext"` (normally a string) is drawn by the asset picker.
// The metadata comes with the field's apply schema; there is no separate kind registry
// (see tryengine/content/AssetKind and tryeditor/panels/assets/AssetPicker).

// Removal is deferred until the component walk is over: `commit()` is a structural change,
// and applying it inside the walk would move the entity's row under the loop.
var private g_pending_remove : string = ""

// Component headers are tree nodes drawn in a loop, so their state is per component rather
// than the single auto-declared widget state: one node per component, one `same_line` and
// one separator on the header row.
var private g_component_nodes : table<string; TreeNodeState>
var private g_component_same_line : table<string; EmptyMarkerState>
var private g_component_separator : table<string; EmptyMarkerState>
// One ClickState per declared component button; the rows are drawn in a loop, so their state
// lives in an explicit table keyed by entity, component and action id.
var private g_component_buttons : table<string; ClickState>

// Last entity the panel drew, so per-entity widget state is dropped when the selection moves.
var last_selected_eid : EntityId = INVALID_ENTITY_ID

def clear_inspector_states() {
    clear(W_BOOL)
    clear(W_STRING)
    clear(g_component_nodes)
    clear(g_component_same_line)
    clear(g_component_separator)
    clear(g_component_buttons)
    clear(g_row_label)
    clear(g_row_same)
    clear(g_row_value_same)
    clear(g_row_combo)
    clear(g_row_drag)
    clear(g_row_text)
    clear(g_row_buttons)
    clear(g_row_second)
    CloseAssetPicker()
}

// ---------------------------------------------------------------------
// Drawing one catalog row. The catalog's `read` returns the live storage pointer
// (the archetype column for a component, the generated <Script>__Data block for a
// script), so the widgets edit the value in place. `write` reports the change
// afterwards, which is what [on_change] hooks observe.
// ---------------------------------------------------------------------
//! Appearance details that are derived from the mesh artifact, not authored fields: the
//! vertex attributes a material's shader can rely on, and the mesh's default material. This
//! is the "what can I put on this mesh" answer in the Inspector. The mesh path itself is
//! already the `mesh` asset field above, so it is not repeated here.
def private DrawMeshInfo(eid : EntityId) {
    var model : ModelRender = ModelRender()
    if (!EcsTryGet(eid, type<ModelRender>, model)) {
        return
    }
    if (model.mesh == 0ul) {
        return
    }
    if (GetMeshPointer(model.mesh) == null) {
        text(MDL_ATTRS_LOADING, (text = "mesh attributes: loading..."))
        return
    }
    text(MDL_ATTRS, (text = "mesh attributes: {DescribeMeshAttributes(GetMeshAttributeFlags(model.mesh))}"))
    let default_material = MeshDefaultMaterial(model.mesh)
    if (default_material != 0ul) {
        text(MDL_DEFAULT_MAT, (text = "default material: {AssetLabel(default_material)}"))
    } else {
        text(MDL_DEFAULT_MAT_NONE, (text = "default material: (none)"))
    }
}

def private DrawCatalogComponent(index : int; eid : EntityId) {
    let info & = unsafe(g_ecs_catalog[index])
    let ptr = info.read(eid)
    if (ptr == null) {
        text("{info.name}: no value")
        return
    }
    draw_struct_fields(ptr, index, info.name)
    if (info.name == "ModelRender") {
        DrawMeshInfo(eid)
    }
    info.write(eid)
    // Declared buttons are drawn after the generic write, so an action that changes the
    // component in place cannot be overwritten by the field buffer read before the click.
    for (i in range(length(g_ecs_component_buttons))) {
        let action & = unsafe(g_ecs_component_buttons[i])
        if (action.component_hash != info.hash) {
            continue
        }
        let key = "{Ecs::EcsRaw(eid)}_{info.name}_{action.id}"
        if (button(g_component_buttons[key], (text = action.text))) {
            action.run(eid)
        }
    }
    // The snow controls need state-dependent labels and status text, so they keep a real panel.
    if (info.name == "TerrainSnow") {
        TerrainSnowUI::DrawTerrainSnowActions(eid)
    }
}

// Helper to initialize InputTextState safely.
def init_input_text(var state : InputTextState; val : string) {
    state.value = val
    let len = length(val)
    state.capacity = max(256, len + 1)
    resize(state.buffer, state.capacity)

    for (j in range(len)) {
        state.buffer[j] = uint8(character_at(val, j))
    }
    state.buffer[len] = uint8(0)
}

// ---------------------------------------------------------------------
// Inspector window
// ---------------------------------------------------------------------
// The Inspector draws exactly the catalog rows that are not `hidden` and that the
// selected entity carries. The row name is the struct name: a component has no second
// name to keep in step with its type, and a script shows as one block.
[profile]
def DrawInspector() {
    if (selected_eid != last_selected_eid) {
        clear_inspector_states()
        g_pending_remove = ""
        last_selected_eid = selected_eid
    }

    EditorWindows::BeforeWindow(INSPECTOR_WIN, "InspectorDas", "Inspector")
    window(INSPECTOR_WIN, (text = "InspectorDas", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Inspector")
        // Never leave this window body early: an early return skips the window's End()
        // and the next panel starts inside this one. A dead selected id is normal after
        // a scene load, so it is a state, not an exit.
        var show_body = false
        if (selected_eid == INVALID_ENTITY_ID) {
            text("pick entity")
        } elif (!EcsIsAlive(selected_eid)) {
            text("dead entity")
        } else {
            show_body = true
        }

        if (show_body) {
        // One capture around the whole body: every widget below writes straight into the
        // component storage, so the panel compares the entity's components before and after it
        // drew them and records the step when the value is released. That covers adding,
        // removing and editing a value with the same mechanism, and a drag is one step.
        UndoRedo::BeginPanelEdit(selected_eid, IsAnyItemActive() || IsLabelDragActive())

        text("Entity [{Ecs::EcsRaw(selected_eid):d}]")
        let parent = ParentOf(selected_eid)
        if (parent == ECS_NULL_ENTITY) {
            text("Parent: (none)")
        } else {
            text("Parent: [{Ecs::EcsRaw(parent):d}]")
        }

        // ---- COMPONENT SEARCH ----
        text_filter(W_FILTER, "Search", 200f)

        separator()

        for (i in range(length(g_ecs_catalog))) {
            let info & = unsafe(g_ecs_catalog[i])
            if (info.hidden || !info.has(selected_eid) || !passes_filter(W_FILTER, info.name)) {
                continue
            }

            let key = "{Ecs::EcsRaw(selected_eid)}_{info.name}"
            with_id(key) {
                // The removal control belongs on the component header line, not in a row of
                // its own: a tree node (not `collapsing_header`) leaves the cursor on the
                // header so the button can be placed at the right edge of that same line.
                // `FramePadding` makes an unframed node as tall as a widget row; without it the
                // collapsed header is just the text height and the Remove button stands taller
                // than the component it belongs to.
                let opened = tree_node_ex(g_component_nodes[key],
                                          (text = info.name,
                                           flags = ImGuiTreeNodeFlags.DefaultOpen | ImGuiTreeNodeFlags.FramePadding))
                same_line(g_component_same_line[key])
                assume style = GetStyle()
                let remove_w = CalcTextSize("Remove").x + style.FramePadding.x * 2.0f
                SetCursorPosX(GetCursorPosX() + GetContentRegionAvail().x - remove_w)
                if (button(BT_REMOVE_CMP, (text = "Remove", size = float2(remove_w, 0.0f)))) {
                    g_pending_remove = info.name
                }
                if (opened) {
                    separator(g_component_separator[key])
                    DrawCatalogComponent(i, selected_eid)
                    tree_pop()
                }
            }
        }

        // The model pointers are resolved by the editor, not by the render pass: a material
        // picked in this panel is applied here, and an unchanged model costs one comparison.
        Model::ApplyToEntity(selected_eid, false)

        if (empty(g_pending_remove)) {
            AddComponent(selected_eid)
        } else {
            RemoveInspectorComponent(selected_eid, g_pending_remove)
            g_pending_remove = ""
            clear_inspector_states()
        }

        UndoRedo::EndPanelEdit(IsAnyItemActive() || IsLabelDragActive())
        }
    }
}

// ---------------------------------------------------------------------
// Removing a component: the catalog row's `remove` queues the change, and the
// commit at the end applies it.
// ---------------------------------------------------------------------
def private RemoveInspectorComponent(target_eid : EntityId; name : string) {
    let index = EcsComponentIndexByName(name)
    if (index < 0) {
        return
    }
    let info & = unsafe(g_ecs_catalog[index])
    if (!info.has(target_eid)) {
        return
    }
    info.remove(target_eid)
    commit()
}

// ---------------------------------------------------------------------
// Popup "Add component"
// ---------------------------------------------------------------------
// Per-row ToggleState: the `[widget]` macro auto-declares only singletons, so rows drawn
// in a loop keep their state in an explicit table (as SH_ROW in selectable_hover.rst).
var g_add_cmp_rows : table<string; ToggleState>

def private AddComponent(target_eid : EntityId) {
    if (button(ADD_CMP, (text = "Add component"))) {
        clear(g_add_cmp_rows)
        ADD_CMP_POPUP.pending_open = true
    }

    popup(ADD_CMP_POPUP, (text = "Add component", flags = ImGuiWindowFlags.None)) {
        // Same filter as the inspector body (text_filter + passes_filter).
        text_filter(W_ADD_CMP_FILTER, "Search", 220f)
        separator()

        child(ADD_CMP_LIST, (text = "child", size = float2(250f, 300f),
         child_flags = ImGuiChildFlags.AutoResizeY, window_flags = ImGuiWindowFlags.None)) {
            var shown = 0
            for (i in range(length(g_ecs_catalog))) {
                let info & = unsafe(g_ecs_catalog[i])
                if (!info.addable || info.hidden) {
                    continue
                }
                if (!passes_filter(W_ADD_CMP_FILTER, info.name)) {
                    continue
                }
                shown++
                if (selectable(g_add_cmp_rows[info.name], (text = info.name))) {
                    info.add(target_eid)
                    commit()
                    ADD_CMP_POPUP.pending_close = true
                }
            }
            if (shown == 0) {
                text("No matches")
            }
        }
    }
}
// ---------------------------------------------------------------------
// Field annotations the inspector understands (3rd argument of apply):
//   @hide            - the field is not drawn;
//   @min / @max      - value bounds (either one alone is enough);
//   @speed = 0.1     - drag widget step;
//   @readonly        - the value is shown as text, not editable;
//   @asset = "kind:ext" - the field is drawn by the asset picker: a string holds a path,
//                        a uint64 holds an asset uid (see tryengine/content/AssetKind and
//                        tryeditor/panels/assets/AssetPicker);
//   @color           - a packed ubyte4/ubyte3 is drawn as a colour picker instead of sliders.
// ---------------------------------------------------------------------
struct FieldUi {
    hidden     : bool
    readonly   : bool
    color      : bool
    asset      : AssetFieldInfo
    has_min    : bool
    has_max    : bool
    min_value  : double
    max_value  : double
    speed      : float
}

def private annotation_number(data : RttiValue; var out : double&) : bool {
    if (data is tFloat) {
        out = double(data as tFloat)
        return true
    } elif (data is tDouble) {
        out = data as tDouble
        return true
    } elif (data is tInt) {
        out = double(data as tInt)
        return true
    } elif (data is tInt64) {
        out = double(data as tInt64)
        return true
    } elif (data is tUInt64) {
        out = double(data as tUInt64)
        return true
    }
    return false
}

def private parse_field_ui(annotations : array<tuple<name : string; data : RttiValue>>) : FieldUi {
    var ui : FieldUi
    ui.asset = ParseAssetField(annotations)
    var has_min = false
    var has_max = false
    for (ann in annotations) {
        if (ann.name == "hide") {
            ui.hidden = ann.data is tBool ? (ann.data as tBool) : true
        } elif (ann.name == "color") {
            ui.color = true
        } elif (ann.name == "readonly") {
            ui.readonly = ann.data is tBool ? (ann.data as tBool) : true
        } elif (ann.name == "speed") {
            var v : double
            if (annotation_number(ann.data, v)) {
                ui.speed = float(v)
            }
        } elif (ann.name == "min") {
            var v : double
            if (annotation_number(ann.data, v)) {
                has_min = true
                ui.min_value = v
            }
        } elif (ann.name == "max") {
            var v : double
            if (annotation_number(ann.data, v)) {
                has_max = true
                ui.max_value = v
            }
        }
    }
    ui.has_min = has_min
    ui.has_max = has_max
    return <- ui
}

//! Text representation of a value - for @readonly fields and unsupported types.
def private value_text(ptr : void?; type_name : string) : string {
    if (ptr == null) {
        return "<null>"
    }
    unsafe {
        if (type_name == "float") return "{*reinterpret<float?>(ptr)}"
        elif (type_name == "double") return "{*reinterpret<double?>(ptr)}"
        elif (type_name == "int") return "{*reinterpret<int?>(ptr):d}"
        elif (type_name == "uint") return "{*reinterpret<uint?>(ptr):d}"
        elif (type_name == "int8") return "{*reinterpret<int8?>(ptr):d}"
        elif (type_name == "uint8") return "{*reinterpret<uint8?>(ptr):d}"
        elif (type_name == "int16") return "{*reinterpret<int16?>(ptr):d}"
        elif (type_name == "uint16") return "{*reinterpret<uint16?>(ptr):d}"
        elif (type_name == "int64") return "{*reinterpret<int64?>(ptr):d}"
        elif (type_name == "uint64") return "{*reinterpret<uint64?>(ptr):d}"
        elif (type_name == "bool") return "{*reinterpret<bool?>(ptr)}"
        elif (type_name == "string") return "*reinterpret<string?>(ptr)"
        elif (type_name == "float2") return "{*reinterpret<float2?>(ptr)}"
        elif (type_name == "float3") return "{*reinterpret<float3?>(ptr)}"
        elif (type_name == "float4") return "{*reinterpret<float4?>(ptr)}"
        elif (type_name == "int2") {
            let v = *reinterpret<int2?>(ptr)
            return "{v.x:d} {v.y:d}"
        } elif (type_name == "int3") {
            let v = *reinterpret<int3?>(ptr)
            return "{v.x:d} {v.y:d} {v.z:d}"
        } elif (type_name == "int4") {
            let v = *reinterpret<int4?>(ptr)
            return "{v.x:d} {v.y:d} {v.z:d} {v.w:d}"
        } elif (type_name == "uint2") {
            let v = *reinterpret<uint2?>(ptr)
            return "{v.x:d} {v.y:d}"
        } elif (type_name == "uint3") {
            let v = *reinterpret<uint3?>(ptr)
            return "{v.x:d} {v.y:d} {v.z:d}"
        } elif (type_name == "uint4") {
            let v = *reinterpret<uint4?>(ptr)
            return "{v.x:d} {v.y:d} {v.z:d} {v.w:d}"
        }
    }
    return "<{type_name}>"
}

// ---------------------------------------------------------------------
// @min/@max bounds. The ImGui wrapper edit_drag_scalar accepts bounds only as a
// pair (v_min != v_max), and Ctrl+Click input ignores them entirely, so a changed
// value is clamped here. Only a real edit is clamped: a loaded value outside the
// range is left alone.
// ---------------------------------------------------------------------
def private clamp_signed(var v : int64&; ui : FieldUi) {
    if (ui.has_min && v < int64(ui.min_value)) {
        v = int64(ui.min_value)
    }
    if (ui.has_max && v > int64(ui.max_value)) {
        v = int64(ui.max_value)
    }
}

def private clamp_unsigned(var v : uint64&; ui : FieldUi) {
    if (ui.has_min) {
        let lo = ui.min_value > 0.0lf ? uint64(ui.min_value) : 0ul
        if (v < lo) {
            v = lo
        }
    }
    if (ui.has_max) {
        let hi = ui.max_value > 0.0lf ? uint64(ui.max_value) : 0ul
        if (v > hi) {
            v = hi
        }
    }
}

def private clamp_number(ptr : void?; type_name : string; ui : FieldUi) {
    if (ptr == null || !(ui.has_min || ui.has_max)) {
        return
    }
    unsafe {
        if (type_name == "float") {
            var v = *reinterpret<float?>(ptr)
            if (ui.has_min && v < float(ui.min_value)) { v = float(ui.min_value) }
            if (ui.has_max && v > float(ui.max_value)) { v = float(ui.max_value) }
            *reinterpret<float?>(ptr) = v
        } elif (type_name == "double") {
            var v = *reinterpret<double?>(ptr)
            if (ui.has_min && v < ui.min_value) { v = ui.min_value }
            if (ui.has_max && v > ui.max_value) { v = ui.max_value }
            *reinterpret<double?>(ptr) = v
        } elif (type_name == "int") {
            var v = int64(*reinterpret<int?>(ptr))
            clamp_signed(v, ui)
            *reinterpret<int?>(ptr) = int(v)
        } elif (type_name == "uint") {
            var v = uint64(*reinterpret<uint?>(ptr))
            clamp_unsigned(v, ui)
            *reinterpret<uint?>(ptr) = uint(v)
        } elif (type_name == "int8") {
            var v = int64(*reinterpret<int8?>(ptr))
            clamp_signed(v, ui)
            *reinterpret<int8?>(ptr) = int8(v)
        } elif (type_name == "uint8") {
            var v = uint64(*reinterpret<uint8?>(ptr))
            clamp_unsigned(v, ui)
            *reinterpret<uint8?>(ptr) = uint8(v)
        } elif (type_name == "int16") {
            var v = int64(*reinterpret<int16?>(ptr))
            clamp_signed(v, ui)
            *reinterpret<int16?>(ptr) = int16(v)
        } elif (type_name == "uint16") {
            var v = uint64(*reinterpret<uint16?>(ptr))
            clamp_unsigned(v, ui)
            *reinterpret<uint16?>(ptr) = uint16(v)
        } elif (type_name == "int64") {
            var v = *reinterpret<int64?>(ptr)
            clamp_signed(v, ui)
            *reinterpret<int64?>(ptr) = v
        } elif (type_name == "uint64") {
            var v = *reinterpret<uint64?>(ptr)
            clamp_unsigned(v, ui)
            *reinterpret<uint64?>(ptr) = v
        }
    }
}

//! How an asset reads to a human: the path for an authoritative file, `guid:<id>` for a
//! derived one.
def private AssetLabel(uid : uint64) : string {
    if (uid == 0ul) {
        return "(none)"
    }
    let ref = AssetRefOf(uid)
    if (!empty(ref)) {
        return ref
    }
    return "{uid:d}"
}

// ---------------------------------------------------------------------
// Row layout: [label][widget][value box]. The label never moves, the value box is pinned to
// the right edge of the panel, and the widget absorbs the difference — narrowing the panel
// shortens the slider instead of pushing the number out of view. Dragging the label changes
// a numeric value the same way the slider does, so a field can be nudged without grabbing
// the bar.
// ---------------------------------------------------------------------
struct private RowBox {
    start_x  : float
    avail    : float
    label_w  : float
    value_w  : float
    widget_w : float
}

struct private LabelDrag {
    active : bool
    acc    : float
}

let private kValueBoxWidth : float = 72.0f
let private kRowGap : float = 6.0f

var private g_row_label : table<string; NarrativeState>
var private g_row_same : table<string; EmptyMarkerState>
var private g_row_value_same : table<string; EmptyMarkerState>
var private g_row_combo : table<string; ComboState>
var private g_row_drag : table<string; LabelDrag>
var private g_row_text : table<string; NarrativeState>
var private g_row_buttons : table<string; EmptyMarkerState>
var private g_row_second : table<string; EmptyMarkerState>

def private RowLabelWidth(avail : float) : float {
    return clamp(avail * 0.42f, 72.0f, 210.0f)
}

//! Cuts the text to the column width: a long field name ends in `...` instead of shifting the
//! row, so rows stay aligned and the value box never leaves the panel.
def private EllipsizeText(text : string; max_w : float) : string {
    if (max_w <= 0.0f || CalcTextSize(text).x <= max_w) {
        return text
    }
    let dots_w = CalcTextSize("...").x
    var lo = 0
    var hi = length(text)
    while (lo < hi) {
        let mid = (lo + hi + 1) / 2
        if (CalcTextSize(slice(text, 0, mid)).x + dots_w <= max_w) {
            lo = mid
        } else {
            hi = mid - 1
        }
    }
    return "{slice(text, 0, lo)}..."
}

def private BeginRow(id_key : string; caption : string; draggable : bool; column_w : float) : RowBox {
    var row : RowBox
    row.start_x = GetCursorPosX()
    row.avail = max(GetContentRegionAvail().x, 1.0f)
    row.value_w = kValueBoxWidth
    // The column comes from the longest field name of the block, so a short name sits next to
    // its widget instead of a fixed 40% away from it.
    row.label_w = clamp(column_w > 0.0f ? column_w : RowLabelWidth(row.avail), 48.0f, row.avail * 0.55f)
    row.widget_w = max(row.avail - row.label_w - row.value_w - kRowGap * 2.0f, 36.0f)
    text(g_row_label[id_key], (text = EllipsizeText(caption, row.label_w - kRowGap)))
    if (draggable) {
        if (IsItemHovered()) {
            SetMouseCursor(ImGuiMouseCursor.ResizeEW)
            if (IsMouseClicked(ImGuiMouseButton.Left)) {
                g_row_drag[id_key].active = true
                g_row_drag[id_key].acc = 0.0f
            }
        }
        if (g_row_drag[id_key].active) {
            if (!IsMouseDown(ImGuiMouseButton.Left)) {
                g_row_drag[id_key].active = false
            } else {
                g_row_drag[id_key].acc += GetIO().MouseDelta.x
            }
        }
    }
    same_line(g_row_same[id_key], (offset_from_start_x = row.start_x + row.label_w))
    return row
}

//! Horizontal travel of a label drag since the previous frame; 0 when the label is not held.
def private TakeDragPixels(id_key : string) : float {
    if (!g_row_drag[id_key].active) {
        return 0.0f
    }
    let pixels = g_row_drag[id_key].acc
    g_row_drag[id_key].acc = 0.0f
    return pixels
}

//! Whole steps of a label drag for an integer field: the fractional part stays pending, so a
//! slow drag still moves the value instead of being rounded away every frame.
def private TakeDragSteps(id_key : string; speed : float) : int {
    if (!g_row_drag[id_key].active || speed <= 0.0f) {
        return 0
    }
    let steps = int(g_row_drag[id_key].acc * speed)
    if (steps != 0) {
        g_row_drag[id_key].acc -= float(steps) / speed
    }
    return steps
}

//! A held row label is not an ImGui item, so `IsAnyItemActive` never sees it; the undo capture
//! has to know about it too, or a label drag would be recorded frame by frame.
def private IsLabelDragActive() : bool {
    for (drag in values(g_row_drag)) {
        if (drag.active) {
            return true
        }
    }
    return false
}

def private BeginValueBox(id_key : string; row : RowBox) {
    same_line(g_row_value_same[id_key], (offset_from_start_x = row.start_x + row.avail - row.value_w))
}

//! Applies a label drag to the value. The scalar widgets already clamp after a real edit, and
//! this is a real edit: a dragged value cannot leave `@min`/`@max` either.
def private NudgeScalar(ptr : void?; type_name : string; delta : float; ui : FieldUi) {
    if (ptr == null || delta == 0.0f) {
        return
    }
    unsafe {
        if (type_name == "float") {
            *reinterpret<float?>(ptr) = *reinterpret<float?>(ptr) + delta
        } elif (type_name == "double") {
            *reinterpret<double?>(ptr) = *reinterpret<double?>(ptr) + double(delta)
        } elif (type_name == "int") {
            *reinterpret<int?>(ptr) = *reinterpret<int?>(ptr) + int(delta)
        } elif (type_name == "uint") {
            let v = int64(*reinterpret<uint?>(ptr)) + int64(delta)
            *reinterpret<uint?>(ptr) = uint(max(v, 0l))
        } elif (type_name == "int8") {
            *reinterpret<int8?>(ptr) = int8(int(*reinterpret<int8?>(ptr)) + int(delta))
        } elif (type_name == "uint8") {
            let v = int64(*reinterpret<uint8?>(ptr)) + int64(delta)
            *reinterpret<uint8?>(ptr) = uint8(max(v, 0l))
        } elif (type_name == "int16") {
            *reinterpret<int16?>(ptr) = int16(int(*reinterpret<int16?>(ptr)) + int(delta))
        } elif (type_name == "uint16") {
            let v = int64(*reinterpret<uint16?>(ptr)) + int64(delta)
            *reinterpret<uint16?>(ptr) = uint16(max(v, 0l))
        } elif (type_name == "int64") {
            *reinterpret<int64?>(ptr) = *reinterpret<int64?>(ptr) + int64(delta)
        } elif (type_name == "uint64") {
            let v = int64(*reinterpret<uint64?>(ptr)) + int64(delta)
            *reinterpret<uint64?>(ptr) = uint64(max(v, 0l))
        }
    }
    clamp_number(ptr, type_name, ui)
}

//! Slider-or-drag plus the editable value box at the right edge. `has_bounds` turns the widget
//! into a real slider: an unbounded value has no ends, and a slider with invented bounds lies
//! about its range.
def private DrawNumericBody(var ptr : auto(T)?; row : RowBox; id_key : string; speed : float;
                            has_bounds : bool; lo : T; hi : T; format : string) {
    // Arguments are written in declaration order: a named tuple inside a generic is expanded
    // positionally, and a skipped bound would put `format` into `v_min`.
    if (has_bounds) {
        // Bounded: the bar travels the shader/author range and the number stays at the right
        // edge, where it is also the place to type an exact value.
        with_item_width(row.widget_w) {
            unsafe {
                edit_slider_scalar(ptr, (id = "numeric", text = "##numeric", v_min = lo, v_max = hi, format = format))
            }
        }
        BeginValueBox(id_key, row)
        with_item_width(row.value_w) {
            unsafe {
                edit_input_scalar(ptr, (id = "numeric_value", text = "##numeric_value", step = default<T>,
                                        step_fast = default<T>, format = format))
            }
        }
    } else {
        // Unbounded: a slider would invent its ends, and the value is a field to type in, not
        // a bar. InputScalar draws its text left-aligned (DragScalar centers it), which is how
        // every other field in the panel reads; the label drag still nudges the value.
        with_item_width(row.avail - row.label_w) {
            unsafe {
                edit_input_scalar(ptr, (id = "numeric", text = "##numeric", step = default<T>,
                                        step_fast = default<T>, format = format))
            }
        }
    }
}

//! Vector types the Inspector draws as one row: 2..4 components of float, int, uint or ubyte.
//! Zero for everything else, including the 64-bit scalars whose names end in a digit too.
def private VectorCount(type_name : string) : int {
    var base = ""
    if (starts_with(type_name, "float")) {
        base = "float"
    } elif (starts_with(type_name, "ubyte")) {
        base = "ubyte"
    } elif (starts_with(type_name, "uint")) {
        base = "uint"
    } elif (starts_with(type_name, "int")) {
        base = "int"
    } else {
        return 0
    }
    let digits = slice(type_name, length(base), length(type_name))
    if (digits == "2") {
        return 2
    }
    if (digits == "3") {
        return 3
    }
    if (digits == "4") {
        return 4
    }
    return 0
}

//! One axis of a vector field as a number, so the label drag can move every axis by one step of
//! the same size. Components are packed C structs, so the stride is the component type's size.
def private VectorComponent(ptr : void?; type_name : string; index : int) : double {
    let stride = starts_with(type_name, "ubyte") ? 1ul : 4ul
    unsafe {
        let at = reinterpret<uint64>(ptr) + uint64(index) * stride
        if (starts_with(type_name, "float")) {
            return double(*reinterpret<float?>(at))
        } elif (starts_with(type_name, "ubyte")) {
            return double(*reinterpret<uint8?>(at))
        } elif (starts_with(type_name, "uint")) {
            return double(*reinterpret<uint?>(at))
        }
        return double(*reinterpret<int?>(at))
    }
}

def private SetVectorComponent(ptr : void?; type_name : string; index : int; value : double) {
    let stride = starts_with(type_name, "ubyte") ? 1ul : 4ul
    unsafe {
        let at = reinterpret<uint64>(ptr) + uint64(index) * stride
        if (starts_with(type_name, "float")) {
            *reinterpret<float?>(at) = float(value)
        } elif (starts_with(type_name, "ubyte")) {
            *reinterpret<uint8?>(at) = uint8(clamp(round(value), 0.0lf, 255.0lf))
        } elif (starts_with(type_name, "uint")) {
            *reinterpret<uint?>(at) = uint(max(round(value), 0.0lf))
        } else {
            *reinterpret<int?>(at) = int(round(value))
        }
    }
}

//! Shifts every axis of a vector field by the same amount: that is how a label drag edits a
//! uniform box or a tiling pair, and it keeps the shape of a vector that is not uniform to
//! begin with. Each axis is clamped to the field's own `@min`/`@max`, so the drag cannot leave
//! the annotated range even where the per-axis widgets would allow it.
def private ShiftVector(ptr : void?; type_name : string; delta : double; ui : FieldUi) {
    if (delta == 0.0lf) {
        return
    }
    for (i in range(VectorCount(type_name))) {
        var value = VectorComponent(ptr, type_name, i) + delta
        if (ui.has_min) {
            value = max(value, ui.min_value)
        }
        if (ui.has_max) {
            value = min(value, ui.max_value)
        }
        SetVectorComponent(ptr, type_name, i, value)
    }
}

//! Label drag on a vector row: the whole vector moves by the same step, so a uniform box or a
//! tiling pair is edited in one gesture. A float axis follows the pixels directly, an integer
//! axis takes whole steps (the remainder stays pending), exactly like the scalar rows.
def private DragVector(ptr : void?; type_name : string; id_key : string; speed : float; ui : FieldUi) {
    if (starts_with(type_name, "float")) {
        let pixels = TakeDragPixels(id_key)
        if (pixels != 0.0f) {
            ShiftVector(ptr, type_name, double(pixels * speed), ui)
        }
    } else {
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            ShiftVector(ptr, type_name, double(steps), ui)
        }
    }
}

//! The enum combo: the stored value is an integer, the label is its name. `read`/`write` come
//! from the field schema, so a component enum of any representation (int8, uint, ...) works.
def private DrawEnumBody(field : InspectField; ptr : void?; row : RowBox; id_key : string) {
    let current = field.enum_read(ptr)
    var index = 0
    var found = false
    for (i in range(length(field.enum_values))) {
        if (field.enum_values[i] == current) {
            index = i
            found = true
        }
    }
    g_row_combo[id_key].value = found ? index : 0
    with_item_width(row.avail - row.label_w) {
        if (combo(g_row_combo[id_key], (text = "##enum", items = field.enum_names))) {
            let next = g_row_combo[id_key].value
            if (next >= 0 && next < length(field.enum_values)) {
                field.enum_write(ptr, field.enum_values[next])
            }
        }
    }
}

//! 0..1 picker channel to one stored byte, rounded so the picked colour round-trips.
def private PackColorByte(value : float) : int {
    let v = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value)
    return int(v * 255.0f + 0.5f)
}

//! A field with @asset = "kind:ext": a string holds a path and is edited by input_text, a
//! uint64 holds a uid from the sidecar file and is chosen only by the picker (nobody types
//! the number by hand). The picker button is pinned to the right edge: a long path is cut
//! with `...` instead of pushing the button out of the panel.
def private DrawAssetRow(ptr : void?; type_name : string; display_name : string; id_key : string; ui : FieldUi; column_w : float) {
    if (ptr == null) {
        return
    }
    if (type_name != "string" && type_name != "uint64") {
        text("{display_name}: @asset needs a string or uint64 field, not {type_name}")
        return
    }

    // A material is offered only for meshes that have every attribute its shader reads.
    // Other asset references are not filtered.
    var mesh_guid = 0ul
    if (ui.asset.ext == ".mat" && EcsIsAlive(selected_eid)) {
        var model : ModelRender = ModelRender()
        if (EcsTryGet(selected_eid, type<ModelRender>, model)) {
            mesh_guid = model.mesh
        }
    }

    let row = BeginRow(id_key, display_name, false, column_w)
    let gap = GetStyle().ItemSpacing.x
    let button_w = 30.0f
    let clear_w = 24.0f

    if (type_name == "uint64") {
        unsafe {
            var uid_ptr = reinterpret<uint64?>(ptr)
            let current_uid = *uid_ptr
            let clear_span = current_uid != 0ul ? clear_w + gap : 0.0f
            let buttons_w = button_w + clear_span
            let value_w = max(row.avail - row.label_w - buttons_w - gap, 40.0f)
            text(g_row_text[id_key], (text = EllipsizeText(AssetLabel(current_uid), value_w)))
            same_line(g_row_buttons[id_key], (offset_from_start_x = row.start_x + row.avail - buttons_w))
            if (button(BT_ASSET_OPEN, (text = "...", size = float2(button_w, 0.0f)))) {
                OpenAssetPicker(ui.asset, display_name, AssetLabel(current_uid), id_key, mesh_guid,
                                ui.asset.ext == ".mat")
            }
            if (current_uid != 0ul) {
                same_line(g_row_second[id_key], (spacing = gap))
                if (button(BT_ASSET_CLEAR_CURRENT, (text = "X", size = float2(clear_w, 0.0f)))) {
                    *uid_ptr = 0ul
                }
            }
            if (DrawAssetPickerPopup(id_key)) {
                let picked = AssetPickerSelectionGuid()
                if (picked != 0ul) {
                    *uid_ptr = picked
                }
            }
        }
        return
    }

    unsafe {
        var path_ptr = reinterpret<string?>(ptr)
        let current_val = *path_ptr
        if (!key_exists(W_STRING, id_key) || W_STRING[id_key].value != current_val) {
            init_input_text(W_STRING[id_key], current_val)
        }
        with_item_width(max(row.avail - row.label_w - button_w - gap, 40.0f)) {
            if (input_text(W_STRING[id_key], (text = "##asset_path", flags = ImGuiInputTextFlags.None))) {
                *path_ptr = W_STRING[id_key].value
            }
        }
        same_line(g_row_buttons[id_key], (offset_from_start_x = row.start_x + row.avail - button_w))
        if (button(BT_ASSET_OPEN, (text = "...", size = float2(button_w, 0.0f)))) {
            OpenAssetPicker(ui.asset, display_name, current_val, id_key, mesh_guid, ui.asset.ext == ".mat")
        }
        if (DrawAssetPickerPopup(id_key)) {
            let picked = AssetPickerSelection()
            *path_ptr = picked
            init_input_text(W_STRING[id_key], picked)
        }
    }
}

//! One field row: the label, the widget for its type and, for scalars, the value box.
def private DrawLeafRow(ptr : void?; field : InspectField; ui : FieldUi; id_key : string; column_w : float) {
    if (ptr == null) {
        return
    }
    let type_name = field.typeName
    let display_name = field.name

    if (ui.asset.has) {
        if (!empty(ui.asset.error)) {
            text("{display_name}: {ui.asset.error}")
        } else {
            DrawAssetRow(ptr, type_name, display_name, id_key, ui, column_w)
        }
        return
    }

    if (ui.readonly) {
        let row = BeginRow(id_key, display_name, false, column_w)
        var shown = value_text(ptr, type_name)
        if (ui.asset.has && type_name == "uint64") {
            unsafe {
                shown = AssetLabel(*reinterpret<uint64?>(ptr))
            }
        }
        text(g_row_text[id_key], (text = EllipsizeText(shown, row.avail - row.label_w)))
        return
    }

    if (length(field.enum_names) > 0) {
        let row = BeginRow(id_key, display_name, false, column_w)
        DrawEnumBody(field, ptr, row, id_key)
        return
    }

    if (ui.color && (type_name == "ubyte4" || type_name == "ubyte3")) {
        let row = BeginRow(id_key, display_name, false, column_w)
        with_item_width(row.avail - row.label_w) {
        unsafe {
            if (type_name == "ubyte4") {
                var bytes = reinterpret<ubyte4?>(ptr)
                let current = *bytes
                var v = float4(float(current.x), float(current.y), float(current.z), float(current.w)) * (1.0f / 255.0f)
                if (edit_color_edit4(addr(v), (id = "color4", text = "##color4"))) {
                    *bytes = ubyte4(PackColorByte(v.x), PackColorByte(v.y), PackColorByte(v.z), PackColorByte(v.w))
                }
            } else {
                var bytes = reinterpret<ubyte3?>(ptr)
                let current = *bytes
                var v = float3(float(current.x), float(current.y), float(current.z)) * (1.0f / 255.0f)
                if (edit_color_edit3(addr(v), (id = "color3", text = "##color3"))) {
                    *bytes = ubyte3(PackColorByte(v.x), PackColorByte(v.y), PackColorByte(v.z))
                }
            }
        }
        }
        return
    }

    // A float vector takes the float step: its per-axis drags run at 0.01 per pixel too, and the
    // label drag has to move the row at the same pace.
    let speed = ui.speed > 0.0f ? ui.speed : (starts_with(type_name, "float") ? 0.01f : 1.0f)
    var has_bounds = ui.has_min && ui.has_max

    if (type_name == "float") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let pixels = TakeDragPixels(id_key)
        if (pixels != 0.0f) {
            NudgeScalar(ptr, type_name, pixels * speed, ui)
        }
        DrawNumericBody(unsafe(reinterpret<float?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? float(ui.min_value) : 0.0f, has_bounds ? float(ui.max_value) : 0.0f, "%.3f")
    } elif (type_name == "double") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let pixels = TakeDragPixels(id_key)
        if (pixels != 0.0f) {
            NudgeScalar(ptr, type_name, pixels * speed, ui)
        }
        DrawNumericBody(unsafe(reinterpret<double?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? ui.min_value : 0.0lf, has_bounds ? ui.max_value : 0.0lf, "%.3f")
    } elif (type_name == "int") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<int?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? int(ui.min_value) : 0, has_bounds ? int(ui.max_value) : 0, "%d")
    } elif (type_name == "uint") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<uint?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? uint(max(ui.min_value, 0.0lf)) : 0u,
                        has_bounds ? uint(max(ui.max_value, 0.0lf)) : 0u, "%u")
    } elif (type_name == "int8") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<int8?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? int8(ui.min_value) : int8(0), has_bounds ? int8(ui.max_value) : int8(0), "%d")
    } elif (type_name == "uint8") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<uint8?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? uint8(max(ui.min_value, 0.0lf)) : uint8(0),
                        has_bounds ? uint8(max(ui.max_value, 0.0lf)) : uint8(0), "%u")
    } elif (type_name == "int16") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<int16?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? int16(ui.min_value) : int16(0), has_bounds ? int16(ui.max_value) : int16(0), "%d")
    } elif (type_name == "uint16") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<uint16?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? uint16(max(ui.min_value, 0.0lf)) : uint16(0),
                        has_bounds ? uint16(max(ui.max_value, 0.0lf)) : uint16(0), "%u")
    } elif (type_name == "int64") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<int64?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? int64(ui.min_value) : 0l, has_bounds ? int64(ui.max_value) : 0l, "%lld")
    } elif (type_name == "uint64") {
        let row = BeginRow(id_key, display_name, true, column_w)
        let steps = TakeDragSteps(id_key, speed)
        if (steps != 0) {
            NudgeScalar(ptr, type_name, float(steps), ui)
        }
        DrawNumericBody(unsafe(reinterpret<uint64?>(ptr)), row, id_key, speed, has_bounds,
                        has_bounds ? uint64(max(ui.min_value, 0.0lf)) : 0ul,
                        has_bounds ? uint64(max(ui.max_value, 0.0lf)) : 0ul, "%llu")
    } elif (type_name == "bool") {
        let row = BeginRow(id_key, display_name, false, column_w)
        unsafe {
            W_BOOL[id_key].value = *reinterpret<bool?>(ptr)
            if (checkbox(W_BOOL[id_key], (text = "##bool"))) {
                *reinterpret<bool?>(ptr) = W_BOOL[id_key].value
            }
        }
    } elif (type_name == "string") {
        let row = BeginRow(id_key, display_name, false, column_w)
        unsafe {
            let current_val = *reinterpret<string?>(ptr)
            if (!key_exists(W_STRING, id_key) || W_STRING[id_key].value != current_val) {
                init_input_text(W_STRING[id_key], current_val)
            }
            with_item_width(row.avail - row.label_w) {
                if (input_text(W_STRING[id_key], (text = "##text", flags = ImGuiInputTextFlags.None))) {
                    *reinterpret<string?>(ptr) = W_STRING[id_key].value
                }
            }
        }
    } elif (type_name == "float2" || type_name == "float3" || type_name == "float4") {
        // One drag per axis, and the label drags them together: a single bar cannot show a
        // vector that is not uniform, and a range does not make one axis its handle.
        let row = BeginRow(id_key, display_name, true, column_w)
        DragVector(ptr, type_name, id_key, speed, ui)
        with_item_width(row.avail - row.label_w) {
            unsafe {
                if (type_name == "float2") {
                    edit_drag_float2(reinterpret<float2?>(ptr), (id = "vec2", text = "##vec2", speed = 0.01f))
                } elif (type_name == "float3") {
                    edit_drag_float3(reinterpret<float3?>(ptr), (id = "vec3", text = "##vec3", speed = 0.01f))
                } else {
                    edit_drag_float4(reinterpret<float4?>(ptr), (id = "vec4", text = "##vec4", speed = 0.01f))
                }
            }
        }
    } elif (type_name == "int2" || type_name == "int3" || type_name == "int4") {
        let row = BeginRow(id_key, display_name, true, column_w)
        DragVector(ptr, type_name, id_key, speed, ui)
        with_item_width(row.avail - row.label_w) {
            unsafe {
                if (type_name == "int2") {
                    edit_drag_int2(reinterpret<int2?>(ptr), (id = "ivec2", text = "##ivec2", speed = 1.0f))
                } elif (type_name == "int3") {
                    edit_drag_int3(reinterpret<int3?>(ptr), (id = "ivec3", text = "##ivec3", speed = 1.0f))
                } else {
                    edit_drag_int4(reinterpret<int4?>(ptr), (id = "ivec4", text = "##ivec4", speed = 1.0f))
                }
            }
        }
    } elif (VectorCount(type_name) > 0) {
        // uint and ubyte vectors have no widget in dasImgui: the value is read-only text, and
        // the label drag is what edits it.
        let row = BeginRow(id_key, display_name, true, column_w)
        DragVector(ptr, type_name, id_key, speed, ui)
        text(g_row_text[id_key], (text = EllipsizeText(value_text(ptr, type_name), row.avail - row.label_w)))
    } elif (type_name == "float3x3" || type_name == "float3x4" || type_name == "float4x4") {
        let row = BeginRow(id_key, display_name, false, column_w)
        text(g_row_text[id_key], (text = "matrix editing is not implemented yet"))
    } elif (ends_with(type_name, "?")) {
        let row = BeginRow(id_key, display_name, false, column_w)
        text(g_row_text[id_key], (text = EllipsizeText(value_text(ptr, type_name), row.avail - row.label_w)))
    } else {
        let row = BeginRow(id_key, display_name, false, column_w)
        text(g_row_text[id_key], (text = "no editor for type {type_name}"))
    }
}

// ---------------------------------------------------------------------
// Struct field schema: names, types, offsets and annotations come from the apply
// schema the component registered in the catalog; values are read and written
// through the pointer at the schema offset.
// ---------------------------------------------------------------------
//! True when the catalog holds a schema for this struct name. A nested struct is drawn only
//! when it is a component (or script) type itself, because the catalog is where schemas live.
def private HasSchema(type_name : string) : bool {
    return EcsComponentIndexByName(type_name) >= 0
}

//! Draws the fields of the catalog row `schema_index` at `ptr`, one widget per field.
def private draw_struct_fields(ptr : void?; schema_index : int; id_prefix : string) {
    if (ptr == null) {
        return
    }
    if (schema_index < 0) {
        text("no inspector schema")
        return
    }

    // `InspectField` carries the enum accessors as lambdas, so both filling the schema and
    // releasing it are unsafe: the panel reads raw storage the catalog handed it.
    unsafe {
        var inscope fields : array<InspectField>
        let info & = g_ecs_catalog[schema_index]
        info.schema(fields)

        // One label column per block: the longest name, not a fixed fraction of the panel, so
        // a short name does not sit half a row away from its widget.
        var column_w = 0.0f
        for (field in fields) {
            column_w = max(column_w, CalcTextSize(field.name).x)
        }
        column_w = clamp(column_w + 14.0f, 48.0f, 200.0f)

        for (field in fields) {
            var ui = parse_field_ui(field.annotations)
            if (ui.hidden) {
                continue
            }
            let field_ptr = reinterpret<void?>(reinterpret<uint64>(ptr) + field.offset)
            draw_schema_field(field_ptr, field, ui, id_prefix, column_w)
        }
    }
}

//! One field by its apply-schema description: a widget, a nested struct or read-only text.
def private draw_schema_field(ptr : void?; field : InspectField; ui : FieldUi; id_prefix : string; column_w : float) {
    with_id(field.name) {
        let id_key = "{id_prefix}_{field.name}"
        if (HasSchema(field.typeName)) {
            tree_node(BASIC_TREE, (text = field.name, flags = ImGuiTreeNodeFlags.DefaultOpen)) {
                draw_struct_fields(ptr, EcsComponentIndexByName(field.typeName), id_key)
            }
        } else {
            DrawLeafRow(ptr, field, ui, id_key, column_w)
        }
    }
}
