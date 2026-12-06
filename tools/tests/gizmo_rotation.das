options gen2
options relaxed_assign = false

//! The rotation gizmo has to accumulate the dial angle across the atan2 seam. The short way
//! around is what the mouse reports frame to frame; applying that directly made a drag past a
//! half turn jump to the opposite side, and the swept sector would fill the wrong arc.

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

let private RING_RADIUS : float = 0.85f
let private CAMERA_HEIGHT : float = 5.0f

def private RingPoint(degrees_value : float) : float3 {
    let radians_value = radians(degrees_value)
    return float3(RING_RADIUS * cos(radians_value), RING_RADIUS * sin(radians_value), 0.0f)
}

//! Ray from the camera down onto the ring plane. It passes through the requested point, so
//! `ClosestRingPoint` has an unambiguous answer at every angle.
def private RingRay(point : float3) : GizmoRay {
    let origin = float3(0.0f, 0.0f, CAMERA_HEIGHT)
    return GizmoRay(origin = origin, direction = normalize(point - origin))
}

def private RotationAngle(delta : GizmoDelta) : float {
    let w = clamp(delta.rotation.w, -1.0f, 1.0f)
    return degrees(2.0f * acos(w))
}

def private Near(a : float; b : float; tolerance : float) : bool {
    return abs(a - b) <= tolerance
}

[export]
def main() : int {
    // GizmoPass reads the struct by pointer with a fixed C++ layout; the two sides must agree.
    Check(int(typeinfo sizeof(type<GizmoDrawState>)) == 64, "GizmoDrawState matches the C++ layout")

    let target = GizmoTarget(position = float3(0.0f, 0.0f, 0.0f),
                             rotation = float4(0.0f, 0.0f, 0.0f, 1.0f),
                             scale = float3(1.0f, 1.0f, 1.0f))
    let start = RingRay(RingPoint(0.0f))

    // Z ring = handle 2; the gizmo is one unit long so local and world distances match.
    Check(GizmoBeginDrag(target, GizmoMode.Rotate, GizmoSpace.World, 1.0f, start, 2),
          "the Z ring accepts a drag on its circumference")

    var delta = GizmoUpdateDrag(RingRay(RingPoint(10.0f)), false)
    Check(delta.changed, "moving the ray produces a rotation delta")
    Check(Near(RotationAngle(delta), 10.0f, 0.5f), "a 10 degree drag reports 10 degrees")

    delta = GizmoUpdateDrag(RingRay(RingPoint(170.0f)), false)
    Check(Near(RotationAngle(delta), 170.0f, 0.7f), "a 170 degree drag reports 170 degrees")
    Check(delta.rotation.w > 0.0f, "170 degrees stays on the near side of the quaternion")

    // The seam: the raw atan2 angle is now -170 degrees, but the total must keep counting
    // forward to 190. The quaternion w flips sign exactly when the angle passes 180.
    delta = GizmoUpdateDrag(RingRay(RingPoint(190.0f)), false)
    Check(Near(RotationAngle(delta), 190.0f, 0.7f), "crossing the seam keeps counting to 190 degrees")
    Check(delta.rotation.w < 0.0f, "190 degrees crosses the quaternion seam instead of snapping back")

    // Going back is the net angle from the grab, not the path length. Step through an
    // intermediate angle, as real frames do; a direct 190 -> 10 jump is an exact half turn and
    // therefore ambiguous even for a human dial.
    delta = GizmoUpdateDrag(RingRay(RingPoint(100.0f)), false)
    Check(Near(RotationAngle(delta), 100.0f, 0.6f), "dragging back through 100 degrees follows the dial")
    delta = GizmoUpdateDrag(RingRay(RingPoint(10.0f)), false)
    Check(Near(RotationAngle(delta), 10.0f, 0.5f), "dragging back reports the net angle")

    // The same progression in the negative direction, again frame by frame.
    delta = GizmoUpdateDrag(RingRay(RingPoint(-100.0f)), false)
    Check(Near(RotationAngle(delta), 100.0f, 0.6f), "reversing through -100 degrees follows the dial")
    delta = GizmoUpdateDrag(RingRay(RingPoint(-190.0f)), false)
    Check(Near(RotationAngle(delta), 190.0f, 0.7f), "crossing the seam backwards keeps counting")
    Check(delta.rotation.w < 0.0f, "the backwards crossing also passes 180 degrees")

    GizmoEndDrag()
    if (g_failures > 0) {
        return 1
    }
    print("OK: rotation gizmo accumulates past the seam\n")
    return 0
}
