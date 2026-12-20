options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

module SceneOverlay shared public

//! Editor-only annotations over the scene view.
//!
//! Two layers, both driven by the selection and by the scene contents, so nothing is added to
//! the game content and nothing has to be stripped before shipping:
//! - 3D debug lines (the selected camera's frustum and the sun heading) go into the same
//!   `DebugRender` buffer as the collider and skeleton overlays;
//! - 2D icons (light bulb, sun, camera) are painted over the viewport image with ImGui, so they
//!   stay screen-sized and are visible through geometry, like the icons of a DCC tool.
//!
//! The editor camera is the eyes of the viewport: it never gets an icon or a frustum.

require math
require daslib/math_boost
require tryengine/ecs/Ecs
require tryeditor/core/EditorTypes
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/core/Profiling
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/debug/DebugRender

require imgui
require imgui/imgui_drawlist_builtin

struct OverlayCamera {
    position  : float3
    forward   : float3
    right     : float3
    up        : float3
    fov       : float
    near_plane : float
}

let private ICON_DISTANCE : float = 20.0f
let private ICON_ROW : float = 21.0f
let private ICON_MARGIN : float = 34.0f

// The frustum is an annotation, not a collider: thin gray lines read as context instead of
// competing with the gizmo and the geometry.
let private CAMERA_LINE_WIDTH : float = 1.5f

let private ICON_DARK : uint = 0xF0141210u
let private ICON_BULB : uint = 0xFF6ED6FFu
let private ICON_SUN : uint = 0xFF3CBEFFu
let private ICON_CAMERA : uint = 0xFFFFC896u
let private ICON_SELECTED : uint = 0xFFFFFFFFu

def private FindEditorCamera(var camera : OverlayCamera&) : bool {
    var found = false
    query() $(world : WorldTransform; camera_component : Camera; editor_camera : EditorCameraTag) {
        camera.position = world.position
        camera.forward = normalize(quat_mul_vec(world.rotation, float3(0.0f, 1.0f, 0.0f)))
        camera.right = normalize(quat_mul_vec(world.rotation, float3(1.0f, 0.0f, 0.0f)))
        camera.up = normalize(quat_mul_vec(world.rotation, float3(0.0f, 0.0f, 1.0f)))
        camera.fov = camera_component.fov
        camera.near_plane = max(camera_component.near_plane, 0.01f)
        found = true
    }
    return found
}

//! World point -> viewport-local screen point. The editor camera looks along local +Y with +Z
//! up and the projection is the same one the renderer builds in `Render.das` (the Y flip is
//! folded into the screen mapping), so an icon lands exactly on its entity.
def private ProjectPoint(camera : OverlayCamera; world_position : float3; viewport : float2;
                         var screen : float2&) : bool {
    if (viewport.x < 1.0f || viewport.y < 1.0f) {
        return false
    }
    let relative = world_position - camera.position
    let depth = dot(relative, camera.forward)
    if (depth <= camera.near_plane) {
        return false
    }
    let aspect = viewport.x / viewport.y
    let half_tan = tan(radians(camera.fov) * 0.5f)
    let ndc_x = dot(relative, camera.right) / (depth * half_tan * aspect)
    let ndc_y = dot(relative, camera.up) / (depth * half_tan)
    screen = float2((ndc_x * 0.5f + 0.5f) * viewport.x, (0.5f - ndc_y * 0.5f) * viewport.y)
    return true
}

// ---------------------------------------------------------------------------
// 3D lines: camera frustum and sun heading.
// ---------------------------------------------------------------------------

def private CameraBasis(world : WorldTransform; var forward : float3&; var right : float3&;
                        var up : float3&) {
    forward = normalize(quat_mul_vec(world.rotation, float3(0.0f, 1.0f, 0.0f)))
    right = normalize(quat_mul_vec(world.rotation, float3(1.0f, 0.0f, 0.0f)))
    up = normalize(quat_mul_vec(world.rotation, float3(0.0f, 0.0f, 1.0f)))
}

def private DrawCameraFrustum(world : WorldTransform; camera : Camera; aspect : float) {
    var forward = float3(0.0f, 0.0f, 0.0f)
    var right = float3(0.0f, 0.0f, 0.0f)
    var up = float3(0.0f, 0.0f, 0.0f)
    CameraBasis(world, forward, right, up)

    let near = max(camera.near_plane, 0.01f)
    let far = max(camera.far_plane, near + 0.01f)
    let half_tan = tan(radians(camera.fov) * 0.5f)
    let aspect_safe = max(aspect, 0.01f)

    let near_h = half_tan * near
    let near_w = near_h * aspect_safe
    let far_h = half_tan * far
    let far_w = far_h * aspect_safe

    let apex = world.position
    let near_center = apex + forward * near
    let far_center = apex + forward * far

    let near_bl = near_center - right * near_w - up * near_h
    let near_br = near_center + right * near_w - up * near_h
    let near_tr = near_center + right * near_w + up * near_h
    let near_tl = near_center - right * near_w + up * near_h

    let far_bl = far_center - right * far_w - up * far_h
    let far_br = far_center + right * far_w - up * far_h
    let far_tr = far_center + right * far_w + up * far_h
    let far_tl = far_center - right * far_w + up * far_h

    // Apex edges: they are what makes the shape read as a camera, not just a box.
    AddLine(apex, far_bl, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(apex, far_br, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(apex, far_tr, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(apex, far_tl, Color.LightGrey, CAMERA_LINE_WIDTH)

    AddLine(near_bl, near_br, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(near_br, near_tr, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(near_tr, near_tl, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(near_tl, near_bl, Color.LightGrey, CAMERA_LINE_WIDTH)

    AddLine(far_bl, far_br, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(far_br, far_tr, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(far_tr, far_tl, Color.LightGrey, CAMERA_LINE_WIDTH)
    AddLine(far_tl, far_bl, Color.LightGrey, CAMERA_LINE_WIDTH)
}

//! The authored vector points toward the light. Rays travel the other way; the arrow follows
//! the travel direction so rotating the sun node shows immediately where it will shine.
def private DrawSunHeading(world : WorldTransform; light : DirectionalLight; selected : bool; camera_pos : float3) {
    let authored = light.direction
    let authored_length = length(authored)
    var toward_light = authored_length > 1.0e-6f ? authored / authored_length : float3(0.0f, 0.0f, 1.0f)
    toward_light = normalize(quat_mul_vec(world.rotation, toward_light))
    let travel = -toward_light

    // Keep the arrow about the same size on screen: a fixed world length disappears when the
    // camera is far away and covers the scene when it is close.
    var length_scale = 8.0f
    if (length(camera_pos - world.position) > 0.01f) {
        length_scale = length(camera_pos - world.position)
    }
    let ray_length = clamp(length_scale * 0.25f, 0.75f, 60.0f)
    let tip = world.position + travel * ray_length

    let color = selected ? Color.Yellow : Color.Orange
    AddLine(world.position, tip, color)

    // Arrow head in the plane stable against the ray direction.
    let reference = abs(travel.z) < 0.9f ? float3(0.0f, 0.0f, 1.0f) : float3(1.0f, 0.0f, 0.0f)
    let side = normalize(cross(travel, reference))
    let head = ray_length * 0.14f
    AddLine(tip, tip - travel * head + side * (head * 0.55f), color)
    AddLine(tip, tip - travel * head - side * (head * 0.55f), color)
}

//! Adds the selected camera's frustum and every sun's heading to the debug line buffer.
//! `aspect` is the game viewport aspect (the render target the player camera actually feeds).
[profile]
def public DrawOverlayLines(aspect : float) {
    var camera_position = float3(0.0f, 0.0f, 0.0f)
    var editor_camera : OverlayCamera
    if (FindEditorCamera(editor_camera)) {
        camera_position = editor_camera.position
    }

    if (selected_eid != INVALID_ENTITY_ID && EcsIsAlive(selected_eid)) {
        var world := WorldTransform()
        var camera := Camera()
        if (EcsTryGet(selected_eid, type<WorldTransform>, world) &&
            EcsTryGet(selected_eid, type<Camera>, camera) &&
            !EcsHas(selected_eid, type<EditorCameraTag>)) {
            DrawCameraFrustum(world, camera, aspect)
        }
    }

    query() $(eid : EntityId; world : WorldTransform; light : DirectionalLight) {
        DrawSunHeading(world, light, eid == selected_eid, camera_position)
    }
}

// ---------------------------------------------------------------------------
// 2D icons over the viewport image.
// ---------------------------------------------------------------------------

def private IconAnchor(var dl : ImDrawList?; anchor : float2; row : int; selected : bool;
                       var center : float2&) {
    // Icons sit above the pivot so the transform gizmo stays clickable underneath. Near the
    // top edge the stack flips below the pivot instead of leaving the viewport.
    var direction = -1.0f
    if (anchor.y < ICON_MARGIN + float(row) * ICON_ROW) {
        direction = 1.0f
    }
    center = anchor + float2(0.0f, direction * (ICON_DISTANCE + float(row) * ICON_ROW))

    dl |> add_line(anchor, center - float2(0.0f, direction * 8.0f), 0x90202020u, 1.0f)
    dl |> add_circle_filled(anchor, 2.0f, selected ? ICON_SELECTED : 0xB0E0E0E0u)
    if (selected) {
        dl |> add_circle(center, 13.0f, ICON_SELECTED, 0, 1.5f)
    }
}

def private DrawPointLightIcon(var dl : ImDrawList?; center : float2; selected : bool) {
    let body = selected ? ICON_SELECTED : ICON_BULB
    // Glass bulb, neck and base: a bulb at 16 px reads better as a filled silhouette than as
    // an outline with an incandescent filament.
    dl |> add_circle_filled(center + float2(0.0f, -2.0f), 7.4f, ICON_DARK)
    dl |> add_circle_filled(center + float2(0.0f, -2.0f), 6.2f, body)
    dl |> add_rect_filled(center + float2(-3.4f, 3.0f), center + float2(3.4f, 6.8f), ICON_DARK, 1.0f)
    dl |> add_rect_filled(center + float2(-2.4f, 3.2f), center + float2(2.4f, 6.2f), body, 1.0f)
    dl |> add_line(center + float2(-3.0f, 7.4f), center + float2(3.0f, 7.4f), ICON_DARK, 1.5f)

    dl |> add_line(center + float2(-10.5f, -1.0f), center + float2(-7.8f, -0.2f), body, 1.2f)
    dl |> add_line(center + float2(10.5f, -1.0f), center + float2(7.8f, -0.2f), body, 1.2f)
    dl |> add_line(center + float2(-6.0f, -11.0f), center + float2(-4.4f, -8.6f), body, 1.2f)
    dl |> add_line(center + float2(6.0f, -11.0f), center + float2(4.4f, -8.6f), body, 1.2f)
}

def private DrawSunIcon(var dl : ImDrawList?; center : float2; selected : bool) {
    let body = selected ? ICON_SELECTED : ICON_SUN
    dl |> add_circle_filled(center, 5.4f, ICON_DARK)
    dl |> add_circle_filled(center, 4.4f, body)
    for (ray in range(8)) {
        let angle = 2.0f * PI * float(ray) / 8.0f
        let direction = float2(cos(angle), sin(angle))
        dl |> add_line(center + direction * 6.6f, center + direction * 10.0f, body, 1.4f)
    }
}

def private DrawCameraIcon(var dl : ImDrawList?; center : float2; selected : bool) {
    let body = selected ? ICON_SELECTED : ICON_CAMERA
    let lens = 0xFF503020u
    dl |> add_rect_filled(center + float2(-9.0f, -5.0f), center + float2(9.0f, 5.5f), ICON_DARK, 2.0f)
    dl |> add_rect_filled(center + float2(-8.0f, -4.0f), center + float2(8.0f, 4.5f), body, 1.5f)
    // Viewfinder bump and the lens looked at from the front.
    dl |> add_rect_filled(center + float2(-3.5f, -8.0f), center + float2(1.5f, -4.0f), ICON_DARK, 1.0f)
    dl |> add_rect_filled(center + float2(-2.8f, -7.2f), center + float2(0.8f, -4.4f), body, 1.0f)
    dl |> add_circle_filled(center + float2(1.5f, 0.0f), 3.6f, ICON_DARK)
    dl |> add_circle_filled(center + float2(1.5f, 0.0f), 2.4f, lens)
    dl |> add_circle_filled(center + float2(0.5f, -1.0f), 0.8f, body)
}

//! The camera icon owns the first icon row; the other kinds stack above it when one entity
//! carries several annotations. The editor camera is never drawn, so it reserves no row.
def private CameraIconRow(eid : EntityId) : int {
    if (EcsHas(eid, type<Camera>) && !EcsHas(eid, type<EditorCameraTag>)) {
        return 1
    }
    return 0
}

//! Paints the entity icons over the viewport image. `origin` is the image's top-left in screen
//! coordinates, `viewport` its size; both come from the SceneView panel.
[profile]
def public DrawViewportIcons(var dl : ImDrawList?; origin : float2; viewport : float2) {
    var camera : OverlayCamera
    if (!FindEditorCamera(camera)) {
        return
    }

    query() $(eid : EntityId; world : WorldTransform; light : PointLight) {
        var anchor = float2(0.0f, 0.0f)
        if (!ProjectPoint(camera, world.position, viewport, anchor)) {
            return
        }
        if (anchor.x < -ICON_MARGIN || anchor.y < -ICON_MARGIN ||
            anchor.x > viewport.x + ICON_MARGIN || anchor.y > viewport.y + ICON_MARGIN) {
            return
        }
        anchor += origin
        var center = float2(0.0f, 0.0f)
        var row = CameraIconRow(eid)
        if (EcsHas(eid, type<DirectionalLight>)) {
            row += 1
        }
        IconAnchor(dl, anchor, row, eid == selected_eid, center)
        DrawPointLightIcon(dl, center, eid == selected_eid)
    }

    query() $(eid : EntityId; world : WorldTransform; light : DirectionalLight) {
        var anchor = float2(0.0f, 0.0f)
        if (!ProjectPoint(camera, world.position, viewport, anchor)) {
            return
        }
        if (anchor.x < -ICON_MARGIN || anchor.y < -ICON_MARGIN ||
            anchor.x > viewport.x + ICON_MARGIN || anchor.y > viewport.y + ICON_MARGIN) {
            return
        }
        anchor += origin
        var center = float2(0.0f, 0.0f)
        IconAnchor(dl, anchor, CameraIconRow(eid), eid == selected_eid, center)
        DrawSunIcon(dl, center, eid == selected_eid)
    }

    query() $(eid : EntityId; world : WorldTransform; camera_component : Camera) {
        if (EcsHas(eid, type<EditorCameraTag>)) {
            return
        }
        var anchor = float2(0.0f, 0.0f)
        if (!ProjectPoint(camera, world.position, viewport, anchor)) {
            return
        }
        if (anchor.x < -ICON_MARGIN || anchor.y < -ICON_MARGIN ||
            anchor.x > viewport.x + ICON_MARGIN || anchor.y > viewport.y + ICON_MARGIN) {
            return
        }
        anchor += origin
        var center = float2(0.0f, 0.0f)
        IconAnchor(dl, anchor, 0, eid == selected_eid, center)
        DrawCameraIcon(dl, center, eid == selected_eid)
    }
}

//! Small degree readout next to the cursor while a rotation ring is dragged. `screen_pos` is
//! the cursor in screen coordinates (the SceneView panel adds its image origin).
def public DrawGizmoRotationReadout(var dl : ImDrawList?; screen_pos : float2) {
    if (!IsGizmoRotating()) {
        return
    }
    let angle = GetGizmoRotationDegrees()
    let sign = angle < 0.0f ? "-" : "+"
    let readout = "{sign}{abs(angle):.1f}°"
    let text_size = CalcTextSize(readout)
    let padding = float2(6.0f, 4.0f)
    let top_left = screen_pos + float2(18.0f, 18.0f)
    let bottom_right = top_left + text_size + padding * 2.0f
    dl |> add_rect_filled(top_left, bottom_right, 0xF014161Au, 4.0f)
    dl |> add_rect(top_left, bottom_right, 0xFF5AD2FFu, 4.0f, ImDrawFlags.None, 1.0f)
    dl |> add_text(top_left + padding, 0xFFA0EBFFu, readout)
}
