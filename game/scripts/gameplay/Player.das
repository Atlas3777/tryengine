options gen2
options relaxed_assign = false

module Player shared public

//! The player script: state, gameplay methods and reactions. Systems query `PlayerScript`
//! directly, so nothing searches for the player entity. The camera follows the body through
//! a dirty flag set by `[on_change]`, not through a per-frame "update camera" call.

require math
require tryengine/core/Input
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/physics/Physics
require tryengine/ui/Ui
require trygame/gameplay/Body

[Component]
struct Health {
    @min = 0.0
    hp : float = 100.0f
    @min = 0.0
    hp_max : float = 100.0f
}

[Component(hidden, transient)]
struct CameraInput {
    //! View pitch in radians; the yaw is the body rotation.
    pitch : float = 0.0f
}

[Component(hidden, transient)]
struct PlayerCamera {
    //! Set by input/pose reactions, consumed by `UpdatePlayerCamera`.
    dirty : bool = true
}

[Event]
struct PlayerFire {
    heal : float = 4.0f
}

[Event]
struct PlayerDamage {
    amount : float = 20.0f
}

[Event]
struct PlayerBuyHealth {
    cost : int = 10
    amount : float = 25.0f
}

//! Player state and settings. Every field is a component of its own; screens read and write
//! them through the script handle the ECS gives them, and the actions below are methods on
//! the same script.
[Script, uses(health = Health, input = BodyInput, look = CameraInput, camera = PlayerCamera)]
struct PlayerScript {
    gold : int = 50
    clicks : int = 0
    damage_taken : int = 0
    volume : float = 0.6f
    move_speed : float = 6.0f
    look_sensitivity : float = 0.15f
    eye_height : float = 1.6f

    def Heal(amount : float) {
        var health = entity.health
        health.hp := min(health.hp_max, health.hp + amount)
    }

    def TakeDamage(amount : float) {
        entity.damage_taken := entity.damage_taken + 1
        var health = entity.health
        health.hp := max(0.0f, health.hp - amount)
    }

    def Fire(heal : float) {
        entity.clicks := entity.clicks + 1
        Heal(heal)
    }

    def BuyHealth(cost : int; amount : float) {
        if (entity.gold < cost) {
            return
        }
        entity.gold := entity.gold - cost
        Heal(amount)
    }

    [on(PlayerFire)]
    def OnPlayerFire(ev : PlayerFire) {
        Fire(ev.heal)
    }

    [on(PlayerDamage)]
    def OnPlayerDamage(ev : PlayerDamage) {
        TakeDamage(ev.amount)
    }

    [on(PlayerBuyHealth)]
    def OnPlayerBuyHealth(ev : PlayerBuyHealth) {
        BuyHealth(ev.cost, ev.amount)
    }

    // Reactive camera: any input or body-pose write marks the camera dirty; the present
    // system rebuilds it once for all changes in the frame.
    [on_change(BodyInput)]
    def OnBodyInput(value : BodyInput) {
        entity.camera.dirty := true
    }

    [on_change(CameraInput)]
    def OnCameraInput(value : CameraInput) {
        entity.camera.dirty := true
    }

    [on_change(Transform)]
    def OnTransform(value : Transform) {
        entity.camera.dirty := true
    }
}

let private MAX_PITCH = radians(89.0f)

var private g_mouse_captured : bool

//! Releases the mouse. Pause, a screen above the HUD and Play stop call it.
def public ReleaseMouse() {
    g_mouse_captured = false
    SetMouseCaptured(false)
}

//! Writes the keyboard and mouse into the player's body and camera command components. The
//! script reactions then mark the camera dirty; nothing here touches the camera itself.
[system(phase = "input")]
def ReadPlayerInput(p : PlayerScript; var input : BodyInput; var look : CameraInput) {
    g_mouse_captured = SetMouseCaptured(true)
    var turn = 0.0f
    var pitch = look.pitch
    if (g_mouse_captured || (Ui::ViewportHovered() && !Ui::ConsumesMouse())) {
        let md = mouse_delta()
        turn = -radians(md.x * p.entity.look_sensitivity)
        pitch = clamp(pitch - radians(md.y * p.entity.look_sensitivity), -MAX_PITCH, MAX_PITCH)
    }
    var move = float2(0.0f, 0.0f)
    if (is_down(Key.W)) { move = move + float2(0.0f, 1.0f) }
    if (is_down(Key.S)) { move = move - float2(0.0f, 1.0f) }
    if (is_down(Key.D)) { move = move + float2(1.0f, 0.0f) }
    if (is_down(Key.A)) { move = move - float2(1.0f, 0.0f) }
    if (length(move) > 1.0f) {
        move = normalize(move)
    }
    input.move = move
    input.speed = p.entity.move_speed
    input.jump = pressed(Key.Space)
    input.turn = turn
    look.pitch = pitch
}

//! Rebuilds the game camera from the body pose and the view pitch. Runs only when a reaction
//! marked it dirty, so idle frames do not touch the camera.
[system(phase = "present")]
def UpdatePlayerCamera(p : PlayerScript; var camera_state : PlayerCamera; body : CharacterBody;
                       transform : Transform) {
    if (!camera_state.dirty) {
        return
    }
    if (body.handle == 0ul || !Physics::IsCharacterAlive(body.handle)) {
        return
    }
    let look = EcsGet(p.entity.eid, type<CameraInput>)
    let q_yaw = quat_from_unit_vec_ang(WORLD_UP, YawFromRotation(transform.rotation))
    let q_pitch = quat_from_unit_vec_ang(RIGHT, look.pitch)
    let view = normalize(quat_mul(q_yaw, q_pitch))
    let eye = Physics::GetCharacterPosition(body.handle) + float3(0.0f, 0.0f, p.entity.eye_height)
    // Every camera without the editor marker: the editor camera is editor state layered over
    // the game and must not be moved by gameplay.
    query() $(cam_eid : EntityId; cam_transform : Transform; camera : Camera) {
        if (EcsHas(cam_eid, type<EditorCameraTag>)) {
            return
        }
        cam_transform.position = eye
        cam_transform.rotation = view
    }
    camera_state.dirty := false
}
