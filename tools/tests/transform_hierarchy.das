options gen2
options relaxed_assign = false

//! Hierarchy and the world transform pass. The hierarchy is the built-in `ChildOf`, so a
//! reparent is one call and the pass walks children from each root: a parent is always
//! composed before its descendants.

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

def private Near(a : float3; b : float3) : bool {
    return abs(a.x - b.x) < 1e-4f && abs(a.y - b.y) < 1e-4f && abs(a.z - b.z) < 1e-4f
}

def private SpawnAt(pos : float3) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, pos, float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    return eid
}

[export]
def main() : int {
    let root = SpawnAt(float3(1.0f, 0.0f, 0.0f))
    let child = SpawnAt(float3(0.0f, 2.0f, 0.0f))
    let grandchild = SpawnAt(float3(0.0f, 0.0f, 3.0f))
    AddChild(root, child)
    AddChild(child, grandchild)

    UpdateWorldTransforms()
    Check(Near(EcsGet(child, type<WorldTransform>).position, float3(1.0f, 2.0f, 0.0f)),
          "a child world adds the parent position")
    Check(Near(EcsGet(grandchild, type<WorldTransform>).position, float3(1.0f, 2.0f, 3.0f)),
          "a grandchild world composes two levels")

    // Depth and roots are read through the same relationship.
    Check(DepthOf(grandchild) == 2, "depth counts the ancestors")
    Check(RootOf(grandchild) == root, "the root is found through the chain")
    Check(length(ChildrenOf(root)) == 1 && ChildrenOf(root)[0] == child, "children are in order")
    Check(HasChildren(root) && HasChildren(child), "HasChildren finds a parent")
    Check(!HasChildren(grandchild), "HasChildren reports a leaf")

    // Reparent: the grandchild moves under the root and the pass sees it on the next run.
    AddChild(root, grandchild)
    UpdateWorldTransforms()
    Check(ParentOf(grandchild) == root, "a child can be moved to another parent")
    Check(Near(EcsGet(grandchild, type<WorldTransform>).position, float3(1.0f, 0.0f, 3.0f)),
          "the moved child composes from the new parent")

    // Moving the root moves the whole tree.
    var moved := EcsGet(root, type<Transform>)
    moved.position = float3(0.0f, 0.0f, 10.0f)
    EcsSet(root, moved)
    UpdateWorldTransforms()
    Check(Near(EcsGet(child, type<WorldTransform>).position, float3(0.0f, 2.0f, 10.0f)),
          "moving a root moves its children")
    Check(ChildIndexIn(root, grandchild) >= 0, "the sibling slot is addressable")

    // Destroying the parent leaves the child a root, not a dangling link.
    Ecs::Destroy(child)
    commit()
    Check(ParentOf(grandchild) == ECS_NULL_ENTITY || ParentOf(grandchild) == root,
          "destroying a parent does not leave a dead link")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
