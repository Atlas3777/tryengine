options gen2
options relaxed_assign = false

//! The render interpolation pass. A fixed tick snapshots the composed pose it is about to
//! replace (`SnapshotPrevWorldTransforms`), the world pass composes the new one, and
//! `UpdateRenderTransforms(alpha)` blends between them without moving either endpoint. The
//! order is the contract, so the checks below run the passes the way a frame does.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryengine/physics/Physics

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

def private Drawn(eid : EntityId) : float {
    return EcsGet(eid, type<WorldTransform>).position.x
}

//! The pose the renderer reports as the previous frame's: where motion vectors reproject to.
def private PreviousDrawn(eid : EntityId) : float {
    return EcsGet(eid, type<PrevRenderTransform>).position.x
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
    Check(Near(Drawn(eid), 0.0f), "a fresh entity sits at its authored position")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 0.0f),
          "the first previous pose equals the current one")

    UpdateRenderTransforms(0.5f)
    Check(Near(Drawn(eid), 0.0f), "nothing has been drawn before, so the first blend stays put")
    Check(Near(PreviousDrawn(eid), 0.0f), "the first frame has no motion to reproject")

    // One logical step: the tick snapshots the pose it is about to replace, then composes the
    // new one.
    SnapshotPrevWorldTransforms()
    MoveTo(eid, 10.0f)
    Check(Near(Drawn(eid), 10.0f), "the world pass writes the current pose")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 0.0f), "the previous pose is still the old one")

    UpdateRenderTransforms(0.5f)
    Check(Near(Drawn(eid), 5.0f), "alpha 0.5 lands halfway between the poses")
    Check(Near(EcsGet(eid, type<PrevWorldTransform>).position.x, 0.0f),
          "the blend leaves the previous pose alone: it belongs to the fixed loop")
    // Motion vectors reproject to where the pixel was drawn last frame, which is still the pose
    // of the frame before: the object has moved, and the vectors have to say so.
    Check(Near(PreviousDrawn(eid), 0.0f), "the previous drawn pose is the one the last frame drew")

    // A frame without a tick keeps both endpoints, so the drawn pose follows the growing alpha
    // instead of sitting on the last composed pose.
    UpdateWorldTransforms()
    Check(Near(Drawn(eid), 10.0f), "the world pass drops the blend of the previous frame")
    UpdateRenderTransforms(0.75f)
    Check(Near(Drawn(eid), 7.5f), "a frame without a tick moves the drawn pose by its alpha alone")
    Check(Near(PreviousDrawn(eid), 5.0f), "the motion vector pose follows one frame behind the blend")

    // alpha 1 draws the current pose: the editor's Edit mode relies on it.
    UpdateWorldTransforms()
    UpdateRenderTransforms(1.0f)
    Check(Near(Drawn(eid), 10.0f), "alpha 1 leaves the current pose alone")

    // A rotation blend has to stay a unit quaternion, not a lerped one.
    SnapshotPrevWorldTransforms()
    var t := EcsGet(eid, type<Transform>)
    t.rotation = quat_from_unit_vec_ang(float3(0.0f, 0.0f, 1.0f), PI * 0.5f)
    EcsSet(eid, t)
    UpdateWorldTransforms()
    UpdateRenderTransforms(0.5f)
    let blended = EcsGet(eid, type<WorldTransform>).rotation
    Check(Near(length(blended), 1.0f), "the blended rotation stays normalized")
    // Half of a 90 degree turn is 45: the quaternion of that turn has w = cos(22.5).
    Check(Near(blended.w, cos(PI * 0.125f)), "the blended rotation is the half angle")

    // The cadence a player sees: 60 Hz ticks against roughly 400 Hz frames. Every frame must
    // move the pose a little; a frame that stands still and a frame that jumps a whole step is
    // what the pass looked like when the previous pose was restamped from the current one.
    let moving = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    UpdateWorldTransforms()
    var clock : FixedClock = FixedClock()
    let dt = 1.0f / 400.0f
    var logical = 0.0f
    var last_drawn = 0.0f
    var max_step := 0.0f
    var stalls := 0
    var backwards := 0
    var ticked := false
    for (frame in range(40)) {
        UpdateWorldTransforms()
        Physics::BeginFixedFrame(clock, dt)
        while (Physics::NextFixedStep(clock)) {
            SnapshotPrevWorldTransforms()
            ticked = true
            logical += 10.0f
            MoveTo(moving, logical)
        }
        UpdateRenderTransforms(clock.alpha)
        if (frame > 0) {
            Check(Near(PreviousDrawn(moving), last_drawn),
                  "the motion vector pose is the pose the previous frame drew")
        }
        let x = Drawn(moving)
        let delta = x - last_drawn
        if (ticked && abs(delta) < 1e-4f) {
            stalls++
        }
        if (delta < -1e-4f) {
            backwards++
        }
        max_step = max(max_step, abs(delta))
        last_drawn = x
    }
    // A tick covers 0.15 of a frame at this rate, so a smooth frame advances 1.5 units; a whole
    // step in one frame is 10 and the old pass did exactly that.
    Check(max_step < 2.0f, "no frame jumps a whole logical step")
    Check(stalls == 0, "no frame stands still between two ticks")
    Check(backwards == 0, "the drawn pose never moves back")
    Check(Near(last_drawn, logical - 10.0f * (1.0f - clock.alpha)),
          "the last frame sits between the two logical poses")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
