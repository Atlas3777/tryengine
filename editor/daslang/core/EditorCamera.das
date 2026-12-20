options gen2
options relaxed_assign = false

module EditorCamera shared public

//! The editor viewport camera's matrices for the render pass. It lives in the editor layer:
//! the engine renderer only reads `MainCameraTag` for the game camera.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryengine/render/Render
require tryeditor/core/EditorTypes

var private editor_cameraC : Render::CameraC

[export]
def GetEditorCamera(viewport_size : float2) : Render::CameraC? {
    query() $(world : WorldTransform; camera : Camera; tag : EditorCameraTag) {
        editor_cameraC = Render::CameraFor(world, camera, viewport_size)
    }
    return unsafe(addr(editor_cameraC))
}
