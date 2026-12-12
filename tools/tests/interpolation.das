options gen2
options relaxed_assign = false

//! The render interpolation pass. `UpdateWorldTransforms` composes the current pose; then
//! `UpdateRenderTransforms(alpha)` moves that pose towards the previous logical one and keeps
//! the current pose as the next previous. The order is the contract, so the checks below run
//! the two passes as a frame does.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Near(value : float; expected : float) : bool {
    return abs(value - expected) < 1e-3f
}

def private SpawnAt(pos : float3) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, pos, float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    return eid
}

//! One logical step for this entity: the authored transform moves, the world pass composes it.
def private MoveTo(eid : EntityId; x : float) {
    var t := EcsGet(eid, type<Transform>)
    t.position = float3(x, 0.0f, 0.0f)
    EcsSet(eid, t)
    UpdateWorldTransforms()
}

[export]
def main() : int {
    let eid = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    UpdateWorldTransforms()
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 0.0f), "a fresh entity sits at its authored position")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 0.0f),
          "the first previous pose equals the current one")

    // A logical step moves the entity to x = 10; the render pose is still the old one until the
    // blend runs, which is exactly what the fixed-step scheme wants.
    MoveTo(eid, 10.0f)
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 10.0f), "the world pass writes the current pose")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 0.0f), "the previous pose is still the old one")

    UpdateRenderTransforms(0.5f)
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 5.0f), "alpha 0.5 lands halfway between the poses")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 10.0f),
          "the blend remembers the current pose as the previous one")

    // The next frame starts from the composed pose again, not from the blended one.
    MoveTo(eid, 20.0f)
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 20.0f), "the world pass recomposes from Transform")
    UpdateRenderTransforms(0.5f)
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 15.0f), "the blend uses the last two logical poses")

    // alpha 1 draws the current pose: the editor's Edit mode relies on it.
    MoveTo(eid, 30.0f)
    UpdateRenderTransforms(1.0f)
    Check(Near(EcsGet(eid, type<WorldTransform>).position.x, 30.0f), "alpha 1 leaves the current pose alone")

    // A rotation blend has to stay a unit quaternion, not a lerped one.
    var t := EcsGet(eid, type<Transform>)
    t.rotation = quat_from_unit_vec_ang(float3(0.0f, 0.0f, 1.0f), PI * 0.5f)
    EcsSet(eid, t)
    UpdateWorldTransforms()
    UpdateRenderTransforms(0.5f)
    let blended = EcsGet(eid, type<WorldTransform>).rotation
    Check(Near(length(blended), 1.0f), "the blended rotation stays normalized")
    // Half of a 90 degree turn is 45: the quaternion of that turn has w = cos(22.5).
    Check(Near(blended.w, cos(PI * 0.125f)), "the blended rotation is the half angle")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
