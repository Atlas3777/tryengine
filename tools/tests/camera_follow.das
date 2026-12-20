options gen2
options relaxed_assign = false

//! Headless check for the camera query used by game/scripts/gameplay/Player.das: only the
//! `Camera` marked `MainCameraTag` is moved; the editor camera has no such marker. Runs without
//! physics.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryeditor/core/EditorTypes

var g_failures : int

def private Check(cond : bool; what : string) {
    if (cond) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

def private PositionOf(eid : EntityId) : float3 {
    return EcsGet(eid, type<Transform>).position
}

[export]
def main() : int {
    let game_camera = Spawn()
    EcsSet(game_camera, Name(value = "GameCamera"))
    ApplyEntityTransform(game_camera, float3(0.0f, 0.0f, 1.0f),
                         float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(game_camera, Camera())
    EcsSet(game_camera, MainCameraTag())

    let editor_camera = Spawn()
    EcsSet(editor_camera, Name(value = "EditorCamera"))
    ApplyEntityTransform(editor_camera, float3(0.0f, 0.0f, 5.0f),
                         float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(editor_camera, EditorCameraTag())
    EcsSet(editor_camera, Camera())

    let plain = Spawn()
    EcsSet(plain, Name(value = "Plain"))
    ApplyEntityTransform(plain, float3(9.0f, 9.0f, 9.0f),
                         float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))

    let eye = float3(2.0f, 3.0f, 4.0f)
    query() $(eid : EntityId; transform : Transform; camera : Camera; main : MainCameraTag) {
        transform.position = eye
        transform.rotation = float4(0.0f, 0.0f, 0.0f, 1.0f)
    }

    Check(PositionOf(game_camera) == eye, "the game camera is moved to the eye")
    Check(PositionOf(editor_camera) == float3(0.0f, 0.0f, 5.0f), "the editor camera is left alone")
    Check(PositionOf(plain) == float3(9.0f, 9.0f, 9.0f), "a non-camera entity is left alone")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
