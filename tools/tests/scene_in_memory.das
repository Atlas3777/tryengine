options gen2
options relaxed_assign = false

//! In-memory scene apply: the editor's Play Current Scene serializes the live world and asks
//! `Scene::LoadText` to spawn that text as a fresh scene. The world is not on disk and the
//! editor does not save it, so the test builds the text from live entities, drops the world,
//! and checks that the scene's scripts attach and the loaded event fires with its identity.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/world/Scene

var g_failures : int
var g_attached : int
var g_attached_value : int
var g_loaded_name = ""
var g_loaded_path = ""
var g_loaded_empty = true

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[Script]
struct Probe {
    value : int = 0

    [on_attach]
    def OnAttach() {
        g_attached++
        g_attached_value = entity.value
    }
}

def private OnLoaded(name, path : string; empty : bool) {
    g_loaded_name = name
    g_loaded_path = path
    g_loaded_empty = empty
}

[export]
def main() : int {
    RegisterSceneLoadedListener(@@OnLoaded)
    Ecs::ecs_reset()

    let eid = Spawn()
    EcsSet(eid, Name(value = "Probe"))
    EcsSet(eid, Probe__value(value = 7))
    AttachProbe(eid)
    Ecs::ecs_barrier()
    Check(g_attached == 1, "the live world attaches its script")

    var roots : array<EntityId>
    roots |> push(eid)
    let text = EcsIO::WriteTemplateRoots(roots, EcsIO::EcsTemplateKind.Scene, "probe")
    Check(!empty(text), "the live scene serializes to text")

    // Everything below is the fresh scene: the old entity and its attach are gone.
    g_attached = 0
    g_attached_value = 0
    let applied = Scene::LoadText(text, "probe", "game/content/probe.scene")
    Check(applied, "LoadText applies the in-memory scene")
    Check(g_attached == 1, "the loaded scene attaches its script once")
    Check(g_attached_value == 7, "the script starts with the serialized field")
    Check(g_loaded_name == "probe", "the scene loaded event carries the name")
    Check(g_loaded_path == "game/content/probe.scene", "the scene loaded event carries the path")
    Check(!g_loaded_empty, "an applied document is not the initial empty scene")
    Check(Scene::GetSceneName() == "probe", "the active scene is the applied one")
    Check(Scene::GetScenePath() == "game/content/probe.scene", "the active scene path is the applied one")

    var probes = 0
    query() $(eid : EntityId; probe : Probe__value) {
        var name = Name()
        if (EcsTryGet(eid, type<Name>, name) && name.value == "Probe" && probe.value == 7) {
            probes++
        }
    }
    Check(probes == 1, "the applied world has the serialized entity")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
