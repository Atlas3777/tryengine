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

// Last entity the panel drew, so per-entity widget state is dropped when the selection moves.
var last_selected_eid : EntityId = INVALID_ENTITY_ID

def clear_inspector_states() {
    clear(W_BOOL)
    clear(W_STRING)
    clear(g_component_nodes)
    clear(g_component_same_line)
    clear(g_component_separator)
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
    state.buffer[len] = 0u8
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
        // drew them and records one undo step when they differ. That covers adding,
        // removing and editing a value with the same mechanism.
        UndoRedo::BeginPanelEdit(selected_eid)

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

        UndoRedo::EndPanelEdit()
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

//! A field with @asset = "kind:ext": a string holds a path and is edited by input_text, a
//! uint64 holds a uid from the sidecar file and is chosen only by the picker (nobody types
//! the number by hand).
def private draw_asset_field(ptr : void?; type_name : string; display_name : string; id_key : string; ui : FieldUi) {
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

    if (type_name == "uint64") {
        unsafe {
            var uid_ptr = reinterpret<uint64?>(ptr)
            if (ui.readonly) {
                text("{display_name}: {AssetLabel(*uid_ptr)}")
                return
            }

            let current_uid = *uid_ptr
            text("{display_name}: {AssetLabel(current_uid)}")
            same_line()
            if (button(BT_ASSET_OPEN, (text = "...", size = float2(30.0f, 0.0f)))) {
                OpenAssetPicker(ui.asset, display_name, AssetLabel(current_uid), id_key, mesh_guid,
                                ui.asset.ext == ".mat")
            }
            same_line()
            if (current_uid != 0ul && button(BT_ASSET_CLEAR_CURRENT, (text = "X", size = float2(24.0f, 0.0f)))) {
                *uid_ptr = 0ul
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
        if (ui.readonly) {
            text("{display_name}: {*path_ptr}")
            return
        }

        let current_val = *path_ptr
        if (!key_exists(W_STRING, id_key) || W_STRING[id_key].value != current_val) {
            init_input_text(W_STRING[id_key], current_val)
        }
        if (button(BT_ASSET_OPEN, (text = "...", size = float2(30.0f, 0.0f)))) {
            OpenAssetPicker(ui.asset, display_name, current_val, id_key, mesh_guid, ui.asset.ext == ".mat")
        }
        same_line()
        if (input_text(W_STRING[id_key], (text = display_name, flags = ImGuiInputTextFlags.None))) {
            *path_ptr = W_STRING[id_key].value
        }
        if (DrawAssetPickerPopup(id_key)) {
            let picked = AssetPickerSelection()
            *path_ptr = picked
            init_input_text(W_STRING[id_key], picked)
        }
    }
}

//! 0..1 picker channel to one stored byte, rounded so the picked colour round-trips.
def private PackColorByte(value : float) : int {
    let v = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value)
    return int(v * 255.0f + 0.5f)
}

//! One field widget by its daslang type name (taken from the apply schema).
def private draw_leaf(ptr : void?; type_name : string; display_name : string; id_key : string; ui : FieldUi) {
    if (ui.asset.has) {
        if (!empty(ui.asset.error)) {
            text("{display_name}: {ui.asset.error}")
        } else {
            draw_asset_field(ptr, type_name, display_name, id_key, ui)
        }
        return
    }

    if (ui.readonly) {
        text("{display_name}: {value_text(ptr, type_name)}")
    } elif (ui.color && (type_name == "ubyte4" || type_name == "ubyte3")) {
        unsafe {
            if (type_name == "ubyte4") {
                var bytes = reinterpret<ubyte4?>(ptr)
                let current = *bytes
                var v = float4(float(current.x), float(current.y), float(current.z), float(current.w)) * (1.0f / 255.0f)
                if (edit_color_edit4(addr(v), (id = "color4", text = display_name))) {
                    *bytes = ubyte4(PackColorByte(v.x), PackColorByte(v.y), PackColorByte(v.z), PackColorByte(v.w))
                }
            } else {
                var bytes = reinterpret<ubyte3?>(ptr)
                let current = *bytes
                var v = float3(float(current.x), float(current.y), float(current.z)) * (1.0f / 255.0f)
                if (edit_color_edit3(addr(v), (id = "color3", text = display_name))) {
                    *bytes = ubyte3(PackColorByte(v.x), PackColorByte(v.y), PackColorByte(v.z))
                }
            }
        }
    } elif (ends_with(type_name, "?")) {
        text("{display_name}: pointer {type_name}")
    } elif (type_name == "float") {
        let speed = ui.speed > 0.0f ? ui.speed : 0.01f
        unsafe {
            var changed = false
            if (ui.has_min && ui.has_max) {
                var lo = float(ui.min_value)
                var hi = float(ui.max_value)
                changed = edit_drag_scalar(reinterpret<float?>(ptr), (id = "drag_float", text = display_name, speed = speed, v_min = lo, v_max = hi))
            } else {
                changed = edit_drag_scalar(reinterpret<float?>(ptr), (id = "drag_float", text = display_name, speed = speed))
            }
            if (changed) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "double") {
        let speed = ui.speed > 0.0f ? ui.speed : 0.01f
        unsafe {
            if (edit_drag_scalar(reinterpret<double?>(ptr), (id = "drag_double", text = display_name, speed = speed))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "int") {
        let speed = ui.speed > 0.0f ? ui.speed : 1.0f
        unsafe {
            var changed = false
            if (ui.has_min && ui.has_max) {
                var lo = int(ui.min_value)
                var hi = int(ui.max_value)
                changed = edit_drag_scalar(reinterpret<int?>(ptr), (id = "drag_int", text = display_name, speed = speed, v_min = lo, v_max = hi))
            } else {
                changed = edit_drag_scalar(reinterpret<int?>(ptr), (id = "drag_int", text = display_name, speed = speed))
            }
            if (changed) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "uint") {
        unsafe {
            if (edit_drag_scalar(reinterpret<uint?>(ptr), (id = "drag_uint", text = display_name, speed = 1.0f))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "int8") {
        unsafe {
            if (edit_drag_scalar(reinterpret<int8?>(ptr), (id = "drag_int8", text = display_name, speed = 1.0f))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "uint8") {
        unsafe {
            if (edit_drag_scalar(reinterpret<uint8?>(ptr), (id = "drag_uint8", text = display_name, speed = 1.0f))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "int16") {
        unsafe {
            if (edit_drag_scalar(reinterpret<int16?>(ptr), (id = "drag_int16", text = display_name, speed = 1.0f))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "uint16") {
        unsafe {
            if (edit_drag_scalar(reinterpret<uint16?>(ptr), (id = "drag_uint16", text = display_name, speed = 1.0f))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "int64") {
        // ImGui's default format for 64-bit values is %lld/%llu. dasImgui substitutes
        // "%d"/"%u" and DragScalar then prints only the low 32 bits, so pass it explicitly.
        unsafe {
            if (edit_drag_scalar(reinterpret<int64?>(ptr), (id = "drag_int64", text = display_name, speed = 1.0f, v_min = 0l, v_max = 0l, format = "%lld"))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "uint64") {
        unsafe {
            if (edit_drag_scalar(reinterpret<uint64?>(ptr), (id = "drag_uint64", text = display_name, speed = 1.0f, v_min = 0ul, v_max = 0ul, format = "%llu"))) {
                clamp_number(ptr, type_name, ui)
            }
        }
    } elif (type_name == "float2") {
        unsafe {
            edit_drag_float2(reinterpret<float2?>(ptr), (id = "drag_float2", text = display_name, speed = 0.01f))
        }
    } elif (type_name == "float3") {
        unsafe {
            edit_drag_float3(reinterpret<float3?>(ptr), (id = "drag_float3", text = display_name, speed = 0.01f))
        }
    } elif (type_name == "float4") {
        unsafe {
            edit_drag_float4(reinterpret<float4?>(ptr), (id = "drag_float4", text = display_name, speed = 0.01f))
        }
    } elif (type_name == "int2") {
        unsafe {
            edit_drag_int2(reinterpret<int2?>(ptr), (id = "drag_int2", text = display_name, speed = 1.0f))
        }
    } elif (type_name == "int3") {
        unsafe {
            edit_drag_int3(reinterpret<int3?>(ptr), (id = "drag_int3", text = display_name, speed = 1.0f))
        }
    } elif (type_name == "int4") {
        unsafe {
            edit_drag_int4(reinterpret<int4?>(ptr), (id = "drag_int4", text = display_name, speed = 1.0f))
        }
    } elif (type_name == "bool") {
        unsafe {
            W_BOOL[id_key].value = *reinterpret<bool?>(ptr)
            if (checkbox(W_BOOL[id_key], (text = display_name))) {
                *reinterpret<bool?>(ptr) = W_BOOL[id_key].value
            }
        }
    } elif (type_name == "string") {
        unsafe {
            let current_val = *reinterpret<string?>(ptr)
            if (!key_exists(W_STRING, id_key) || W_STRING[id_key].value != current_val) {
                init_input_text(W_STRING[id_key], current_val)
            }
            if (input_text(W_STRING[id_key], (text = display_name, flags = ImGuiInputTextFlags.None))) {
                *reinterpret<string?>(ptr) = W_STRING[id_key].value
            }
        }
    } elif (type_name == "uint2" || type_name == "uint3" || type_name == "uint4") {
        // dasImgui has no uint-vector widgets; show the value as text.
        text("{display_name}: {value_text(ptr, type_name)}")
    } elif (type_name == "float3x3" || type_name == "float3x4" || type_name == "float4x4") {
        text("{display_name}: matrix editing is not implemented yet")
    } else {
        text("{display_name}: no editor for type {type_name}")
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

    var inscope fields : array<InspectField>
    let info & = unsafe(g_ecs_catalog[schema_index])
    info.schema(fields)

    for (field in fields) {
        var ui = parse_field_ui(field.annotations)
        if (ui.hidden) {
            continue
        }

        unsafe {
            let field_ptr = reinterpret<void?>(reinterpret<uint64>(ptr) + field.offset)
            draw_schema_field(field_ptr, field, ui, id_prefix)
        }
    }
}

//! One field by its apply-schema description: a widget, a nested struct or read-only text.
def private draw_schema_field(ptr : void?; field : InspectField; ui : FieldUi; id_prefix : string) {
    with_id(field.name) {
        if (ui.readonly) {
            text("{field.name}: {value_text(ptr, field.typeName)}")
        } elif (HasSchema(field.typeName)) {
            tree_node(BASIC_TREE, (text = field.name, flags = ImGuiTreeNodeFlags.DefaultOpen)) {
                draw_struct_fields(ptr, EcsComponentIndexByName(field.typeName), "{id_prefix}_{field.name}")
            }
        } else {
            // Поле не растягивается на всю ширину панели: инспектор сужают до колонки рядом с
            // вьюпортом, а виджет во всю строку оставлял бы в узкой панели одно имя. Потолок
            // один на все поля, иначе «position» и «segments» считались бы по-разному.
            with_item_width(clamp(GetContentRegionAvail().x - 90.0f, 60.0f, 140.0f)) {
                draw_leaf(ptr, field.typeName, field.name, "{id_prefix}_{field.name}", ui)
            }
        }
    }
}
