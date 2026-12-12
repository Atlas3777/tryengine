options gen2
options relaxed_assign = false

//! The scale gizmo's centre cube is the uniform-scale handle. Clicking it right on the pivot
//! used to fail: the drag divides the distance to the pivot by the distance the grab started
//! at, and a grab at ~zero was refused, so the click fell through to picking and only the
//! selection changed. The handle now starts the drag anywhere inside it, and the factor is 1
//! until the pointer leaves the handle.

require math
require daslib/math_boost
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryeditor/panels/scene/Gizmo

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

let private HANDLE_CENTER : int = 3
let private CAMERA_HEIGHT : float = 5.0f

//! Ray from the camera down onto the gizmo plane through `point`: the click lands where the
//! point is, which is what the drag maths reads.
def private RayThrough(point : float3) : GizmoRay {
    let origin = float3(0.0f, 0.0f, CAMERA_HEIGHT)
    return GizmoRay(origin = origin, direction = normalize(point - origin))
}

def private Near(a : float; b : float; tolerance : float) : bool {
    return abs(a - b) <= tolerance
}

[export]
def main() : int {
    let target = GizmoTarget(position = float3(0.0f, 0.0f, 0.0f),
                             rotation = float4(0.0f, 0.0f, 0.0f, 1.0f),
                             scale = float3(1.0f, 1.0f, 1.0f))

    // A click on the cube is the centre handle, and a click on the pivot is still inside it.
    Check(GizmoHitTest(target, GizmoMode.Scale, GizmoSpace.World, 1.0f, RayThrough(float3(0.0f, 0.0f, 0.0f))) == HANDLE_CENTER,
          "the pivot is the centre handle")

    // The grab the user complains about: exactly on the pivot.
    let pivot_ray = RayThrough(float3(0.0f, 0.0f, 0.0f))
    Check(GizmoBeginDrag(target, GizmoMode.Scale, GizmoSpace.World, 1.0f, pivot_ray, HANDLE_CENTER),
          "grabbing the pivot starts a uniform-scale drag")

    // Nothing moved yet: the factor is 1, not a jump.
    var delta = GizmoUpdateDrag(pivot_ray, false)
    Check(delta.changed, "the drag reports a change")
    Check(Near(delta.scale.x, 1.0f, 0.001f) && Near(delta.scale.y, 1.0f, 0.001f) &&
          Near(delta.scale.z, 1.0f, 0.001f), "an unmoved grab does not resize the object")

    // Pulling away from the pivot scales every axis by the same factor.
    delta = GizmoUpdateDrag(RayThrough(float3(0.24f, 0.0f, 0.0f)), false)
    Check(delta.scale.x > 1.0f, "pulling away grows the object")
    Check(Near(delta.scale.x, delta.scale.y, 0.001f) && Near(delta.scale.y, delta.scale.z, 0.001f),
          "the centre handle scales every axis by one factor")
    Check(Near(delta.scale.x, 2.0f, 0.05f), "the factor is the ratio of the distances")

    // A grab away from the pivot keeps the old proportional behaviour.
    let edge_ray = RayThrough(float3(0.3f, 0.0f, 0.0f))
    Check(GizmoBeginDrag(target, GizmoMode.Scale, GizmoSpace.World, 1.0f, edge_ray, HANDLE_CENTER),
          "an off-centre grab starts a drag")
    delta = GizmoUpdateDrag(RayThrough(float3(0.15f, 0.0f, 0.0f)), false)
    Check(Near(delta.scale.x, 0.5f, 0.01f), "dragging towards the pivot shrinks the object")

    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("GIZMO SCALE CENTER OK\n")
    return 0
}
