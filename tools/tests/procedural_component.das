options gen2
options relaxed_assign = false

//! The procedural recipe is an ordinary component: a generated mesh is authored in the scene
//! (a bridge cable, a shape) and rebuilt from its parameters, so the recipe must survive the
//! text round-trip with every parameter intact.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Model
require tryengine/render/Procedural
require tryengine/world/Prefab

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let eid = Spawn()
    EcsSet(eid, Name(value = "cable"))
    ApplyEntityTransform(eid, float3(1.0f, 2.0f, 3.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, ModelRender(mesh = 0ul, material = 0ul))
    EcsSet(eid, ProceduralMesh(shape = ProceduralShape.Tube, size = float3(1.0f, 2.0f, 3.0f), radius = 0.05f,
                               radius2 = 0.4f, segments = 8u, sides = 6u,
                               to = float3(0.0f, 0.0f, -5.0f), sag = 0.75f))

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Prefab, "cable")
    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the cable plan reads")
    Check(length(tpl.nodes) == 1, "the plan keeps one node")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the plan spawns one node")
    if (length(ids) != 1) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }

    var shape := ProceduralMesh()
    Check(EcsTryGet(ids[0], type<ProceduralMesh>, shape), "the recipe survives the round-trip")
    Check(shape.shape == ProceduralShape.Tube, "the shape id")
    Check(abs(shape.radius - 0.05f) < 1e-5f, "the tube radius")
    Check(abs(shape.radius2 - 0.4f) < 1e-5f, "the second radius")
    Check(shape.segments == 8u && shape.sides == 6u, "the tessellation counts")
    Check(abs(shape.to.z + 5.0f) < 1e-5f, "the end point")
    Check(abs(shape.sag - 0.75f) < 1e-5f, "the sag")
    Check(abs(shape.size.y - 2.0f) < 1e-5f, "the box extent")

    // A generated entity has no mesh uid: the appearance is the recipe plus a material, and the
    // renderer resolves the pointer later.
    let model = EcsGet(ids[0], type<ModelRender>)
    Check(model.mesh == 0ul, "a generated entity carries no artifact mesh")

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
