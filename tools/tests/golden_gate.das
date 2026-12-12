options gen2
options relaxed_assign = false

//! The suspension bridge is authored content: its prefab is generated text, so this test keeps
//! the text loadable and the cable recipes intact. It parses the file, spawns the plan and
//! counts the shapes; a typo in a component field would fail the parse instead of silently
//! producing an empty node.

require math
require daslib/fio
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/render/Procedural
require tryengine/world/Prefab

let private kNodes = 42
let private kTubes = 24
let private kBoxes = 17

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let text = fread("tools/tests/fixtures/golden_gate.prefab")
    Check(!empty(text), "the prefab file reads")

    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the plan reads")
    Check(length(tpl.nodes) == kNodes, "the bridge keeps {kNodes} nodes")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == kNodes, "the plan spawns {kNodes} nodes")
    if (length(ids) != kNodes) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }

    // The root is a transform only: rotating the bridge is rotating one entity.
    var root_shape := ProceduralMesh()
    Check(!EcsTryGet(ids[0], type<ProceduralMesh>, root_shape), "the root carries no recipe")

    var recipes = 0
    var tubes = 0
    for (eid in ids) {
        var shape := ProceduralMesh()
        if (!EcsTryGet(eid, type<ProceduralMesh>, shape)) {
            continue
        }
        recipes++
        if (shape.shape == ProceduralShape.Tube) {
            tubes++
            Check(shape.radius > 0.0f, "a cable has a radius")
            Check(length(shape.to) > 0.0f, "a cable has an end point")
        }
    }
    Check(recipes == kNodes - 1, "every child carries a recipe")
    Check(tubes == kTubes, "cables and hangers are tubes ({kTubes})")
    Check(recipes - tubes == kBoxes, "the structure is boxes ({kBoxes})")

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
