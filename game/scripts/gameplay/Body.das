options gen2
options relaxed_assign = false

module Body shared public

//! Command state of a character body and the one system that applies it.
//!
//! `BodyInput` is the body's intent, not the device state: an input source (the player or
//! an AI) writes forward/back/left/right, jump and turn, and `ControlBody` drives the physics
//! character from it. Nothing here knows who wrote the command.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/physics/Physics

[Component(hidden, transient)]
struct BodyInput {
    //! Local movement: x is right, y is forward, each in -1..1.
    move : float2 = float2(0.0f, 0.0f)
    //! Desired speed, metres per second.
    @min = 0.0
    speed : float = 6.0f
    jump : bool = false
    //! Yaw delta for this frame, radians. Consumed by `ControlBody`.
    turn : float = 0.0f
}

let public WORLD_UP = float3(0.0f, 0.0f, 1.0f)
let public FORWARD = float3(0.0f, 1.0f, 0.0f)
let public RIGHT = float3(1.0f, 0.0f, 0.0f)

//! Yaw of a Z-up quaternion, ignoring pitch and roll.
def public YawFromRotation(q : float4) : float {
    return atan2(2.0f * (q.w * q.z + q.x * q.y), 1.0f - 2.0f * (q.y * q.y + q.z * q.z))
}

//! Applies every body's command to its character. Forward/right are local to the body's
//! facing, so an input source never computes world directions. This is a per-frame command:
//! `PhysicsWorld::Step` is the fixed loop and consumes the current input on every substep.
[system(phase = "update")]
def ControlBody(var transform : Transform; var input : BodyInput; body : CharacterBody) {
    if (body.handle == 0ul || !Physics::IsCharacterAlive(body.handle)) {
        return
    }
    let yaw = YawFromRotation(transform.rotation) + input.turn
    let q_yaw = quat_from_unit_vec_ang(WORLD_UP, yaw)
    let forward = quat_mul_vec(q_yaw, FORWARD)
    let right = quat_mul_vec(q_yaw, RIGHT)
    var wish = forward * input.move.y + right * input.move.x
    if (length(wish) > 1.0f) {
        wish = normalize(wish)
    }
    let jump = input.jump && Physics::IsCharacterGrounded(body.handle)
    Physics::SetCharacterInput(body.handle, wish * input.speed, jump)
    // The body faces the view, and the turn is consumed here: the next frame's input
    // supplies a fresh delta.
    Physics::SetCharacterRotation(body.handle, q_yaw)
    transform.rotation = q_yaw
    input.turn = 0.0f
    input.jump = false
}
