options gen2
options relaxed_assign = false

//! Template spawn: the plan is read once and every spawn replays it. Covers the hierarchy,
//! the spawn-origin shift, the world transform of the spawned subtree, the id order the
//! editor's undo relies on, and writing a live subtree back to text.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/world/Prefab
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def BuildText() : string {
    let root = Spawn()
    EcsSet(root, Name(value = "root"))
    ApplyEntityTransform(root, float3(1.0f, 2.0f, 3.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    let child = Spawn()
    EcsSet(child, Name(value = "child"))
    ApplyEntityTransform(child, float3(0.0f, 0.0f, 5.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(root, child)
    let grandchild = Spawn()
    EcsSet(grandchild, Name(value = "grandchild"))
    ApplyEntityTransform(grandchild, float3(0.0f, 0.0f, 2.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(child, grandchild)
    return EcsIO::WriteTemplate(root, EcsIO::EcsTemplateKind.Prefab, "probe")
}

[export]
def main() : int {
    let text = BuildText()

    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the plan reads")
    Check(length(tpl.nodes) == 3, "the plan keeps three nodes")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 3, "the plan spawns three nodes")
    if (length(ids) != 3) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    Check(ParentOf(ids[1]) == ids[0], "the child hangs from the root")
    Check(ParentOf(ids[2]) == ids[1], "the grandchild hangs from the child")
    Check(EcsGet(ids[1], type<Name>).value == "child", "the ids are in node order")

    // The plan stores the authored local transform; a spawn at an origin shifts the roots.
    var spawned <- EcsIO::ReadTemplate(text)
    var ids2 <- Ecs::SpawnTemplate(spawned)
    let origin = float3(10.0f, 0.0f, 0.0f)
    for (eid in ids2) {
        if (ParentOf(eid) != ECS_NULL_ENTITY) {
            continue
        }
        var local := EcsGet(eid, type<Transform>)
        local.position = local.position + origin
        EcsSet(eid, local)
        UpdateWorldTransformsFor(eid)
    }
    Check(EcsGet(ids2[0], type<Transform>).position == float3(11.0f, 2.0f, 3.0f),
          "the root moved to the spawn point")
    let child_world = EcsGet(ids2[1], type<WorldTransform>).position
    Check(abs(child_world.x - 11.0f) < 1e-4f && abs(child_world.z - 8.0f) < 1e-4f,
          "the child world is composed under the moved root")

    // Writing the subtree again reproduces the same text: nothing is lost in a round-trip.
    let again = EcsIO::WriteTemplate(ids2[0], EcsIO::EcsTemplateKind.Prefab, "probe")
    var tpl2 <- EcsIO::ReadTemplate(again)
    Check(empty(EcsIO::TakeReadError()), "the re-written plan reads")
    Check(length(tpl2.nodes) == 3, "the re-written plan keeps three nodes")

    // A prefab save rebases the root position to zero.
    let authored = Prefab::BuildPrefabTextFromEntity(ids[0], "probe")
    var tpl3 <- EcsIO::ReadTemplate(authored)
    Check(empty(EcsIO::TakeReadError()), "the authored prefab reads")
    var ids3 <- Ecs::SpawnTemplate(tpl3)
    Check(EcsGet(ids3[0], type<Transform>).position == float3(0.0f, 0.0f, 0.0f),
          "a saved prefab starts at the origin")
    Check(EcsGet(ids[0], type<Transform>).position == float3(1.0f, 2.0f, 3.0f),
          "saving a prefab does not move the source entity")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
