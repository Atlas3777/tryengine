options gen2
options relaxed_assign = false
options gc

//! The Inspector draws one component header per component and a remove button on that same
//! header row. The nodes, the `same_line` and the separator all run inside a loop, so a
//! shared widget call site panics ("rendered twice") only when the panel is actually drawn.
//! This renders a real selection in a headless ImGui context; compiling the module cannot see
//! the mistake.

require tryengine/content/AssetKind
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/inspect/Inspect
require tryeditor/panels/scene/Inspector
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/UndoRedo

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

    // The mesh field is an asset reference: the Inspector draws it with the picker (and
    // with the editable path) instead of a raw uint64 guid.
    let index = EcsComponentIndexByName("ModelRender")
    Check(index >= 0, "ModelRender is in the component catalog")
    if (index >= 0) {
        var inscope fields : array<InspectField>
        let info & = unsafe(g_ecs_catalog[index])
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

    selected_eid = eid
    RenderInspector(3)

    DestroyContext(null)
    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("INSPECTOR PANEL OK\n")
    return 0
}
