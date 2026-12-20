options gen2
options relaxed_assign = false

//! Scene saving filters roots through callbacks registered by the hosting layer: the editor
//! keeps its viewport camera out this way, while authored cameras are saved whether or not
//! they carry `MainCameraTag`.

require strings
require daslib/strings_boost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/world/Scene

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! Stands in for the editor's own camera marker: the scene layer only sees the filter.
[Component(hidden, transient)]
struct EditorOnlyRoot {
    marker : uint8 = 0u
}

def private KeepSceneRoot(eid : EntityId) : bool {
    return !EcsHas(eid, type<EditorOnlyRoot>)
}

[export]
def main() : int {
    RegisterSceneRootFilter(@@KeepSceneRoot)
    Scene::LoadEmptyScene()

    let main_camera = Spawn()
    EcsSet(main_camera, Name(value = "Main Camera"))
    EcsSet(main_camera, Camera())
    EcsSet(main_camera, MainCameraTag())

    let second_camera = Spawn()
    EcsSet(second_camera, Name(value = "Second Camera"))
    EcsSet(second_camera, Camera())

    let editor_camera = Spawn()
    EcsSet(editor_camera, Name(value = "Editor Camera"))
    EcsSet(editor_camera, Camera())
    EcsSet(editor_camera, EditorOnlyRoot())

    let text = Scene::SaveSceneText()
    Check(contains(text, "Main Camera"), "the main camera is saved")
    Check(contains(text, "Second Camera"), "a camera without MainCameraTag is saved")
    Check(!contains(text, "Editor Camera"), "a root rejected by the filter is not saved")

    let captured = Scene::CaptureSceneText()
    Check(contains(captured, "Second Camera") && !contains(captured, "Editor Camera"),
          "the in-memory capture uses the same root filter")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
