options gen2
options relaxed_assign = false

module TransformSystem shared public

//! Keeps the derived world transform in sync with the authored hierarchy.
//!
//! `Transform` is the authored component: the Inspector edits it and a scene writes it.
//! `WorldTransform` is a separate, transient and hidden type, so the two cannot be confused
//! at a call site and the derived value never reaches a scene or a prefab. `Render.das`
//! reads `WorldTransform`.
//!
//! The hierarchy itself is the built-in `ChildOf` relationship: a parent is `ParentOf(eid)`,
//! the children in sibling order are `ChildrenOf(eid)`. Nothing here keeps links of its own,
//! and a reparent is one `AddChild`/`MoveChild` call, not a component rewrite. The previous
//! DECS pass built a flat work list because DECS iteration had no parent-before-child order;
//! a depth-first walk is that order by construction, so the list is gone.
//!
//! An entity without a `Transform` is a group node: it has no world of its own, and its
//! children start a hierarchy at their own local transform.

require math
require tryengine/ecs/Ecs
require tryengine/core/Profiling
require tryengine/ecs/Types

// A hierarchy this deep is a cycle in the parent links, not a scene.
let private MAX_HIERARCHY_DEPTH : int = 512

//! Composes a child's world transform from its parent's world transform and its local one.
def public ComposeWorld(parent : WorldTransform; local : Transform) : WorldTransform {
    return WorldTransform(
        position = parent.position + quat_mul_vec(parent.rotation, parent.scale * local.position),
        rotation = normalize(quat_mul(parent.rotation, local.rotation)),
        scale = parent.scale * local.scale
    )
}

//! The world transform of a root: the local one expressed in the world type.
def public MakeWorld(local : Transform) : WorldTransform {
    return WorldTransform(position = local.position, rotation = local.rotation, scale = local.scale)
}

//! Applies the authored transform and the derived one in one call. The world starts as the
//! local value; the next pass composes the hierarchy.
def public ApplyEntityTransform(eid : EntityId; transform : Transform) {
    EcsSet(eid, transform)
    EcsSet(eid, MakeWorld(transform))
}

//! Same, from the three values a creation site usually has at hand.
def public ApplyEntityTransform(eid : EntityId; position : float3; rotation : float4; scale : float3) {
    ApplyEntityTransform(eid, Transform(position = position, rotation = rotation, scale = scale))
}

def private ComposeNode(eid : EntityId; parent : WorldTransform; has_parent : bool; depth : int) {
    if (depth > MAX_HIERARCHY_DEPTH) {
        return
    }
    var local : Transform = Transform()
    let has_local = EcsTryGet(eid, type<Transform>, local)
    var world := parent
    if (has_local) {
        world = has_parent ? ComposeWorld(parent, local) : MakeWorld(local)
        // A scene stores the authored transform only: the derived one is added here, on the
        // first pass after the entities exist.
        EcsSet(eid, world)
    }
    for (child in ChildrenOf(eid)) {
        ComposeNode(child, world, has_local, depth + 1)
    }
}

//! Recomputes `WorldTransform` for every entity with a local Transform. Runs once per frame
//! after game/editor logic and before rendering. Each tree is walked from its root exactly
//! once: a node whose parent has a transform is reached through that parent.
[export, profile]
def UpdateWorldTransforms() {
    // Roots are collected inside the query and walked after it: adding the missing
    // `WorldTransform` moves the entity between archetypes, which a live query scope refuses.
    var roots : array<EntityId>
    query() $(eid : EntityId; t : Transform) {
        let parent = ParentOf(eid)
        if (parent != ECS_NULL_ENTITY && EcsHas(parent, type<Transform>)) {
            return
        }
        roots |> push(eid)
    }
    for (root in roots) {
        ComposeNode(root, WorldTransform(), false, 0)
    }
}

//! Composes the world transform of one subtree, using the parent's already composed world
//! when the entity has a parent. A prefab spawn uses this instead of a whole-scene pass: the
//! spawned entities are the only ones that changed.
def public UpdateWorldTransformsFor(root : EntityId) {
    var parent_world : WorldTransform = WorldTransform()
    var has_parent := false
    let parent = ParentOf(root)
    if (parent != ECS_NULL_ENTITY && EcsTryGet(parent, type<WorldTransform>, parent_world)) {
        has_parent = true
    }
    ComposeNode(root, parent_world, has_parent, 0)
}
