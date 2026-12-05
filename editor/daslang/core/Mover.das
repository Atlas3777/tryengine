options gen2
options relaxed_assign = false

module Mover shared

require math
require daslib/math_boost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Input
require tryengine/ecs/Types
require tryeditor/core/EditorInput

let sens = 0.26f
let cam_speed = 3f

def Move(dt : float) {
    // The editor camera follows the mouse only inside the SceneView and only when the game
    // viewport does not own the focus.
    if (!IsSceneViewportHovered() || IsGameViewportFocused()) {
        return
    }

    // Only the editor camera: a `Camera` is editor state layered over the game, and the
    // marker is what tells it apart from the game camera.
    query() $(transform : Transform; camera : Camera; editorCameraTag : EditorCameraTag) {
        let md = mouse_delta()

        let front_raw = float3(0.0, 1.0, 0.0)
        let right_raw = float3(1.0, 0.0, 0.0)
        let up_raw    = float3(0.0, 0.0, 1.0)

        if (is_mouse_down(Mouse.Right)) {
            // Yaw rotates around the world vertical +Z.
            let qYaw = quat_from_unit_vec_ang(up_raw, radians(-md.x * sens))

            // Pitch rotates around the local right axis.
            let right_dir = quat_mul_vec(transform.rotation, right_raw)
            let qPitch = quat_from_unit_vec_ang(right_dir, radians(-md.y * sens))

            transform.rotation = normalize(quat_mul(quat_mul(qYaw, qPitch), transform.rotation))
        }

        let front = quat_mul_vec(transform.rotation, front_raw)
        let right = quat_mul_vec(transform.rotation, right_raw)
        let up    = quat_mul_vec(transform.rotation, up_raw)

        if (is_mouse_down(Mouse.Right)) {
            let moveSpeed = cam_speed * dt

            if (is_down(Key.W)) { transform.position += front * moveSpeed }
            if (is_down(Key.S)) { transform.position -= front * moveSpeed }
            if (is_down(Key.A)) { transform.position -= right * moveSpeed }
            if (is_down(Key.D)) { transform.position += right * moveSpeed }
            if (is_down(Key.E)) { transform.position += up * moveSpeed }
            if (is_down(Key.Q)) { transform.position -= up * moveSpeed }
        }
    }
}
