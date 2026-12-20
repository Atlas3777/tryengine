options gen2
options relaxed_assign = false

module EditorWidgets shared public

//! Small ImGui field helpers shared by the editor panels: seeding a text field, the common
//! property-row layout, dragging a field label to change its value and converting the colour
//! picker's 0..1 channels to bytes.

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require strings
require math

//! Seeds a text field from `value` in the current frame. `input_text` mirrors the buffer, so
//! the bytes are copied here instead of waiting for the widget's own first-frame init.
def public InitInputText(var state : InputTextState; value : string) {
    state.value = value
    let len = length(value)
    state.capacity = max(256, len + 1)
    resize(state.buffer, state.capacity)
    peek_data(value) $(bytes) {
        for (j in range(len)) {
            state.buffer[j] = bytes[j]
        }
    }
    state.buffer[len] = 0u8
}

//! Horizontal drag of a field label. The caller keeps one per row (keyed by the field id).
struct public FieldDrag {
    active : bool
    acc    : float
}

//! Advances the drag of the item drawn just before: hover + click starts it, holding the
//! mouse adds the horizontal travel, releasing ends it.
def public UpdateFieldDrag(var drag : FieldDrag) {
    if (IsItemHovered()) {
        SetMouseCursor(ImGuiMouseCursor.ResizeEW)
        if (IsMouseClicked(ImGuiMouseButton.Left)) {
            drag.active = true
            drag.acc = 0.0f
        }
    }
    if (!drag.active) {
        return
    }
    if (!IsMouseDown(ImGuiMouseButton.Left)) {
        drag.active = false
        return
    }
    drag.acc += GetIO().MouseDelta.x
}

//! Horizontal travel since the previous frame; 0 when the label is not held.
def public TakeDragPixels(var drag : FieldDrag) : float {
    if (!drag.active) {
        return 0.0f
    }
    let pixels = drag.acc
    drag.acc = 0.0f
    return pixels
}

//! Whole steps for an integer field: the fractional part stays pending, so a slow drag still
//! moves the value instead of being rounded away every frame.
def public TakeDragSteps(var drag : FieldDrag; speed : float) : int {
    if (!drag.active || speed <= 0.0f) {
        return 0
    }
    let steps = int(drag.acc * speed)
    if (steps != 0) {
        drag.acc -= float(steps) / speed
    }
    return steps
}

def public IsFieldDragActive(drag : FieldDrag) : bool => drag.active

//! Geometry of one property row: [label][widget][optional value box]. The label column is
//! fixed per block, the value box is pinned to the right edge, and the widget absorbs the
//! difference — narrowing the panel shortens the widget instead of pushing the value out.
struct public PropertyRow {
    start_x  : float
    avail    : float
    label_w  : float
    value_w  : float
    widget_w : float
}

let private kPropertyValueBoxWidth : float = 72.0f
let private kPropertyRowGap : float = 6.0f

// Row keys are prefixed by the panel, so one shared store serves every property editor.
var private g_row_caption : table<string; NarrativeState>
var private g_row_same : table<string; EmptyMarkerState>
var private g_row_value_same : table<string; EmptyMarkerState>
var private g_row_drag : table<string; FieldDrag>

def private RowLabelWidth(avail : float) : float => clamp(avail * 0.42f, 72.0f, 210.0f)

//! Column width from the block's captions, with the padding and limits every property panel
//! shares. Panels pass labels, not pre-measured widths, so they cannot drift apart.
def public PropertyColumnWidth(captions : array<string>) : float {
    var max_label_w = 0.0f
    for (caption in captions) {
        max_label_w = max(max_label_w, CalcTextSize(caption).x)
    }
    return clamp(max_label_w + 14.0f, 48.0f, 200.0f)
}

//! Cuts the text to the column width: a long field name ends in `...` instead of shifting the
//! row, so rows stay aligned and the value box never leaves the panel.
def public EllipsizeText(text : string; max_w : float) : string {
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

//! Starts a property row: draws the ellipsized caption in the shared label column and moves
//! the cursor to the widget column. `key` must be unique across the property panels; panels
//! clear their own prefix.
def public BeginPropertyRow(key : string; caption : string; draggable : bool;
                            column_w : float; has_value_box : bool) : PropertyRow {
    let start_x = GetCursorPosX()
    let avail = max(GetContentRegionAvail().x, 1.0f)
    let value_w = kPropertyValueBoxWidth
    let label_w = clamp(column_w > 0.0f ? column_w : RowLabelWidth(avail), 48.0f, avail * 0.55f)
    let reserved = has_value_box ? value_w + kPropertyRowGap * 2.0f : kPropertyRowGap
    let row = PropertyRow(start_x = start_x, avail = avail, label_w = label_w, value_w = value_w,
                          widget_w = max(avail - label_w - reserved, 36.0f))
    text(g_row_caption[key], (text = EllipsizeText(caption, row.label_w - kPropertyRowGap)))
    if (draggable) {
        UpdateFieldDrag(g_row_drag[key])
    }
    same_line(g_row_same[key], (offset_from_start_x = row.start_x + row.label_w))
    return row
}

def public BeginValueBox(key : string; row : PropertyRow) {
    same_line(g_row_value_same[key], (offset_from_start_x = row.start_x + row.avail - row.value_w))
}

//! Horizontal travel of the row label drag since the previous frame.
def public TakeRowDragPixels(key : string) : float => TakeDragPixels(g_row_drag[key])

//! Whole steps of the row label drag for an integer field.
def public TakeRowDragSteps(key : string; speed : float) : int => TakeDragSteps(g_row_drag[key], speed)

//! Drops the row state of one panel (`prefix` is its row-key prefix).
def public ClearPropertyRows(prefix : string) {
    var stale <- [for (key in keys(g_row_caption)); key; where starts_with(key, prefix)]
    for (key in stale) {
        erase(g_row_caption, key)
        erase(g_row_same, key)
        erase(g_row_value_same, key)
        erase(g_row_drag, key)
    }
}

//! True when any row of `prefix` is holding a label drag.
def public AnyPropertyDragActive(prefix : string) : bool {
    for (key, drag in keys(g_row_drag), values(g_row_drag)) {
        if (starts_with(key, prefix) && drag.active) {
            return true
        }
    }
    return false
}

//! Colour picker channels are 0..1 floats, the stored material/component colour is bytes.
def public UnpackColor(c : ubyte3) : float3 => float3(float(c.x), float(c.y), float(c.z)) * (1.0f / 255.0f)

def public UnpackColor(c : ubyte4) : float4 => float4(float(c.x), float(c.y), float(c.z), float(c.w)) * (1.0f / 255.0f)

def public PackColor(c : float3) : ubyte3 => ubyte3(PackColorByte(c.x), PackColorByte(c.y), PackColorByte(c.z))

def public PackColor(c : float4) : ubyte4 => ubyte4(PackColorByte(c.x), PackColorByte(c.y), PackColorByte(c.z), PackColorByte(c.w))

def private PackColorByte(value : float) : int {
    let v = clamp(value, 0.0f, 1.0f)
    return int(v * 255.0f + 0.5f)
}
