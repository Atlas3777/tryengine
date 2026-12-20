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

//! World pose of one entity composed through its live Transform chain. Physics works in
//! world space, so a collider on a prefab child must not use the child's local Transform.
//! The chain stops at an entity without a parent Transform: such a parent is a group node and
//! its child starts a hierarchy at its own local Transform, the same rule the full pass uses.
def public WorldTransformOf(eid : EntityId) : WorldTransform {
    var chain : array<EntityId>
    var cur = eid
    while (cur != ECS_NULL_ENTITY) {
        if (!EcsHas(cur, type<Transform>)) break
        chain |> push(cur)
        let parent = ParentOf(cur)
        if (parent == ECS_NULL_ENTITY) break
        if (!EcsHas(parent, type<Transform>)) break
        cur = parent
    }
    var world = WorldTransform()
    var has_parent = false
    var i = length(chain) - 1
    while (i >= 0) {
        var local = Transform()
        if (EcsTryGet(chain[i], type<Transform>, local)) {
            world = has_parent ? ComposeWorld(world, local) : MakeWorld(local)
            has_parent = true
        }
        i--
    }
    return world
}

//! Writes a world pose back to an entity's local Transform. A prefab child belongs to its
//! parent's space, so a physics result in world space is converted through the parent's world
//! pose. The entity's own scale is preserved: a body never changes scale.
def public SetEntityWorldPose(eid : EntityId; world : WorldTransform) {
    var local = Transform()
    if (!EcsTryGet(eid, type<Transform>, local)) return
    let parent = ParentOf(eid)
    if (parent != ECS_NULL_ENTITY && EcsHas(parent, type<Transform>)) {
        let parent_world = WorldTransformOf(parent)
        let inverse = quat_conjugate(parent_world.rotation)
        let relative = world.position - parent_world.position
        let sx = abs(parent_world.scale.x) > 1e-6f ? parent_world.scale.x : 1.0f
        let sy = abs(parent_world.scale.y) > 1e-6f ? parent_world.scale.y : 1.0f
        let sz = abs(parent_world.scale.z) > 1e-6f ? parent_world.scale.z : 1.0f
        let scaled = float3(relative.x / sx, relative.y / sy, relative.z / sz)
        local.position = quat_mul_vec(inverse, scaled)
        local.rotation = normalize(quat_mul(inverse, world.rotation))
    } else {
        local.position = world.position
        local.rotation = world.rotation
    }
    EcsSet(eid, local)
}

//! Applies the authored transform and the derived one in one call. The world starts as the
//! local value; the next pass composes the hierarchy.
def public ApplyEntityTransform(eid : EntityId; transform : Transform) {
    EcsSet(eid, transform)
    let world = MakeWorld(transform)
    EcsSet(eid, world)
    EcsSet(eid, PrevWorldTransform(position = world.position, rotation = world.rotation, scale = world.scale))
    EcsSet(eid, PrevRenderTransform(position = world.position, rotation = world.rotation, scale = world.scale))
    EcsSet(eid, LastDrawnTransform(position = world.position, rotation = world.rotation, scale = world.scale))
}

//! Same, from the three values a creation site usually has at hand.
def public ApplyEntityTransform(eid : EntityId; position : float3; rotation : float4; scale : float3) {
    ApplyEntityTransform(eid, Transform(position = position, rotation = rotation, scale = scale))
}

// One node waiting to be composed. The walk is an explicit stack rather than recursion so
// that a single child buffer can be reused for the whole pass: `ChildrenOf` allocates and
// sorts per node, which costs more than the composition itself.
struct private Frame {
    eid        : EntityId
    parent     : WorldTransform = WorldTransform()
    has_parent : bool
    depth      : int
}

//! Composes every node on the stack, parents before children. A node is popped before its
//! children are pushed, so the stack holds the world of every ancestor already composed.
def private ComposeFrames(var stack : array<Frame>) {
    var children : array<EntityId>
    while (!empty(stack)) {
        let frame = stack[length(stack) - 1]
        stack |> pop
        if (frame.depth > MAX_HIERARCHY_DEPTH) {
            continue
        }
        var world := frame.parent
        var has_local := false
        // Direct column access instead of `EcsTryGet`/`EcsSet`: this pass runs over every
        // node of every tree each frame, and a hash lookup per component is most of it.
        let local_ptr = unsafe(EcsPtr(frame.eid, type<Transform>))
        if (local_ptr != null) {
            has_local = true
            let local = *unsafe(reinterpret<Transform?>(local_ptr))
            world = frame.has_parent ? ComposeWorld(frame.parent, local) : MakeWorld(local)
            let world_ptr = unsafe(EcsPtr(frame.eid, type<WorldTransform>))
            if (world_ptr != null) {
                *unsafe(reinterpret<WorldTransform?>(world_ptr)) = world
            } else {
                // A scene stores the authored transform only: the derived one is added here,
                // on the first pass after the entities exist. The previous pose starts equal
                // to it, so the first interpolation has something to blend from.
                EcsSet(frame.eid, world)
                EcsSet(frame.eid, PrevWorldTransform(position = world.position, rotation = world.rotation,
                                                     scale = world.scale))
                EcsSet(frame.eid, PrevRenderTransform(position = world.position, rotation = world.rotation,
                                                      scale = world.scale))
                EcsSet(frame.eid, LastDrawnTransform(position = world.position, rotation = world.rotation,
                                                     scale = world.scale))
            }
        }
        ChildrenInto(frame.eid, children)
        for (child in children) {
            stack |> push(Frame(eid = child, parent = world, has_parent = has_local, depth = frame.depth + 1))
        }
    }
}

//! Recomputes `WorldTransform` for every entity with a local Transform. A simulation calls it
//! at the start of the frame and once after every fixed tick, so the rendered pose never keeps
//! the blend of the previous frame; an editor without a simulation calls it once per frame.
//! Each tree is walked from its root exactly once: a node whose parent has a transform is
//! reached through that parent.
[export, profile]
def UpdateWorldTransforms() {
    // Roots are collected inside the query and walked after it: adding the missing
    // `WorldTransform` moves the entity between archetypes, which a live query scope refuses.
    //
    // A query hands rows out archetype by archetype, and the parent is a property of the
    // archetype (the `ChildOf` pair carries the target), so the root test runs once per
    // archetype instead of once per row.
    var roots : array<EntityId>
    var last_archetype := -1
    var is_root_archetype := false
    query() $(eid : EntityId; t : Transform) {
        let ai = ecs_entity_archetype(eid)
        if (ai != last_archetype) {
            last_archetype = ai
            var arch & = ecs_archetype(ai)
            let parent = ArchetypeParent(arch)
            is_root_archetype = parent == ECS_NULL_ENTITY || !EcsHas(parent, type<Transform>)
        }
        if (!is_root_archetype) {
            return
        }
        roots |> push(eid)
    }
    var stack : array<Frame>
    stack |> reserve(length(roots))
    for (root in roots) {
        stack |> push(Frame(eid = root, parent = WorldTransform(), has_parent = false, depth = 0))
    }
    ComposeFrames(stack)
}

//! Remembers the composed pose of the step that is about to end as the previous one. A fixed
//! tick calls it before the tick moves anything, while `WorldTransform` still holds the pose of
//! the step before: both endpoints of the render interpolation are then poses of the logical
//! grid, a step apart.
//!
//! Called on every frame instead (from the render pass), the previous pose collapses onto the
//! current one on every frame without a tick, and the interpolation turns into a stall plus a
//! jump. `Interpolation` documents the whole order.
[profile]
def SnapshotPrevWorldTransforms() {
    query() $(eid : EntityId; world : WorldTransform; prev : PrevWorldTransform) {
        prev.position = world.position
        prev.rotation = world.rotation
        prev.scale = world.scale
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
    var stack : array<Frame>
    stack |> push(Frame(eid = root, parent = parent_world, has_parent = has_parent, depth = 0))
    ComposeFrames(stack)
}
