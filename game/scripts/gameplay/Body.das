options gen2
options relaxed_assign = false

module Body shared public

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/physics/Physics

let public WORLD_UP = float3(0.0f, 0.0f, 1.0f)
let public FORWARD = float3(0.0f, 1.0f, 0.0f)
let public RIGHT = float3(1.0f, 0.0f, 0.0f)

[Component(hidden, transient)]
struct BodyInput {
    move : float2 = float2(0.0f, 0.0f)
    @min = 0.0
    speed : float = 6.0f
    //! Jump edge: latched by the input phase until a fixed tick consumes it.
    jump : bool = false
    //! Pending yaw delta, radians: accumulated by the input phase and consumed whole by
    //! `ControlBody`, so a frame without a fixed tick does not lose the mouse movement.
    turn : float = 0.0f
}

def public YawFromRotation(q : float4) : float {
    return atan2(2.0f * (q.w * q.z + q.x * q.y), 1.0f - 2.0f * (q.y * q.y + q.z * q.z))
}

//! Applies every body's command to its character. Forward/right are local to the body's
//! facing, so an input source never computes world directions. Runs in the fixed phase: the
//! game loop calls it once per fixed tick, before the matching physics step. It consumes the
//! whole pending turn and the jump edge, so both may span several render frames.
[system(phase = "fixed")]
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
    Physics::SetCharacterRotation(body.handle, q_yaw)
    transform.rotation = q_yaw
    input.turn = 0.0f
    input.jump = false
}
