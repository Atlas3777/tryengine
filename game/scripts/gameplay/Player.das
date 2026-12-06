options gen2
options relaxed_assign = false

module Player shared public

//! The player: its state is the `PlayerScript` fields on the player entity, and its body
//! commands are the `BodyInput` component on the same entity. `Input` turns the keyboard and
//! mouse into those commands, `Camera` follows the body; neither moves the character — that
//! is `Body::Control`.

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

//! Player state and settings. Every field is a component of its own; the HUD reads and
//! writes them through the handle `Find` returns, so no screen keeps a copy.
[Script, uses(health = Health, input = BodyInput)]
struct PlayerScript {
    gold : int = 50
    clicks : int = 0
    damage_taken : int = 0
    volume : float = 0.6f
    @min = 0.0
    move_speed : float = 6.0f
    @min = 0.0
    look_sensitivity : float = 0.15f
    @min = 0.0
    eye_height : float = 1.6f
    look_pitch : float = 0.0f
}

let private MAX_PITCH = radians(89.0f)

var private g_mouse_captured : bool

//! The first player, or an invalid handle when the world has none.
def public Find() : Ref(type<PlayerScript>) {
    var found = MakeRef(ECS_NULL_ENTITY, type<PlayerScript>)
    query() $(p : PlayerScript) {
        if (found.eid == ECS_NULL_ENTITY) {
            found = p.entity
        }
    }
    return found
}

//! Releases the mouse. Menus, pause and Play stop call it.
def public ReleaseMouse() {
    g_mouse_captured = false
    SetMouseCaptured(false)
}

//! Writes the keyboard and mouse into the player body's `BodyInput`.
def public Input() {
    let p = Find()
    if (!EcsIsAlive(p.eid)) {
        ReleaseMouse()
        return
    }
    // Gameplay owns the mouse. Without capture (the window has no focus) the viewport/UI
    // gating keeps editor panels and game screens from spinning the camera.
    g_mouse_captured = SetMouseCaptured(true)
    var turn = 0.0f
    var pitch = p.look_pitch
    if (g_mouse_captured || (Ui::ViewportHovered() && !Ui::ConsumesMouse())) {
        let md = mouse_delta()
        turn = -radians(md.x * p.look_sensitivity)
        pitch = clamp(pitch - radians(md.y * p.look_sensitivity), -MAX_PITCH, MAX_PITCH)
    }
    var move = float2(0.0f, 0.0f)
    if (is_down(Key.W)) { move = move + float2(0.0f, 1.0f) }
    if (is_down(Key.S)) { move = move - float2(0.0f, 1.0f) }
    if (is_down(Key.D)) { move = move + float2(1.0f, 0.0f) }
    if (is_down(Key.A)) { move = move - float2(1.0f, 0.0f) }
    if (length(move) > 1.0f) {
        move = normalize(move)
    }
    var input = EcsGet(p.eid, type<BodyInput>)
    input.move = move
    input.speed = p.move_speed
    input.jump = pressed(Key.Space)
    input.turn = turn
    EcsSet(p.eid, input)
    p.look_pitch := pitch
}

//! Places the game camera on the body the player drives. The yaw comes from the body, the
//! pitch from the player, so the camera is a view of ECS state rather than its own pose.
def public Camera() {
    let p = Find()
    if (!EcsIsAlive(p.eid)) {
        return
    }
    var body = CharacterBody()
    if (!EcsTryGet(p.eid, type<CharacterBody>, body) || body.handle == 0ul
        || !Physics::IsCharacterAlive(body.handle)) {
        return
    }
    var body_transform = Transform()
    if (!EcsTryGet(p.eid, type<Transform>, body_transform)) {
        return
    }
    let q_yaw = quat_from_unit_vec_ang(WORLD_UP, YawFromRotation(body_transform.rotation))
    let q_pitch = quat_from_unit_vec_ang(RIGHT, p.look_pitch)
    let view = normalize(quat_mul(q_yaw, q_pitch))
    let eye = Physics::GetCharacterPosition(body.handle) + float3(0.0f, 0.0f, p.eye_height)
    // Every camera without the editor marker: the editor camera is editor state layered over
    // the game and must not be moved by gameplay.
    query() $(eid : EntityId; transform : Transform; camera : Camera) {
        if (EcsHas(eid, type<EditorCameraTag>)) {
            return
        }
        transform.position = eye
        transform.rotation = view
    }
}
