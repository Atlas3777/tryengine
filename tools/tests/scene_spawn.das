options gen2
options relaxed_assign = false

//! A scene spawns from its own document. Scene and prefab share one template format, so the
//! prefab side lives in prefab_spawn.das and only the `kind` in the document differs; this
//! test covers the scene side and the engine components a scene authors by hand.
//!
//! The fixture belongs to the suite: a scene a test spawns is a test asset, not the content of
//! some game project, so it sits under fixtures/ and the engine can check scenes on a checkout
//! that has no game at all.

require daslib/fio
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types

let private kScenePath = "tools/tests/fixtures/content/sample.scene"
let private kNodes = 3

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let text = fread(kScenePath)
    Check(!empty(text), "the scene fixture is readable")

    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the scene document parses")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == kNodes, "spawn makes one entity per authored node")

    var cameras = 0
    var lights = 0
    var named = 0
    for (eid in ids) {
        if (EcsHas(eid, type<Camera>)) {
            cameras++
        }
        if (EcsHas(eid, type<DirectionalLight>)) {
            lights++
        }
        if (EcsHas(eid, type<Name>)) {
            named++
        }
    }
    Check(cameras == 1, "the camera node becomes a Camera entity")
    Check(lights == 1, "the light node becomes a DirectionalLight entity")
    Check(named == kNodes, "every authored node keeps its Name")

    // Components carry the authored values, not defaults: a parse that drops a field would
    // still spawn the right number of entities.
    for (eid in ids) {
        if (EcsHas(eid, type<Camera>)) {
            Check(EcsGet(eid, type<Camera>).fov == 70.0f, "the camera keeps the authored fov")
        }
    }

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
