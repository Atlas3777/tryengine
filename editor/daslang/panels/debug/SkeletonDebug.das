options gen2
options relaxed_assign = false

module SkeletonDebug shared public

//! Editor overlay: the skeleton of the selected entity as lines between joints, with a small
//! cross on each joint and the selected joint in red.
//!
//! Tied to the selection on purpose — nothing is added to the game content and nothing has to
//! be removed before shipping. It also works in Play, so a clip (once clips land) is visible
//! without extra debug components.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryeditor/panels/debug/DebugRender
require tryeditor/panels/scene/Hierarchy

let private CROSS : float = 0.03f
let private MAX_DEPTH : int = 512

def private WorldPos(eid : EntityId) : float3 {
    var world := WorldTransform()
    if (EcsTryGet(eid, type<WorldTransform>, world)) {
        return world.position
    }
    return float3(0.0f, 0.0f, 0.0f)
}

def private Cross(p : float3; color : Color) {
    AddLine(p - float3(CROSS, 0.0f, 0.0f), p + float3(CROSS, 0.0f, 0.0f), color)
    AddLine(p - float3(0.0f, CROSS, 0.0f), p + float3(0.0f, CROSS, 0.0f), color)
    AddLine(p - float3(0.0f, 0.0f, CROSS), p + float3(0.0f, 0.0f, CROSS), color)
}

//! The nearest `Skeleton` ancestor; a selected mesh node is a sibling of the rig root, so the
//! search then falls back to the model root's subtree.
def private SkeletonOf(eid : EntityId) : EntityId {
    var cur := eid
    var depth := 0
    while (cur != INVALID_ENTITY_ID && depth < MAX_DEPTH) {
        if (EcsHas(cur, type<Skeleton>)) {
            return cur
        }
        cur = ParentOf(cur)
        depth += 1
    }

    var root := eid
    depth = 0
    var parent := ParentOf(root)
    while (parent != INVALID_ENTITY_ID && depth < MAX_DEPTH) {
        root = parent
        parent = ParentOf(root)
        depth += 1
    }

    var found := INVALID_ENTITY_ID
    ForEachDescendant(root) $(child : EntityId; child_depth : int) {
        if (found != INVALID_ENTITY_ID) {
            return
        }
        if (EcsHas(child, type<Skeleton>)) {
            found = child
        }
    }
    return found
}

//! Closest ancestor that is a joint or the skeleton root itself.
def private ParentJoint(eid : EntityId; skeleton : EntityId) : EntityId {
    var cur := ParentOf(eid)
    var depth := 0
    while (cur != INVALID_ENTITY_ID && depth < MAX_DEPTH) {
        if (cur == skeleton || EcsHas(cur, type<Joint>)) {
            return cur
        }
        cur = ParentOf(cur)
        depth += 1
    }
    return INVALID_ENTITY_ID
}

def public DrawSelectedSkeleton() {
    if (selected_eid == INVALID_ENTITY_ID || !EcsIsAlive(selected_eid)) {
        return
    }
    let skeleton = SkeletonOf(selected_eid)
    if (skeleton == INVALID_ENTITY_ID) {
        return
    }

    Cross(WorldPos(skeleton), Color.Yellow)
    ForEachDescendant(skeleton) $(child : EntityId; depth : int) {
        var joint := Joint()
        if (!EcsTryGet(child, type<Joint>, joint)) {
            return
        }
        let from = ParentJoint(child, skeleton)
        if (from != INVALID_ENTITY_ID) {
            AddLine(WorldPos(from), WorldPos(child), Color.Green)
        }
        Cross(WorldPos(child), child == selected_eid ? Color.Red : Color.Grey)
    }
}
