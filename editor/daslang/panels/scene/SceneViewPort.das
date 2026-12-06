options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

module SceneViewPort shared

require tryengine/core/Profiling
require tryengine/core/AsyncTaskManager
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Log
require tryengine/world/Prefab
require tryengine/world/Scene
require tryengine/ui/Ui
require tryengine/ecs/Types
require daslib/async_boost
require math
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_drawlist_builtin

require TryEditor
require tryeditor/core/EditorContent
require tryeditor/core/EditorInput
require tryeditor/core/FileSystemUtils
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/scene/SceneOverlay
require tryeditor/panels/scene/UndoRedo

var scene_viewport_size : float2 = float2(600, 600)

//! The render graph allocates a texture of exactly this size. A minimized platform window (the
//! scene view dragged out and collapsed) reports a non-positive content region, and a negative
//! float cast to `uint32_t` in the renderer wraps around to a multi-gigabyte image, which then
//! fails to allocate; keep the size a real, small positive extent instead.
def private SanitizeViewportSize(size : float2) : float2 {
    return float2(max(1.0f, size.x), max(1.0f, size.y))
}
var scene_viewport_mouse : Mouse

var scene_game_viewport_size : float2 = float2(600, 600)

[cpp_layout]
struct Mouse{
    pos : float2
    pressed : bool
    is_down : bool
}

[export]
def GetEditorSceneViewportMouse : Mouse ? {
    return unsafe(addr(scene_viewport_mouse))
}

//! This frame's viewport mouse as a value. Tools that run after the panel (`ProBuilder`)
//! read it without touching the pointer C++ reads for picking.
def GetSceneViewportMouseState() : Mouse {
    return scene_viewport_mouse
}

//! Marks this frame's click as handled by a viewport tool. `PickingPass` reads the same
//! struct later in the frame, so clearing `pressed` is what keeps placement and selection
//! from both firing on one click.
def ConsumeSceneViewportClick() {
    scene_viewport_mouse.pressed = false
}

def ResetMouse(){
    scene_viewport_mouse.is_down = false
    scene_viewport_mouse.pressed = false
    scene_viewport_mouse.pos = float2(0, 0)
}

// Screen point under the cursor -> world point on the Z=0 ground plane. The editor
// camera looks along its local +Y with +Z up (see Mover and GetEditorCamera), so the
// ray is built in that basis. When the camera looks above the horizon there is no
// ground hit; spawn a bit in front of the camera instead of failing the drop.
def private DropPointAt(viewport_pos : float2; viewport_size : float2) : float3 {
    var origin = float3(0.0f, 0.0f, 0.0f)
    var direction = float3(0.0f, 1.0f, 0.0f)

    query() $(world : WorldTransform; camera : Camera; editorCameraTag : EditorCameraTag) {
        let size = float2(max(viewport_size.x, 1.0f), max(viewport_size.y, 1.0f))
        let ndc_x = viewport_pos.x / size.x * 2.0f - 1.0f
        let ndc_y = 1.0f - viewport_pos.y / size.y * 2.0f
        let half_tan = tan(radians(camera.fov) * 0.5f)

        let forward = quat_mul_vec(world.rotation, float3(0.0f, 1.0f, 0.0f))
        let up = quat_mul_vec(world.rotation, float3(0.0f, 0.0f, 1.0f))
        let right = quat_mul_vec(world.rotation, float3(1.0f, 0.0f, 0.0f))

        origin = world.position
        direction = normalize(forward + right * (ndc_x * half_tan * size.x / size.y) + up * (ndc_y * half_tan))
    }

    if (abs(direction.z) > 1e-5f) {
        let t = -origin.z / direction.z
        if (t > 0.0f) {
            return origin + direction * t
        }
    }
    return origin + direction * 10.0f
}

//! Ground point under the cursor, used by drag&drop and by the primitive kit.
def public GetViewportDropPoint() : float3 {
    return DropPointAt(scene_viewport_mouse.pos, scene_viewport_size)
}

//! How far in front of the editor camera a menu-created object lands.
let private kSpawnDistance : float = 5.0f

//! Where an object created from a panel or menu button is placed. Such an action has no cursor
//! position in the image, and a ground ray through the viewport centre lands far from the
//! camera: with a horizontal view it misses the floor and `DropPointAt` falls back to a point
//! ten units ahead. Placement therefore takes a fixed short step along the view direction and
//! drops the result to the Z=0 floor, so a new object appears right in front of the camera.
def public GetViewportSpawnPoint() : float3 {
    var origin = float3(0.0f, 0.0f, 0.0f)
    var direction = float3(0.0f, 1.0f, 0.0f)

    query() $(world : WorldTransform; camera : Camera; editorCameraTag : EditorCameraTag) {
        origin = world.position
        direction = normalize(quat_mul_vec(world.rotation, float3(0.0f, 1.0f, 0.0f)))
    }

    let point = origin + direction * kSpawnDistance
    return float3(point.x, point.y, 0.0f)
}

[async] def private SpawnDroppedPrefab(path : string; position : float3) : void {
    var eid : EntityId = INVALID_ENTITY_ID
    await(EditorContent::SpawnPrefab(path, position, eid))
    if (eid != INVALID_ENTITY_ID) {
        selected_eid = eid
        UndoRedo::RecordCreated(eid, "Spawn prefab")
    }
}

// .prefab files spawn as is. A model asset spawns from the editor artifact written by
// GltfImporter: runtime cannot spawn glTF, and the artifact is not packed.
def private HandleAssetDrop(item : AssetItem; position : float3) {
    let prefab_ext = asset_ext_key(".prefab")
    let glb_ext = asset_ext_key(".glb")
    let gltf_ext = asset_ext_key(".gltf")

    var path = ""
    if (item.ext == prefab_ext) {
        path = item.path
    } elif (item.ext == glb_ext || item.ext == gltf_ext) {
        path = GetModelPrefabArtifactPath(item.path, item.guid)
        if (empty(path)) {
            LogError("model '{item.name}' has no editor prefab artifact; reimport the asset")
            return
        }
    } else {
        LogWarn("cannot spawn '{item.name}': drop a .prefab or a glTF model")
        return
    }

    if (empty(path)) {
        return
    }
    StartTask(SpawnDroppedPrefab(path, position))
}


[export]
def GetEditorViewportSize : float2 {
    return scene_viewport_size;
    // return size / float2(6, 6);
}

[export]
def GetGameViewportSize : float2 {
    return scene_game_viewport_size;
    // return size / float2(6, 6);
}

//! Window title: the open scene and a star while it has edits that are not on disk. The
//! `###SceneView` suffix keeps the ImGui ID (and therefore the dock layout) stable while the
//! visible part changes every time the scene or its dirty state does.
def private SceneViewportTitle() : string {
    let name = Scene::GetSceneName()
    var title = empty(name) ? "Scene - Untitled" : "Scene - {name}"
    if (UndoRedo::HasUnsavedChanges()) {
        title += " *"
    }
    return "{title}###SceneView"
}

[profile]
def DrawSceneViewPort(){
    SetSceneViewportHovered(false)

    window(SCENE_VIEW_WND, (text = SceneViewportTitle(), closable = false, flags = ImGuiWindowFlags.None)) {
        let img = GetEditorCameraViewImage()
        scene_viewport_size = SanitizeViewportSize(GetContentRegionAvail())
        ResetMouse()

        if (img != null) {
            image(SCENE_VIEW, (user_texture_id = ImTextureRef(intptr(img)),
                              size = scene_viewport_size,
                              uv0 = float2(0.0f, 0.0f),
                              uv1 = float2(1.0f, 1.0f),
                              tint_col = float4(1.0f, 1.0f, 1.0f, 1.0f),
                              border_col = float4(0.0f, 0.0f, 0.0f, 0.0f)))

            // 1. Получаем экранные координаты мыши и верхнего левого угла картинки
            let mouse_screen_pos = GetMousePos()
            let image_top_left = GetItemRectMin()

            // 2. Локальные координаты относительно вьюпорта (0, 0 в левом верхнем углу)
            scene_viewport_mouse.pos = mouse_screen_pos - image_top_left

            // 3. Обновляем состояние клика (только если мышь находится над вьюпортом)
            let is_hovered = IsItemHovered()
            SetSceneViewportHovered(is_hovered)
            scene_viewport_mouse.is_down = is_hovered && IsMouseDown(ImGuiMouseButton.Left)
            scene_viewport_mouse.pressed = is_hovered && IsMouseClicked(ImGuiMouseButton.Left)

            // The gizmo consumes its own clicks; PickingPass skips selection while a handle
            // drag is active. `down` is not tied to hover so a drag keeps running when the
            // cursor leaves the viewport.
            SetGizmoViewport(scene_viewport_size)
            // A placement tool owns the viewport click: no handle hover and no drag starts
            // while it is armed, so clicking to place never grabs an object behind it.
            if (IsPlacementActive()) {
                CancelGizmoInteraction()
            } else {
                UpdateGizmoInteraction(scene_viewport_mouse.pos, scene_viewport_size, is_hovered,
                                       IsMouseClicked(ImGuiMouseButton.Left), IsMouseDown(ImGuiMouseButton.Left))
            }

            drag_drop_target(TARGET_DD) {
                let payload = AcceptDragDropPayload("Asset", ImGuiDragDropFlags.None)
                if (payload != null) {
                    var dropped : AssetItem
                    unsafe {
                        dropped = (reinterpret<AssetItem? const>(payload.Data))[0]
                    }
                    HandleAssetDrop(dropped, GetViewportDropPoint())
                }
            }

            // 2D annotations on top of the rendered image: light/camera icons and the rotation
            // degree readout. They are drawn from the window draw list, so they never affect
            // viewport picking or the gizmo's own handles.
            with_window_drawlist() $(var dl) {
                SceneOverlay::DrawViewportIcons(dl, image_top_left, scene_viewport_size)
                SceneOverlay::DrawGizmoRotationReadout(dl, image_top_left + scene_viewport_mouse.pos)
            }
        }
    }
}

[profile]
def DrawGameSceneViewPort(){
    SetGameViewportFocused(false)

    window(SCENE_GAME_VIEW_WND, (text = "SceneGameView", closable = false, flags = ImGuiWindowFlags.None)) {
        SetGameViewportFocused(IsWindowFocused())

        let img = GetGameCameraViewImage()
        scene_game_viewport_size = SanitizeViewportSize(GetContentRegionAvail())

        if (img != null) {
            image(SCENE_VIEW, (user_texture_id = ImTextureRef(intptr(img)),
                              size = scene_game_viewport_size,
                              uv0 = float2(0.0f, 0.0f),
                              uv1 = float2(1.0f, 1.0f),
                              tint_col = float4(1.0f, 1.0f, 1.0f, 1.0f),
                              border_col = float4(0.0f, 0.0f, 0.0f, 0.0f)))

            // The game UI is declared inside GameUpdate, before this panel is laid out, so
            // its input viewport is one frame behind — the same compromise the gizmo accepts.
            // The pointer is forwarded in both modes: in Play the game reacts, in Edit the
            // Screens preview runs in Ui::SetPreviewMode, where a click animates but changes
            // nothing. Reserved by the panel, so a click here never reaches the editor camera.
            Ui::SetInputViewport(GetItemRectMin(), scene_game_viewport_size, IsItemHovered())
        } else {
            Ui::SetInputViewport(float2(0.0f, 0.0f), float2(0.0f, 0.0f), false)
        }
    }
}