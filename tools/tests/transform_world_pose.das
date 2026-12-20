options gen2
options relaxed_assign = false

//! World-pose bridge used by physics on child entities: the composed pose of a child and the
//! conversion of a world pose back into the parent's local space.

require math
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

def Near3(a : float3; b : float3) : bool {
    return abs(a.x - b.x) < 1e-4f && abs(a.y - b.y) < 1e-4f && abs(a.z - b.z) < 1e-4f
}

[export]
def main() : int {
    let root = Spawn()
    // 90 degrees around Z, scale 2.
    ApplyEntityTransform(root, float3(10.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.7071068f, 0.7071068f),
                         float3(2.0f, 2.0f, 2.0f))
    let child = Spawn()
    ApplyEntityTransform(child, float3(1.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(root, child)

    let world = WorldTransformOf(child)
    Check(Near3(world.position, float3(10.0f, 2.0f, 0.0f)), "the child world pose composes parent, scale and rotation")

    // World (8, 4, 0) relative to the parent is (-2, 4, 0); divide by scale 2 -> (-1, 2, 0);
    // undo the 90 degree rotation -> (2, 1, 0).
    SetEntityWorldPose(child, WorldTransform(position = float3(8.0f, 4.0f, 0.0f),
                                            rotation = float4(0.0f, 0.0f, 0.0f, 1.0f)))
    let local = EcsGet(child, type<Transform>).position
    Check(Near3(local, float3(2.0f, 1.0f, 0.0f)), "a world pose writes back as the parent-local pose")

    // A group node without Transform breaks the chain: its child starts at its own local pose.
    let group = Spawn()
    AddChild(root, group)
    let leaf = Spawn()
    ApplyEntityTransform(leaf, float3(3.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(group, leaf)
    let leafWorld = WorldTransformOf(leaf)
    Check(Near3(leafWorld.position, float3(3.0f, 0.0f, 0.0f)),
          "a Transform-less parent resets the chain at the child's local pose")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
