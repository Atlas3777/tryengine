options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

module Material shared public

// Материал — это данные, заполняющие шейдерный шаблон. Набор полей задаёт рефлексия
// Slang, поэтому здесь нет ни albedo_color, ни roughness: редактор получает схему
// `params` из C++ (GetMaterialSchema) и рисует поля по их типу.
//
// C++-зеркало сериализуемой структуры — engine_source/graphics/include/engine/graphics/MaterialConfig.hpp.
// Обе стороны пишут один и тот же ConfigFormat.

require tryengine/content/ConfigFormat
require tryengine/content/ConfigFormatBoost
require tryengine/render/Model
require tryengine/ecs/Types
require tryengine/ecs/Ecs
require tryengine/core/Profiling
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/assets/AssetPicker
require tryeditor/panels/assets/AssetBrowser
require tryeditor/core/FileSystemUtils
require tryeditor/core/AssetAuthoring
require tryeditor/panels/assets/MaterialCompat
require tryeditor/panels/scene/UndoRedo

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_scope_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2

require daslib/fio
require strings
require daslib/strings_boost
require math

require TryEditor
require tryResources
require tryeditor/core/EditorWindows

struct MaterialConfig {
    name     : string
    shader   : uint64
    params   : table<string; StructField?>
    textures : table<string; StructField?>
}

struct MaterialParam {
    name       : string
    value_type : string
    kind       : string
    binding    : uint
    offset     : uint
    size       : uint
    //! `[color]` on the shader field: a u8x4 (or u8x3) parameter is drawn as a colour picker.
    color      : bool
    //! `[range(min, max)]` on the shader field: authoring bounds for a float/int widget.
    has_min    : bool
    has_max    : bool
    min_value  : float
    max_value  : float
    //! Slider curve from the shader's third `[range]` argument; 1 is linear.
    curve      : float
}

var private g_tex_pick : table<string; ClickState>
var private g_tex_clear : table<string; ClickState>
var private g_tex_preview : table<string; ImageState>

var private material_path = ""
var private material : MaterialConfig
var private schema : array<MaterialParam>
var private schema_attributes : uint = 0u
var private material_loaded = false
var private schema_pending = false
var private status = ""
var private material_guid : uint64 = 0ul
var private material_uid : uint64 = 0ul
var private material_readonly = false
var private last_synced_eid : EntityId = INVALID_ENTITY_ID
var private last_synced_ref : uint64 = 0ul
var private follow_state = ToggleState(value = true)
var private last_asset_generation : uint64 = 0ul
// Выбор в Asset Browser — отдельный вход в панель: serial растёт на каждый клик, поэтому
// повторный выбор того же .mat снова его открывает.
var private last_browser_serial : uint64 = 0ul

// A live material edit is one undo step per gesture. The first widget that actually changes a
// value takes the document snapshot (ConfigFormat text), and the frame with no active widget
// commits it; the same text is what Undo writes back through the restore hook.
var private edit_active : bool = false
var private edit_before : string = ""
var private edit_path : string = ""
var private edit_guid : uint64 = 0ul

// Диалог создания материала.
var private create_popup = PopupState(open = false)
var private create_name <- InputTextState()
var private create_name_text = ""
var private create_shader_names : array<string>
var private create_shader_guids : array<uint64>
var private create_shader_combo <- ComboState()
var private create_status = ""

def private InitInputText(var state : InputTextState; val : string) {
    state.value = val
    let len = length(val)
    state.capacity = max(256, len + 1)
    resize(state.buffer, state.capacity)
    for (j in range(len)) {
        state.buffer[j] = uint8(character_at(val, j))
    }
    state.buffer[len] = 0u8
}

// ---------------------------------------------------------------------------
// Доступ к объектам конфига
// ---------------------------------------------------------------------------

def private GetField(var obj : table<string; StructField?>; key : string) : StructField? {
    if (!key_exists(obj, key)) {
        return null
    }
    unsafe {
        return obj[key]
    }
}

def private GetFieldConst(obj : table<string; StructField?> const; key : string) : StructField const? {
    unsafe {
        return obj?[key] ?? null
    }
}

def private GetString(obj : table<string; StructField?> const; key : string; fallback : string) : string {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _string) {
        return field.value as _string
    }
    return fallback
}

def private GetUInt64(obj : table<string; StructField?> const; key : string; fallback : uint64) : uint64 {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _uint64) {
        return field.value as _uint64
    }
    return fallback
}

def private GetFloat(obj : table<string; StructField?> const; key : string; fallback : float) : float {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null) {
        if (field.value is _float) { return field.value as _float }
        if (field.value is _double) { return float(field.value as _double) }
    }
    return fallback
}

def private GetUInt(obj : table<string; StructField?> const; key : string; fallback : uint) : uint {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _uint) {
        return field.value as _uint
    }
    return fallback
}

// ---------------------------------------------------------------------------
// Материал: разбор и запись
// ---------------------------------------------------------------------------

def private ParseMaterial(text : string; var out : MaterialConfig; var error : string&) : bool {
    error = ""
    var root <- read_config(text, error)
    if (length(error) > 0 || root == null) {
        return false
    }
    if (!(root.value is _object)) {
        error = "root is not an object"
        return false
    }

    var obj <- root.value as _object
    out.name = GetString(obj, "name", "")
    out.shader = GetUInt64(obj, "shader", 0ul)
    clear(out.params)
    clear(out.textures)

    // Две группы полей материала: uniform-параметры и сэмплируемые текстуры.
    var params = GetField(obj, "params")
    if (params != null && params.value is _object) {
        out.params <- params.value as _object
    }
    var textures = GetField(obj, "textures")
    if (textures != null && textures.value is _object) {
        out.textures <- textures.value as _object
    }
    return true
}

def private WriteMaterial(var m : MaterialConfig) : string {
    var root : table<string; StructField?>
    var name_field = CF(m.name)
    if (name_field != null) {
        name_field.name = "name"
        root["name"] = name_field
    }
    var shader_field = CF(m.shader)
    if (shader_field != null) {
        shader_field.name = "shader"
        root["shader"] = shader_field
    }

    // CF для таблицы забирает её по move. Без промежуточной копии WriteMaterial
    // опустошал бы material.params/material.textures, и следующий кадр создавал бы
    // поля заново через EnsureParam — с дефолтными значениями.
    if (length(m.params) > 0) {
        var params_copy : table<string; StructField?>
        params_copy := m.params
        var params_cf = CF(params_copy)
        if (params_cf != null) {
            params_cf.name = "params"
            params_cf.typeName = "Params"
            root["params"] = params_cf
        }
    }
    if (length(m.textures) > 0) {
        var textures_copy : table<string; StructField?>
        textures_copy := m.textures
        var textures_cf = CF(textures_copy)
        if (textures_cf != null) {
            textures_cf.name = "textures"
            textures_cf.typeName = "Textures"
            root["textures"] = textures_cf
        }
    }
    return write_config(CF(root))
}

// ---------------------------------------------------------------------------
// Схема из C++
// ---------------------------------------------------------------------------

def private ParseSchemaText(text : string; var out : array<MaterialParam>; var attributes : uint&) : bool {
    clear(out)
    attributes = 0u
    if (empty(text)) {
        return false
    }

    var error = ""
    var root <- read_config(text, error)
    if (length(error) > 0 || root == null || !(root.value is _object)) {
        return false
    }

    var obj <- root.value as _object
    attributes = GetUInt(obj, "attributes", 0u)

    var params = GetField(obj, "params")
    if (params == null || !(params.value is _array)) {
        return false
    }

    for (elem in params.value as _array) {
        if (elem == null || !(elem.value is _object)) {
            continue
        }
        assume item = elem.value as _object

        var p : MaterialParam
        p.name = GetString(item, "name", "")
        p.value_type = GetString(item, "type", "")
        p.kind = GetString(item, "kind", "")
        p.binding = GetUInt(item, "binding", 0u)
        p.offset = GetUInt(item, "offset", 0u)
        p.size = GetUInt(item, "size", 0u)
        p.color = GetUInt(item, "color", 0u) != 0u
        p.has_min = GetField(item, "min") != null
        p.has_max = GetField(item, "max") != null
        p.min_value = GetFloat(item, "min", 0.0f)
        p.max_value = GetFloat(item, "max", 0.0f)
        p.curve = GetFloat(item, "curve", 1.0f)
        if (!p.name.empty()) {
            out |> push(p)
        }
    }
    return true
}

def private ParseSchema(text : string; var out : array<MaterialParam>) : bool {
    var attributes = 0u
    let parsed = ParseSchemaText(text, out, attributes)
    schema_attributes = attributes
    return parsed
}

// ---------------------------------------------------------------------------
// Значения по умолчанию
// ---------------------------------------------------------------------------

def private NewValue(type_name : string) : ConfigValue {
    if (type_name == "f32") {
        return <- ConfigValue(_float = 0.0f)
    } elif (type_name == "i32") {
        return <- ConfigValue(_int = 0)
    } elif (type_name == "u32") {
        return <- ConfigValue(_uint = 0u)
    } elif (type_name == "i64") {
        return <- ConfigValue(_int64 = 0l)
    } elif (type_name == "u64") {
        return <- ConfigValue(_uint64 = 0ul)
    } elif (type_name == "f32x2") {
        return <- ConfigValue(_float2 = float2(0.0f))
    } elif (type_name == "f32x3") {
        return <- ConfigValue(_float3 = float3(0.0f))
    } elif (type_name == "f32x4") {
        return <- ConfigValue(_float4 = float4(0.0f))
    } elif (type_name == "i32x2") {
        return <- ConfigValue(_int2 = int2(0))
    } elif (type_name == "i32x3") {
        return <- ConfigValue(_int3 = int3(0))
    } elif (type_name == "i32x4") {
        return <- ConfigValue(_int4 = int4(0))
    } elif (type_name == "u32x2") {
        return <- ConfigValue(_uint2 = uint2(0u))
    } elif (type_name == "u32x3") {
        return <- ConfigValue(_uint3 = uint3(0u))
    } elif (type_name == "u32x4") {
        return <- ConfigValue(_uint4 = uint4(0u))
    } elif (type_name == "u8x3") {
        return <- ConfigValue(_ubyte3 = ubyte3(255, 255, 255))
    } elif (type_name == "u8x4") {
        // A colour starts opaque white: that is what an unset tint means for both a material
        // albedo and a light colour.
        return <- ConfigValue(_ubyte4 = ubyte4(255, 255, 255, 255))
    } elif (type_name == "f32m3x3") {
        return <- ConfigValue(_float3x3 = float3x3())
    } elif (type_name == "f32m3x4") {
        return <- ConfigValue(_float3x4 = float3x4())
    } elif (type_name == "f32m4x4") {
        return <- ConfigValue(_float4x4 = float4x4())
    } elif (type_name == "texture") {
        return <- ConfigValue(_uint64 = 0ul)
    }
    return <- ConfigValue(_float = 0.0f)
}

def private EnsureParamIn(var target : table<string; StructField?>; p : MaterialParam) {
    if (key_exists(target, p.name)) {
        return
    }
    var new_value <- NewValue(p.value_type)
    target[p.name] = new StructField(name = p.name, typeName = p.value_type, value <- new_value)
}

// Редактор раскладывает поля по двум таблицам: `kind` из схемы говорит, текстура это
// или uniform-параметр.
def private EnsureParam(p : MaterialParam) {
    if (p.kind == "texture") {
        EnsureParamIn(material.textures, p)
    } else {
        EnsureParamIn(material.params, p)
    }
}

def private GetParamField(p : MaterialParam) : StructField? {
    if (p.kind == "texture") {
        return GetField(material.textures, p.name)
    }
    return GetField(material.params, p.name)
}

// Замена значения целиком: ConfigValue — вариант с таблицами, его нельзя копировать,
// но новый StructField с новым значением создать можно.
def private SetParamIn(var target : table<string; StructField?>; p : MaterialParam; var value : ConfigValue) {
    target[p.name] = new StructField(name = p.name, typeName = p.value_type, value <- value)
}

// A changed value is written straight into the live material's UBO; the panel's copy of
// the config is updated afterwards. The previous implementation serialized the whole
// ConfigFormat document and parsed it back on every widget motion.
def private ApplyParamLive(p : MaterialParam; var value : ConfigValue) {
    if (!material_loaded || material_readonly || material_guid == 0ul) {
        return
    }
    var applied = false
    unsafe {
        if (p.kind == "texture") {
            var id = 0ul
            if (value is _uint64) { id = value as _uint64 }
            applied = ApplyMaterialTexture(material_guid, p.name, id)
        } elif (value is _float) {
            applied = ApplyMaterialParamF32(material_guid, p.name, value as _float)
        } elif (value is _int) {
            applied = ApplyMaterialParamI32(material_guid, p.name, value as _int)
        } elif (value is _uint) {
            applied = ApplyMaterialParamU32(material_guid, p.name, value as _uint)
        } elif (value is _int64) {
            applied = ApplyMaterialParamI64(material_guid, p.name, value as _int64)
        } elif (value is _uint64) {
            applied = ApplyMaterialParamU64(material_guid, p.name, value as _uint64)
        } elif (value is _float2) {
            applied = ApplyMaterialParamF32X2(material_guid, p.name, value as _float2)
        } elif (value is _float3) {
            applied = ApplyMaterialParamF32X3(material_guid, p.name, value as _float3)
        } elif (value is _float4) {
            applied = ApplyMaterialParamF32X4(material_guid, p.name, value as _float4)
        } elif (value is _int2) {
            applied = ApplyMaterialParamI32X2(material_guid, p.name, value as _int2)
        } elif (value is _int3) {
            applied = ApplyMaterialParamI32X3(material_guid, p.name, value as _int3)
        } elif (value is _int4) {
            applied = ApplyMaterialParamI32X4(material_guid, p.name, value as _int4)
        } elif (value is _ubyte4) {
            var bytes = value as _ubyte4
            applied = ApplyMaterialParamU8X4(material_guid, p.name, unsafe(reinterpret<uint>(bytes)))
        }
    }
    if (!applied) {
        status = "live apply failed for '{p.name}'"
    }
}

def private BeginMaterialEdit() {
    if (edit_active || !material_loaded || material_readonly || material_guid == 0ul) {
        return
    }
    edit_before = WriteMaterial(material)
    edit_path = material_path
    edit_guid = material_guid
    edit_active = true
}

def private CancelMaterialEdit() {
    edit_active = false
    edit_before = ""
    edit_path = ""
    edit_guid = 0ul
}

def private FinishMaterialEdit() {
    if (!edit_active) {
        return
    }
    edit_active = false
    let before = edit_before
    let path = edit_path
    let guid = edit_guid
    edit_before = ""
    edit_path = ""
    edit_guid = 0ul
    if (guid == 0ul || empty(path)) {
        return
    }
    // Coalesced: a dragged slider and a couple of clicked buttons of the same material are one
    // step, exactly like a dragged Inspector field.
    UndoRedo::PushAssetEdit(guid, path, before, WriteMaterial(material), true)
}

def private SetParam(p : MaterialParam; var value : ConfigValue) {
    // The snapshot has to be taken before the change; `material` still holds the old value here.
    BeginMaterialEdit()
    // Apply before SetParamIn moves the variant into the config field.
    ApplyParamLive(p, value)
    if (p.kind == "texture") {
        SetParamIn(material.textures, p, value)
    } else {
        SetParamIn(material.params, p, value)
    }
}

// ---------------------------------------------------------------------------
// Отрисовка
// ---------------------------------------------------------------------------

//! 0..1, also guarding a slider position derived from a value a file put outside its range.
def private Clamp01(value : float) : float {
    return value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value)
}

//! 0..1 widget channel to one stored byte, with rounding so a picker value round-trips.
def private PackChannel(value : float) : int {
    let v = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value)
    return int(v * 255.0f + 0.5f)
}

//! Width of the editable value at the end of a row, and the ceiling for the bar in front of
//! it. A material panel is docked beside the viewport and has to survive being narrow, so a
//! row never grows wider than this: a 400-pixel bar just squeezes the panel's other columns.
def private ValueBoxWidth() : float {
    return 76.0f
}

//! The row is [title][bar][value]: the title column is measured once per parameter, the value
//! box is pinned to the right edge, and the bar takes what is left — a narrow panel shortens
//! the bar instead of pushing the number out of view.
def private BarWidth(row_avail : float; title_w : float; has_value_box : bool) : float {
    let reserved = has_value_box ? ValueBoxWidth() + 8.0f : 8.0f
    return max(row_avail - title_w - reserved, 40.0f)
}

var private g_param_same : table<string; EmptyMarkerState>
var private g_param_value_same : table<string; EmptyMarkerState>

struct private ParamDrag {
    active : bool
    acc    : float
}

var private g_param_drag : table<string; ParamDrag>

//! Dragging the title changes the value, like the Inspector's label drag. Returns the pixels
//! moved since the previous frame; 0 when the title is not held.
def private ParamDragPixels(name : string) : float {
    if (IsItemHovered()) {
        SetMouseCursor(ImGuiMouseCursor.ResizeEW)
        if (IsMouseClicked(ImGuiMouseButton.Left)) {
            g_param_drag[name].active = true
            g_param_drag[name].acc = 0.0f
        }
    }
    if (!g_param_drag[name].active) {
        return 0.0f
    }
    if (!IsMouseDown(ImGuiMouseButton.Left)) {
        g_param_drag[name].active = false
        return 0.0f
    }
    g_param_drag[name].acc += GetIO().MouseDelta.x
    let pixels = g_param_drag[name].acc
    g_param_drag[name].acc = 0.0f
    return pixels
}

//! The float a slider travels over is also a number to type, so the row ends with a small
//! input field. It writes through `SetParam` like every other widget, and `%.3f` keeps the
//! row from growing a digit — a raw float prints seven significant digits.
def private DrawFloatValueBox(p : MaterialParam) {
    let field = GetParamField(p)
    if (field == null) {
        return
    }
    var v = 0.0f
    if (field.value is _float) { v = field.value as _float }
    var changed = false
    unsafe {
        changed = edit_input_scalar(addr(v), (id = "value", text = "##value", step = 0.0f, step_fast = 0.0f,
                                               format = "%.3f"))
    }
    if (!changed) {
        return
    }
    if (p.has_min && v < p.min_value) { v = p.min_value }
    if (p.has_max && v > p.max_value) { v = p.max_value }
    SetParam(p, ConfigValue(_float = v))
}

def private DrawParam(p : MaterialParam) {
    EnsureParam(p)
    let field = GetParamField(p)
    if (field == null) {
        with_id(p.name) {
            text("{p.name}: unsupported type {p.value_type}")
        }
        return
    }

    let title = "{p.name}  [{p.value_type}]"

    // Каждый параметр живёт под своим with_id: виджеты (в том числе text) привязаны к
    // call-site, и один и тот же text в цикле по параметрам иначе отрисуется дважды.
    with_id(p.name) {
        if (material_readonly) {
            text("{title} = {ValueToString(field.value)}")
        } else {
            // Одна строка на параметр: имя, виджет, для float — поле ввода. Колонка имени и
            // правое поле ввода закреплены, поэтому виджет не сдвигается, пока значение
            // растёт на цифру, и не уезжает при сужении панели.
            let row_start = GetCursorPosX()
            let row_avail = max(GetContentRegionAvail().x, 1.0f)
            let value_w = ValueBoxWidth()
            let title_w = min(CalcTextSize(title).x + 12.0f, row_avail * 0.5f)
            // Only a bounded float is a slider with a separate value box; an unbounded float is
            // one field that holds its own number, so the value is not drawn twice.
            let has_value_box = p.value_type == "f32" && p.has_min && p.has_max
            text("{title}")
            let label_dx = ParamDragPixels(p.name)
            same_line(g_param_same[p.name], (offset_from_start_x = row_start + title_w))
            with_item_width(BarWidth(row_avail, title_w, has_value_box)) {
            if (p.kind == "texture") {
                var v = 0ul
                if (field.value is _uint64) { v = field.value as _uint64 }
                var changed = false
                unsafe { changed = edit_drag_scalar(addr(v), (id = "tex", text = "##tex", speed = 1.0f, v_min = 0ul, v_max = 0ul, format = "%llu")) }
                if (changed) { SetParam(p, ConfigValue(_uint64 = v)) }

            } elif (p.value_type == "f32" && p.has_min && p.has_max && abs(p.curve - 1.0f) <= 0.001f) {
                // A float the shader bounds is a slider, so the travel of the widget is the
                // range the shader accepts and the value cannot leave it by dragging.
                var v = 0.0f
                if (field.value is _float) { v = field.value as _float }
                if (label_dx != 0.0f) {
                    v = clamp(v + label_dx * 0.01f, p.min_value, p.max_value)
                }
                var changed = label_dx != 0.0f
                unsafe {
                    changed = edit_slider_scalar(addr(v), (id = "f32", text = "##f32", v_min = p.min_value,
                                                           v_max = p.max_value, format = " ")) || changed
                }
                if (changed) {
                    // Ctrl+Click input bypasses the widget bounds, so a typed value is clamped.
                    if (v < p.min_value) { v = p.min_value }
                    if (v > p.max_value) { v = p.max_value }
                    SetParam(p, ConfigValue(_float = v))
                }

            } elif (p.value_type == "f32" && p.has_min && p.has_max) {
                // A curved slider travels in the normalised value raised to `curve`, so a
                // roughness slider spends its travel where the image actually changes. The
                // stored value stays linear; the shader never sees the curve.
                var v = 0.0f
                if (field.value is _float) { v = field.value as _float }
                if (label_dx != 0.0f) {
                    v = clamp(v + label_dx * 0.01f, p.min_value, p.max_value)
                }
                let span = p.max_value - p.min_value
                var s = span > 0.0f ? pow(Clamp01((v - p.min_value) / span), p.curve) : 0.0f
                var changed = label_dx != 0.0f
                unsafe {
                    changed = edit_slider_scalar(addr(s), (id = "f32_curve", text = "##f32_curve", v_min = 0.0f,
                                                           v_max = 1.0f, format = " ",
                                                           flags = ImGuiSliderFlags.NoInput))
                }
                if (changed && span > 0.0f) {
                    v = p.min_value + span * pow(Clamp01(s), 1.0f / p.curve)
                    SetParam(p, ConfigValue(_float = v))
                }

            } elif (p.value_type == "f32") {
                // An unbounded float has no bar to travel, so the row is one field to type in.
                // InputScalar draws its text left-aligned (DragScalar centers it), which is how
                // the value box of a bounded float and the Inspector read.
                var v = 0.0f
                if (field.value is _float) { v = field.value as _float }
                var changed = label_dx != 0.0f
                if (changed) { v = v + label_dx * 0.01f }
                unsafe { changed = edit_input_scalar(addr(v), (id = "f32", text = "##f32", step = 0.0f, step_fast = 0.0f, format = "%.3f")) || changed }
                if (changed) { SetParam(p, ConfigValue(_float = v)) }

            } elif (p.value_type == "i32") {
                var v = 0
                if (field.value is _int) { v = field.value as _int }
                var changed = label_dx != 0.0f
                if (changed) { v = v + int(label_dx) }
                unsafe { changed = edit_drag_scalar(addr(v), (id = "i32", text = "##i32", speed = 1.0f, v_min = 0, v_max = 0)) || changed }
                if (changed) { SetParam(p, ConfigValue(_int = v)) }

            } elif (p.value_type == "u32") {
                var v = 0u
                if (field.value is _uint) { v = field.value as _uint }
                var changed = label_dx != 0.0f
                if (changed) { v = v + uint(label_dx) }
                unsafe { changed = edit_drag_scalar(addr(v), (id = "u32", text = "##u32", speed = 1.0f, v_min = 0u, v_max = 0u)) || changed }
                if (changed) { SetParam(p, ConfigValue(_uint = v)) }

            } elif (p.value_type == "i64") {
                var v = 0l
                if (field.value is _int64) { v = field.value as _int64 }
                var changed = label_dx != 0.0f
                if (changed) { v = v + int64(label_dx) }
                unsafe { changed = edit_drag_scalar(addr(v), (id = "i64", text = "##i64", speed = 1.0f, v_min = 0l, v_max = 0l, format = "%lld")) || changed }
                if (changed) { SetParam(p, ConfigValue(_int64 = v)) }

            } elif (p.value_type == "u64") {
                var v = 0ul
                if (field.value is _uint64) { v = field.value as _uint64 }
                var changed = false
                unsafe { changed = edit_drag_scalar(addr(v), (id = "u64", text = "##u64", speed = 1.0f, v_min = 0ul, v_max = 0ul, format = "%llu")) }
                if (changed) { SetParam(p, ConfigValue(_uint64 = v)) }

            } elif (p.value_type == "f32x2") {
                var v = float2(0.0f)
                if (field.value is _float2) { v = field.value as _float2 }
                var changed = false
                unsafe { changed = edit_drag_float2(addr(v), (id = "f32x2", text = "##f32x2", speed = 0.01f)) }
                if (changed) { SetParam(p, ConfigValue(_float2 = v)) }

            } elif (p.value_type == "f32x3") {
                var v = float3(0.0f)
                if (field.value is _float3) { v = field.value as _float3 }
                var changed = false
                unsafe { changed = edit_drag_float3(addr(v), (id = "f32x3", text = "##f32x3", speed = 0.01f)) }
                if (changed) { SetParam(p, ConfigValue(_float3 = v)) }

            } elif (p.value_type == "f32x4") {
                var v = float4(0.0f)
                if (field.value is _float4) { v = field.value as _float4 }
                var changed = false
                unsafe { changed = edit_drag_float4(addr(v), (id = "f32x4", text = "##f32x4", speed = 0.01f)) }
                if (changed) { SetParam(p, ConfigValue(_float4 = v)) }

            } elif (p.value_type == "u8x4" && p.color) {
                var bytes = ubyte4(255, 255, 255, 255)
                if (field.value is _ubyte4) { bytes = field.value as _ubyte4 }
                var v = float4(float(bytes.x), float(bytes.y), float(bytes.z), float(bytes.w)) * (1.0f / 255.0f)
                var changed = false
                unsafe { changed = edit_color_edit4(addr(v), (id = "u8x4", text = "##u8x4")) }
                if (changed) {
                    SetParam(p, ConfigValue(_ubyte4 = ubyte4(PackChannel(v.x), PackChannel(v.y), PackChannel(v.z), PackChannel(v.w))))
                }

            } elif (p.value_type == "u8x3" && p.color) {
                var bytes = ubyte3(255, 255, 255)
                if (field.value is _ubyte3) { bytes = field.value as _ubyte3 }
                var v = float3(float(bytes.x), float(bytes.y), float(bytes.z)) * (1.0f / 255.0f)
                var changed = false
                unsafe { changed = edit_color_edit3(addr(v), (id = "u8x3", text = "##u8x3")) }
                if (changed) {
                    SetParam(p, ConfigValue(_ubyte3 = ubyte3(PackChannel(v.x), PackChannel(v.y), PackChannel(v.z))))
                }

            } elif (p.value_type == "i32x2") {
                var v = int2(0)
                if (field.value is _int2) { v = field.value as _int2 }
                var changed = false
                unsafe { changed = edit_drag_int2(addr(v), (id = "i32x2", text = "##i32x2", speed = 1.0f)) }
                if (changed) { SetParam(p, ConfigValue(_int2 = v)) }

            } elif (p.value_type == "i32x3") {
                var v = int3(0)
                if (field.value is _int3) { v = field.value as _int3 }
                var changed = false
                unsafe { changed = edit_drag_int3(addr(v), (id = "i32x3", text = "##i32x3", speed = 1.0f)) }
                if (changed) { SetParam(p, ConfigValue(_int3 = v)) }

            } elif (p.value_type == "i32x4") {
                var v = int4(0)
                if (field.value is _int4) { v = field.value as _int4 }
                var changed = false
                unsafe { changed = edit_drag_int4(addr(v), (id = "i32x4", text = "##i32x4", speed = 1.0f)) }
                if (changed) { SetParam(p, ConfigValue(_int4 = v)) }

            } elif (p.value_type == "f32m3x3" || p.value_type == "f32m3x4" || p.value_type == "f32m4x4") {
                text("matrix editing is not implemented yet")
            } elif (p.value_type == "u32x2" || p.value_type == "u32x3" || p.value_type == "u32x4") {
                text("uint vector editing is not implemented yet")
            } else {
                text("no editor for this type")
            }
            }
            if (has_value_box) {
                same_line(g_param_value_same[p.name], (offset_from_start_x = row_start + row_avail - value_w))
                with_item_width(value_w) {
                    DrawFloatValueBox(p)
                }
            }
        }
    }
}

// A texture is not a number in a field: show a preview, the authored path and a picker from
// the asset tree. The .mat still stores a guid (the pak has no path table), but the user
// never types it.
def private DrawTextureParam(p : MaterialParam) {
    EnsureParam(p)
    let field = GetParamField(p)
    if (field == null) {
        with_id(p.name) {
            text("{p.name}: unsupported type {p.value_type}")
        }
        return
    }

    var guid = 0ul
    if (field.value is _uint64) { guid = field.value as _uint64 }

    let owner = "mat_tex_{p.name}"
    with_id(p.name) {
        text("{p.name}")
        same_line()
        if (guid != 0ul) {
            let preview = GetTexturePreview(guid)
            if (preview != null) {
                image(g_tex_preview[p.name], ImTextureRef(intptr(preview)), float2(32.0f, 32.0f))
                same_line()
            }
        }

        var source_path = ""
        if (guid != 0ul) {
            source_path = GetAssetSourcePath(guid)
        }
        if (empty(source_path)) {
            text("none")
        } else {
            text("{source_path}")
        }

        if (!material_readonly) {
            same_line()
            if (button(g_tex_pick[p.name], (text = "Choose..."))) {
                OpenTexturePicker(p.name, source_path, owner)
            }
            same_line()
            if (button(g_tex_clear[p.name], (text = "Clear"))) {
                SetParam(p, ConfigValue(_uint64 = 0ul))
            }
            if (DrawAssetPickerPopup(owner)) {
                SetParam(p, ConfigValue(_uint64 = AssetPickerSelectionGuid()))
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Действия
// ---------------------------------------------------------------------------

def private RequestSchema() {
    if (material.shader == 0ul) {
        schema_pending = false
        return
    }

    // null/пустая строка — шейдер ещё грузится, повторим на следующем кадре.
    let schema_text = GetMaterialSchema(material.shader)
    if (empty(schema_text)) {
        schema_pending = true
        status = "waiting for shader {material.shader:d}"
        return
    }

    if (ParseSchema(schema_text, schema)) {
        for (p in schema) {
            EnsureParam(p)
        }
        status = "schema: {length(schema)} params"
    } else {
        status = "failed to parse material schema"
    }
    schema_pending = false
}

// Открывает материал по пути. guid — id, под которым материал живёт в кеше ресурсов: у
// авторитетного файла это uid из sidecar-файла, и именно он уходит в `model.material` при
// Apply.
def private LoadMaterialAt(path : string; guid : uint64) {
    // Switching documents ends the current gesture: the pending snapshot belongs to the
    // material that is open right now.
    FinishMaterialEdit()
    material_path = path

    let text = fio::fread(path)
    if (empty(text)) {
        status = "not found: {path}"
        material_loaded = false
        return
    }

    var error = ""
    if (!ParseMaterial(text, material, error)) {
        status = "parse error: {error}"
        material_loaded = false
        return
    }

    material_loaded = true
    material_readonly = IsImportedAsset(guid)
    material_guid = guid
    material_uid = guid
    clear(schema)
    RequestSchema()
    if (material_readonly) {
        status = "loaded {path} (imported, read-only)"
    } else {
        status = "loaded {path}"
    }
}

// Открывает .mat по авторскому пути: регистрирует файл в реестре (uid из sidecar-файла) и читает его.
def private OpenMaterial(path : string) {
    LoadMaterialAt(path, RegisterMaterialFile(path))
}

// Идентичность материала, которым сущность реально рисуется: оверрайд из `model.material`, а
// если он нулевой — материал по умолчанию из артефакта меша. Импортированный материал можно
// смотреть и править живьём, но не назначать другой сущности. Панель замечает не только
// смену выделения, но и выбор материала через инспектор.
def private SelectedMaterialUid() : uint64 {
    if (!EcsIsAlive(selected_eid)) {
        return 0ul
    }
    var model : ModelRender = ModelRender()
    if (!EcsTryGet(selected_eid, type<ModelRender>, model)) {
        return 0ul
    }
    var material_id = model.material
    if (material_id == 0ul && model.mesh != 0ul) {
        material_id = MeshDefaultMaterial(model.mesh)
    }
    return material_id
}

// Материал выбранной сущности: `model` -> id (оверрайд или дефолт меша) -> путь из реестра -> файл.
// false — путь ещё не известен (реестр ассетов заполняется асинхронно на старте),
// панель повторит попытку на следующем кадре.
def private SyncFromSelected() : bool {
    if (!EcsIsAlive(selected_eid)) {
        return true
    }

    let guid = SelectedMaterialUid()
    if (guid == 0ul) {
        status = "entity [{Ecs::EcsRaw(selected_eid):d}] has no material"
        return true
    }

    // Реестр заполняется асинхронно: не считаем id битым, повторим на следующем кадре.
    let path = GetAssetFilePath(guid)
    if (empty(path)) {
        status = "material {guid:d}: path is unknown"
        return false
    }
    if (path == material_path && guid == material_guid && material_loaded) {
        material_uid = guid
        return true
    }
    LoadMaterialAt(path, guid)
    return true
}

// Значения read-only материала показываем текстом, без виджетов.
def private ValueToString(val : ConfigValue) : string {
    // Three decimals: a raw float prints seven significant digits, and a row that reads
    // "roughness 0.33333334" is noise in a panel that is meant to show a knob.
    if (val is _float) { return "{round((val as _float) * 1000.0f) / 1000.0f}" }
    if (val is _int) { return "{val as _int}" }
    if (val is _uint) { return "{val as _uint:d}" }
    if (val is _int64) { return "{val as _int64:d}" }
    if (val is _uint64) { return "{val as _uint64:d}" }
    if (val is _float2) {
        let v = val as _float2
        return "{v.x} {v.y}"
    }
    if (val is _float3) {
        let v = val as _float3
        return "{v.x} {v.y} {v.z}"
    }
    if (val is _float4) {
        let v = val as _float4
        return "{v.x} {v.y} {v.z} {v.w}"
    }
    if (val is _int2) {
        let v = val as _int2
        return "{v.x} {v.y}"
    }
    if (val is _int3) {
        let v = val as _int3
        return "{v.x} {v.y} {v.z}"
    }
    if (val is _int4) {
        let v = val as _int4
        return "{v.x} {v.y} {v.z} {v.w}"
    }
    if (val is _ubyte3) {
        let v = val as _ubyte3
        return "{int(v.x)} {int(v.y)} {int(v.z)}"
    }
    if (val is _ubyte4) {
        let v = val as _ubyte4
        return "{int(v.x)} {int(v.y)} {int(v.z)} {int(v.w)}"
    }
    return "<complex>"
}

def private SaveMaterial() {
    if (!material_loaded) {
        status = "nothing to save"
        return
    }
    if (material_readonly) {
        status = "read-only: imported material is generated from the source asset"
        return
    }
    let text = WriteMaterial(material)
    if (!fio::fwrite(material_path, text)) {
        status = "write failed: {material_path}"
        return
    }
    // Значения уже в живом материале: файл — только сохранённая копия. Перезагружать
    // ресурс нельзя, иначе указатель в компоненте сущности указывал бы на уничтоженный
    // Material.
    status = "saved {material_path}"
}

def private SelectedMeshGuid() : uint64 {
    if (!EcsIsAlive(selected_eid)) {
        return 0ul
    }
    var model : ModelRender = ModelRender()
    if (!EcsTryGet(selected_eid, type<ModelRender>, model)) {
        return 0ul
    }
    return model.mesh
}

def private ApplyMaterial() {
    if (!material_loaded) {
        status = "load a material first"
        return
    }
    if (!EcsIsAlive(selected_eid)) {
        status = "select an entity in the hierarchy first"
        return
    }

    if (material_readonly) {
        // Производный материал не адресуется из юзерспейса: он приходит через дефолт меша,
        // а чтобы переиспользовать его на другой модели, материал сохраняют в data/.
        status = "read-only: an imported material is reached through the mesh default; save it under data/ to override"
        return
    }

    let mesh_guid = SelectedMeshGuid()
    if (!MaterialCompat::IsCompatible(material_path, mesh_guid)) {
        status = "not compatible with the selected mesh: missing {MaterialCompat::MissingAttributesText(material_path, mesh_guid)}"
        return
    }

    var model : ModelRender = ModelRender()
    EcsTryGet(selected_eid, type<ModelRender>, model)
    // The override is a scene edit, not an asset edit: record it as one undoable step so
    // the scene's dirty marker follows the history instead of a special-case flag.
    UndoRedo::BeginEdit(selected_eid)
    model.material = material_uid
    EcsSet(selected_eid, model)
    UndoRedo::EndEdit()

    // Указатели ставит резолвер модели: ленивой загрузки в кадре больше нет.
    if (Model::ApplyToEntity(selected_eid)) {
        status = "applied to entity [{Ecs::EcsRaw(selected_eid):d}], material {material_uid:d}"
    } else {
        status = "applied to entity [{Ecs::EcsRaw(selected_eid):d}], but the material is not loaded yet"
    }
}

// ---------------------------------------------------------------------------
// Создание материала
// ---------------------------------------------------------------------------

def private MaterialName(raw : string) : string {
    var name = trim(raw)
    if (ends_with(name, ".mat")) {
        name = trim(slice(name, 0, length(name) - 4))
    }
    return name
}

def private ShaderChoiceLabel(file_name : string; attributes : uint) : string {
    if (attributes == 0xFFFFFFFFu) {
        return "{file_name} (shader loading)"
    }
    if (attributes == 0u) {
        return "{file_name} (position only)"
    }
    return "{file_name} ({DescribeMeshAttributes(attributes)})"
}

def private AddShaderChoice(domain : StorageDomain; ref : AssetFileRef) {
    let file = TreeFile(domain, ref)
    let attributes = GetShaderRequiredAttributes(file.guid)
    if (attributes == 0xFFFFFFFEu) {
        // UI/debug pass shader: a material built on it would never draw a mesh.
        return
    }
    create_shader_names |> push(ShaderChoiceLabel(file.name, attributes))
    create_shader_guids |> push(file.guid)
}

def private RebuildShaderChoices() {
    clear(create_shader_names)
    clear(create_shader_guids)
    let slang = asset_ext_key(".slang")
    ForEachFile(StorageDomain.GameShaders, slang) $(ref) {
        AddShaderChoice(StorageDomain.GameShaders, ref)
    }
    ForEachFile(StorageDomain.EngineShaders, slang) $(ref) {
        AddShaderChoice(StorageDomain.EngineShaders, ref)
    }
    create_shader_combo.value = 0
}

def private OpenCreateDialog() {
    RebuildShaderChoices()
    create_name_text = ""
    InitInputText(create_name, "")
    create_status = ""
    open_popup(create_popup)
}

// Параметры нового материала приходят из схемы шейдера, поэтому файл сразу содержит все
// поля, которые шейдер просит, со значениями по умолчанию.
def private CreateMaterial() {
    let name = MaterialName(create_name_text)
    if (empty(name)) {
        create_status = "enter a material name"
        return
    }
    if (contains(name, "/") || contains(name, "\\") || contains(name, "\"")) {
        create_status = "a name cannot contain path separators or quotes"
        return
    }
    if (length(create_shader_guids) == 0) {
        create_status = "no shader found: import a .slang shader first"
        return
    }
    create_shader_combo.value = clamp(create_shader_combo.value, 0, length(create_shader_guids) - 1)
    let shader_guid = create_shader_guids[create_shader_combo.value]
    let path = "game/data/materials/{name}.mat"
    if (!empty(fio::fread(path))) {
        create_status = "material '{path}' already exists"
        return
    }

    var created : MaterialConfig
    created.name = name
    created.shader = shader_guid

    var inscope new_schema : array<MaterialParam>
    var attributes = 0u
    if (ParseSchemaText(GetMaterialSchema(shader_guid), new_schema, attributes)) {
        if (attributes == MaterialCompat::NOT_MESH) {
            create_status = "this shader is not a mesh material"
            return
        }
        for (p in new_schema) {
            if (p.kind == "texture") {
                EnsureParamIn(created.textures, p)
            } else {
                EnsureParamIn(created.params, p)
            }
        }
    }

    if (!fio::fwrite(path, WriteMaterial(created))) {
        create_status = "cannot write {path}"
        return
    }
    if (AssetAuthoring::RegisterCreatedAsset(path) == 0ul) {
        create_status = "created {path}, but its asset identity failed"
        return
    }

    // The new .mat is registered and in the browser now. Selecting it also marks the browser
    // event handled, so the panel does not load the file twice.
    SelectAssetPath(path)
    let selection = GetSelectedFile()
    if (selection.valid) {
        last_browser_serial = selection.serial
    }
    close_current_popup(create_popup)
    OpenMaterial(path)
}

def private DrawCreateDialog() {
    popup_modal(create_popup, (text = "New Material", closable = true, flags = ImGuiWindowFlags.None)) {
        input_text(create_name, (text = "Name", flags = ImGuiInputTextFlags.None))
        create_name_text = create_name.value
        if (length(create_shader_names) == 0) {
            text("No mesh shader found under game/shaders or engine_content/shaders.")
        } else {
            combo(create_shader_combo, (text = "Shader", items = create_shader_names))
            text("file: game/data/materials/{MaterialName(create_name_text)}.mat")
        }
        separator()
        with_disabled(empty(MaterialName(create_name_text)) || length(create_shader_guids) == 0) {
            if (button(CREATE_MATERIAL_OK, (text = "Create"))) {
                CreateMaterial()
            }
        }
        same_line()
        if (button(CREATE_MATERIAL_CANCEL, (text = "Cancel"))) {
            close_current_popup(create_popup)
        }
        if (!empty(create_status)) {
            text("{create_status}")
        }
    }
}

// ---------------------------------------------------------------------------
// Undo/Redo
// ---------------------------------------------------------------------------

//! Writes a stored document back into the live material. UndoRedo owns the history and the
//! Material panel owns the format, so this is the hook it registers at startup. The panel's
//! copy follows when the same document is open, otherwise the next widget frame would write
//! the stale values back into the material.
def private RestoreMaterialText(guid : uint64; path : string; text : string) : bool {
    if (guid == 0ul) {
        return false
    }
    // Undo can arrive in the middle of a gesture; the stored snapshot wins, and the pending
    // one must not be committed afterwards as if it still described the material.
    CancelMaterialEdit()
    if (!ApplyMaterialConfigText(guid, text)) {
        status = "undo: could not apply '{path}'"
        return false
    }
    if (guid == material_guid && path == material_path) {
        var error = ""
        if (!ParseMaterial(text, material, error)) {
            status = "undo: '{path}' did not parse: {error}"
        }
    }
    return true
}

[init]
def private InitMaterialUndo() {
    UndoRedo::SetAssetRestoreHook(@@RestoreMaterialText)
}

// ---------------------------------------------------------------------------
// Панель
// ---------------------------------------------------------------------------

[profile]
def DrawMaterialEditor() {
    // Reimporting a texture/shader drops the loaded materials in EditorApp. The panel
    // re-reads its .mat for the same reason: otherwise live edits would go to a retired
    // material.
    let asset_generation = AssetReimportGeneration()
    if (asset_generation != last_asset_generation) {
        last_asset_generation = asset_generation
        if (material_loaded && !material_readonly) {
            let reloaded_guid = ReloadMaterialFile(material_path)
            if (reloaded_guid != 0ul) {
                LoadMaterialAt(material_path, reloaded_guid)
            }
        }
    }

    EditorWindows::BeforeWindow(MATERIAL_EDITOR_WIN, "Material")
    window(MATERIAL_EDITOR_WIN, (text = "Material", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Material")
        // Picking a .mat in the Asset Browser opens it here. `serial` counts every click, so
        // choosing the same file again re-opens it after Follow selection moved the panel away.
        let selection = GetSelectedFile()
        if (selection.valid && selection.serial != last_browser_serial && ends_with(selection.path, ".mat")) {
            last_browser_serial = selection.serial
            OpenMaterial(selection.path)
        }

        if (button(MATERIAL_NEW_BTN, (text = "New..."))) {
            OpenCreateDialog()
        }
        same_line()
        with_disabled(!material_loaded || material_readonly) {
            if (button(MATERIAL_SAVE_BTN, (text = "Save"))) {
                SaveMaterial()
            }
        }
        same_line()
        with_disabled(!material_loaded) {
            if (button(MATERIAL_APPLY_BTN, (text = "Apply to selected"))) {
                ApplyMaterial()
            }
        }
        same_line()
        checkbox(follow_state, "Follow selection")

        if (follow_state.value) {
            let current_ref = SelectedMaterialUid()
            if (selected_eid != last_synced_eid || current_ref != last_synced_ref) {
                if (SyncFromSelected()) {
                    last_synced_eid = selected_eid
                    last_synced_ref = current_ref
                }
            }
        }

        if (schema_pending) {
            RequestSchema()
        }

        separator()
        if (material_loaded) {
            text("file: {material_path}")
            text("name: {material.name}")
            let shader_path = GetAssetSourcePath(material.shader)
            if (empty(shader_path)) {
                text("shader: {material.shader:d}")
            } else {
                text("shader: {shader_path}")
            }
            if (material_readonly) {
                text("read-only: generated by the asset importer (artifacts/)")
            }

            // Compatibility with the selected entity's mesh: the same contract the
            // Inspector uses to filter its material list. Show the reason, not just a flag.
            let mesh_guid = SelectedMeshGuid()
            if (schema_attributes == MaterialCompat::NOT_MESH) {
                text("mesh: not a mesh material")
            } elif (mesh_guid != 0ul && GetMeshPointer(mesh_guid) == null) {
                text("mesh: loading")
            } elif (mesh_guid != 0ul) {
                let missing = schema_attributes & (~GetMeshAttributeFlags(mesh_guid))
                if (missing != 0u) {
                    text("mesh: missing {DescribeMeshAttributes(missing)}")
                } else {
                    text("mesh: compatible ({DescribeMeshAttributes(schema_attributes)})")
                }
            }

            var param_count = 0
            var texture_count = 0
            for (p in schema) {
                if (p.kind == "texture") {
                    texture_count++
                } else {
                    param_count++
                }
            }

            separator_text(MAT_PARAMS_SECTION, (text = "Parameters ({param_count})"))
            for (p in schema) {
                if (p.kind != "texture") {
                    DrawParam(p)
                }
            }
            if (param_count == 0) {
                text("No uniform parameters")
            }

            separator_text(MAT_TEXTURES_SECTION, (text = "Textures ({texture_count})"))
            for (p in schema) {
                if (p.kind == "texture") {
                    DrawTextureParam(p)
                }
            }
            if (texture_count == 0) {
                text("No textures")
            }
        } else {
            text("No material selected.")
            text("Pick a .mat in the Asset Browser, or create one with New...")
        }

        if (!status.empty()) {
            separator()
            text("{status}")
        }

        DrawCreateDialog()
    }

    // One gesture is one undo step: the first changed widget opened the snapshot, and the
    // frame that no longer holds any widget closes it.
    if (edit_active && !IsAnyItemActive()) {
        FinishMaterialEdit()
    }
}
