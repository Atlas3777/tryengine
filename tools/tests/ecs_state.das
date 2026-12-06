options gen2
options relaxed_assign = false
options gc

//! The whole ECS world survives a snapshot round trip: archetype bytes rebuilt from the
//! snapshot and GC side tables (string/array components) restored from their chunks. This is
//! the Play/Stop and hot-reload path.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let root = Spawn()
    EcsSet(root, Name(value = "authored root"))
    ApplyEntityTransform(root, float3(1.0f, 2.0f, 3.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    let child = Spawn()
    EcsSet(child, Name(value = "authored child"))
    ApplyEntityTransform(child, float3(0.0f, 0.0f, 4.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(root, child)
    UpdateWorldTransforms()

    var snapshot <- Ecs::ecs_snapshot()
    var chunk_names : array<string>
    var chunk_data : array<array<uint8>>
    Ecs::SaveStateChunks(chunk_names, chunk_data)

    // The play world replaces the editor world completely.
    Ecs::ecs_reset()
    let play = Spawn()
    EcsSet(play, Name(value = "play world"))

    Ecs::ecs_restore(snapshot)
    Ecs::LoadStateChunks(chunk_names, chunk_data)
    UpdateWorldTransforms()

    Check(EcsIsAlive(root) && EcsIsAlive(child), "the entities come back")
    Check(EcsGet(root, type<Name>).value == "authored root", "a POD-owned string comes back")
    Check(EcsGet(child, type<Name>).value == "authored child", "the child keeps its own string")
    Check(EcsGet(root, type<Transform>).position == float3(1.0f, 2.0f, 3.0f),
          "the authored transform comes back")
    Check(ParentOf(child) == root, "the hierarchy comes back")
    Check(EcsGet(child, type<WorldTransform>).position == float3(1.0f, 2.0f, 7.0f),
          "the world transform is composed again")
    // `play` reused slot 0 with the same generation, so its handle now names the restored
    // root: a handle is a slot plus a generation, not a durable identity.
    Check(play == root, "restoring rewinds the slots the play world reused")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
