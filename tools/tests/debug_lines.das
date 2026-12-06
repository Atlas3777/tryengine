options gen2
options relaxed_assign = false

//! The debug line buffer is passed to C++ and the shader by value layout, and the frustum
//! overlay relies on a per-line width: zero means "the pass-wide thickness", a positive value
//! overrides it for that line. Keep all three sides in step.

require tryeditor/panels/debug/DebugRender

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    // start (12) + packed color (4) + end (12) + width (4).
    Check(int(typeinfo sizeof(type<DebugLine>)) == 32, "DebugLine keeps the 32-byte C++/shader layout")

    ClearDebugLines()
    AddLine(float3(0.0f, 0.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), Color.Grey)
    AddLine(float3(0.0f, 0.0f, 0.0f), float3(0.0f, 1.0f, 0.0f), Color.LightGrey, 1.5f)

    Check(length(DebugLines) == 2, "two lines are queued")
    Check(DebugLines[0].width == 0.0f, "a line without a width uses the pass-wide thickness")
    Check(DebugLines[1].width == 1.5f, "a line can override the thickness")
    Check(DebugLines[1].color[0] == 175u8, "light gray is the frustum color")

    ClearDebugLines()
    if (g_failures > 0) {
        return 1
    }
    print("OK: debug lines carry a per-line width\n")
    return 0
}
