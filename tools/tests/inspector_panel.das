options gen2
options relaxed_assign = false
options gc

//! The Inspector draws one component header per component and a remove button on that same
//! header row. The nodes, the `same_line` and the separator all run inside a loop, so a
//! shared widget call site panics ("rendered twice") only when the panel is actually drawn.
//! This renders a real selection in a headless ImGui context; compiling the module cannot see
//! the mistake.

require math
require tryengine/content/AssetKind
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/inspect/Inspect
require tryeditor/panels/scene/Inspector
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/UndoRedo

enum ProbeMode : int {
    Idle = 0
    Walk = 1
    Run = 2
}

//! The Inspector draws an enum field as a combo; the schema is where the labels come from.
[Component]
struct ProbeSwitch {
    mode : ProbeMode
    gain : float = 0.5f
}

//! A vector is one row of per-axis drags whatever its range; holding the row label moves every
//! axis by the same amount, so a uniform box is edited in one gesture.
[Component]
struct ProbeVector {
    @min = 0.0
    @max = 2.0
    uniform3 : float3
    free3    : float3
}

//! Two numeric fields, one bounded: the row layout puts the label first, the slider in the
//! middle and the value box at the right edge, and the value boxes of different rows share
//! that edge.
[Component]
struct ProbeNumbers {
    @min = 0.0
    @max = 1.0
    bounded : float
    @min = 0.0
    @max = 1.0
    bounded2 : float
    free : float
}

require imgui
require imgui_app_headless
require imgui/imgui_boost_runtime
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! Holds the row label (the text left of the widget) and moves it `dx` pixels to the right.
def private DragRowLabel(box : float4; dx : float) {
    let y = (box.y + box.w) * 0.5f
    let x = box.x - 40.0f
    synth_mouse_move(x, y)
    RenderInspector(1)
    synth_mouse_button(0, 1)
    RenderInspector(1)
    synth_mouse_move(x + dx, y)
    RenderInspector(1)
    synth_mouse_button(0, 0)
    RenderInspector(1)
}

def private RenderInspector(frames : int) {
    for (_ in range(frames)) {
        begin_frame()
        NewFrame()
        DrawInspector()
        Render()
        end_of_frame()
    }
}

[export]
def main() : int {
    CreateContext(null)
    DisableIniPersistence()
    imgui_headless_init_fonts()
    imgui_headless_set_display_size(1024.0f, 640.0f)

    // Three non-hidden components (plus the transient ones the catalog skips) is the state
    // that draws several component headers in one frame.
    let eid = Spawn()
    EcsSet(eid, Name(value = "inspector probe"))
    EcsSet(eid, Transform())
    EcsSet(eid, ModelRender())
    EcsSet(eid, PointLight())
    EcsSet(eid, ProbeSwitch(mode = ProbeMode.Run))
    EcsSet(eid, ProbeNumbers(bounded = 0.25f, bounded2 = 0.75f, free = 3.0f))
    EcsSet(eid, ProbeVector(uniform3 = float3(0.4f, 0.6f, 0.8f), free3 = float3(1.0f, 2.0f, 3.0f)))

    // The mesh field is an asset reference: the Inspector draws it with the picker (and
    // with the editable path) instead of a raw uint64 guid.
    let index = EcsComponentIndexByName("ModelRender")
    Check(index >= 0, "ModelRender is in the component catalog")
    if (index >= 0) {
        // The schema carries enum accessors as lambdas, so filling and releasing the array is
        // unsafe, exactly as it is inside the panel.
        unsafe {
            var inscope fields : array<InspectField>
            let info & = g_ecs_catalog[index]
            info.schema(fields)
            var mesh_is_asset = false
            for (field in fields) {
                if (field.name == "mesh") {
                    let asset = ParseAssetField(field.annotations)
                    mesh_is_asset = asset.has && asset.ext == ".mesh"
                }
            }
            Check(mesh_is_asset, "ModelRender.mesh is an @asset field")
        }
    }

    // An enum field carries its labels in the schema: the panel must not guess a widget from
    // the type name, and the row has to render inside the component loop.
    let switch_index = EcsComponentIndexByName("ProbeSwitch")
    Check(switch_index >= 0, "ProbeSwitch is in the component catalog")
    if (switch_index >= 0) {
        unsafe {
            var inscope fields : array<InspectField>
            let info & = g_ecs_catalog[switch_index]
            info.schema(fields)
            var mode_labels = 0
            for (field in fields) {
                if (field.name == "mode") {
                    Check(length(field.enum_names) == 3, "the enum field carries all labels")
                    Check(field.enum_values[2] == 2l, "the enum field carries the values")
                    if (length(field.enum_names) > 2) {
                        Check(field.enum_names[2] == "Run", "the label is the enum entry name")
                    }
                    mode_labels = length(field.enum_names)
                }
            }
            Check(mode_labels == 3, "the enum field is in the component schema")
        }
    }

    selected_eid = eid
    RenderInspector(3)

    // The rendered row geometry, from the widget registry the panel's widgets register into.
    // The slider is the widget slot, `numeric_value` is the pinned value box.
    let raw = EcsRaw(eid)
    let base = "INSPECTOR_WIN/{raw}_ProbeNumbers"
    let slider_key = "{base}/bounded/numeric"
    let value_key = "{base}/bounded/numeric_value"
    let slider2_key = "{base}/bounded2/numeric"
    let value2_key = "{base}/bounded2/numeric_value"
    let free_key = "{base}/free/numeric"
    let free_value_key = "{base}/free/numeric_value"
    Check(key_exists(g_registry, slider_key), "the slider is registered under its row path")
    Check(key_exists(g_registry, value_key), "the value box is registered under its row path")
    // An unbounded value is one widget: no second input box next to itself.
    Check(key_exists(g_registry, free_key), "an unbounded value is drawn as a drag")
    Check(!key_exists(g_registry, free_value_key), "an unbounded value has no second value box")
    if (key_exists(g_registry, slider_key) && key_exists(g_registry, value_key)) {
        let slider_box = g_registry[slider_key].bbox
        let value_box = g_registry[value_key].bbox
        Check(slider_box.z > slider_box.x, "the slider has a width")
        Check(value_box.z > value_box.x, "the value box has a width")
        Check(slider_box.z <= value_box.x + 2.0f, "the slider ends before the value box starts")
        if (key_exists(g_registry, slider2_key) && key_exists(g_registry, value2_key)) {
            let slider2_box = g_registry[slider2_key].bbox
            let value2_box = g_registry[value2_key].bbox
            Check(abs(value_box.z - value2_box.z) < 1.0f, "value boxes share the right edge")
            Check(abs(slider_box.x - slider2_box.x) < 1.0f, "sliders share the left edge")
        }
        if (key_exists(g_registry, free_key)) {
            let free_box = g_registry[free_key].bbox
            Check(abs(slider_box.x - free_box.x) < 1.0f, "all values share the left column")
            Check(abs(value_box.z - free_box.z) < 1.0f, "an unbounded value ends at the same right edge")
        }
    }

    // A vector keeps its per-axis drags whether it has a range or not: a single bar cannot show
    // a vector that is not uniform. Rendering alone must not change the stored value.
    let vector_base = "INSPECTOR_WIN/{raw}_ProbeVector"
    let uniform_key = "{vector_base}/uniform3/vec3"
    let free_key3 = "{vector_base}/free3/vec3"
    Check(key_exists(g_registry, uniform_key), "an annotated vector keeps its per-axis drag")
    Check(key_exists(g_registry, free_key3), "an unbounded vector keeps its per-axis drag")
    Check(!key_exists(g_registry, "{vector_base}/uniform3/vector"), "a vector has no single-handle slider")
    Check(EcsGet(eid, type<ProbeVector>).uniform3 == float3(0.4f, 0.6f, 0.8f),
          "rendering does not shift a vector the user did not touch")

    // The label drag is the shared handle: every axis takes the same step, so the vector keeps
    // its shape. 50 px at the default speed of 0.01 is +0.5 on each axis.
    if (key_exists(g_registry, uniform_key) && key_exists(g_registry, free_key3)) {
        DragRowLabel(g_registry[uniform_key].bbox, 50.0f)
        let moved = EcsGet(eid, type<ProbeVector>).uniform3
        let dx = moved.x - 0.4f
        Check(dx > 0.0f, "dragging the label to the right grows the vector")
        Check(abs((moved.y - 0.6f) - dx) < 1e-4f && abs((moved.z - 0.8f) - dx) < 1e-4f,
              "every axis moved by the same amount")
        Check(moved.z <= 2.0f, "the label drag stays inside @max")
        Check(EcsGet(eid, type<ProbeVector>).free3 == float3(1.0f, 2.0f, 3.0f),
              "the label drag edits its own row only")

        // No @min/@max is no reason to lose the gesture: an unbounded vector drifts the same way.
        DragRowLabel(g_registry[free_key3].bbox, -20.0f)
        let free3 = EcsGet(eid, type<ProbeVector>).free3
        Check(free3.x < 1.0f, "an unbounded vector follows the label drag too")
        Check(abs((free3.y - 2.0f) - (free3.x - 1.0f)) < 1e-4f,
              "an unbounded vector moves as a whole")
    }

    DestroyContext(null)
    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("INSPECTOR PANEL OK\n")
    return 0
}
