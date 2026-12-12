options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

//! Double-clicking the title bar of a floating editor panel maximizes it instead of
//! collapsing it, and the second double-click restores the previous rectangle. The same toggle
//! sits on the Windows-like title-bar button drawn next to ImGui's close cross. The rule lives
//! in `tryeditor/core/EditorWindows` and runs inside a panel's window body, so this test draws
//! a real floating window in the headless ImGui context and drives the mouse through ImGui's
//! input queue. The failure mode it guards against is the stock behaviour: ImGui collapses the
//! window on that double-click, which leaves a strip that cannot be resized at all.

require tryeditor/core/EditorWindows

require imgui
require imgui_app_headless
require imgui/imgui_boost_runtime
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2
require math

var g_title : string = "Maximize probe"

def private Title() : string {
    // The visible part changes while the "###" suffix keeps the ImGui identity: the maximize
    // state must survive that, exactly like the Scene View's dirty star does.
    return "{g_title}###MaximizeProbe"
}

var g_failures : int
var g_pos : float2
var g_size : float2
var g_collapsed : bool
var g_work_pos : float2
var g_work_size : float2
var g_work_captured : bool = false
var g_body_ran : bool = false

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Same(a, b : float2) : bool {
    return length(a - b) <= 1.0f
}

def private Frame() {
    begin_frame()
    g_body_ran = false
    NewFrame()
    EditorWindows::BeforeWindow(PROBE_WIN, Title(), "Probe")
    window(PROBE_WIN, (text = Title(), closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Probe")
        g_body_ran = true
        g_pos = GetWindowPos()
        g_size = GetWindowSize()
        g_collapsed = IsWindowCollapsed()
        if (!g_work_captured) {
            let viewport = GetWindowViewport()
            g_work_pos = viewport.WorkPos
            g_work_size = viewport.WorkSize
            g_work_captured = true
        }
        text(PROBE_BODY, (text = "body"))
    }
    Render()
    end_of_frame()
}

def private DoubleClick(x, y : float) {
    synth_mouse_move(x, y)
    Frame()
    synth_mouse_button(0, 1)
    Frame()
    synth_mouse_button(0, 0)
    Frame()
    synth_mouse_button(0, 1)
    Frame()
    synth_mouse_button(0, 0)
    Frame()
    // The geometry queued by the double-click is applied at the top of this frame.
    Frame()
}

//! Centre of the title-bar button: `EditorWindows` puts it left of ImGui's close cross.
def private TitleButtonCenter() : float2 {
    let style & = GetStyle()
    let button = GetFontSize()
    let close_left = g_pos.x + g_size.x - style.FramePadding.x - button
    let min_x = close_left - style.ItemInnerSpacing.x - button
    return float2(min_x + button * 0.5f, g_pos.y + style.FramePadding.y + button * 0.5f)
}

def private Click(x, y : float) {
    synth_mouse_move(x, y)
    Frame()
    synth_mouse_button(0, 1)
    Frame()
    synth_mouse_button(0, 0)
    Frame()
    // The geometry queued by the click is applied at the top of this frame.
    Frame()
}

[export]
def main() : int {
    CreateContext(null)
    DisableIniPersistence()
    imgui_headless_init_fonts()
    imgui_headless_set_display_size(1024.0f, 640.0f)

    // Let the window settle at its first-use position and size.
    Frame()
    Frame()
    Frame()
    Check(g_work_captured, "the window viewport was read")
    Check(!g_collapsed, "the probe window starts expanded")
    let start_pos = g_pos
    let start_size = g_size
    Check(!Same(start_size, g_work_size), "the probe starts smaller than the work area")

    // Click inside the title bar, not on a widget: the title is drawn from the window top.
    DoubleClick(start_pos.x + 10.0f, start_pos.y + 5.0f)
    Check(!g_collapsed, "a title-bar double-click does not collapse the window")
    Check(Same(g_pos, g_work_pos), "the maximized window starts at the work-area origin")
    Check(Same(g_size, g_work_size), "the maximized window fills the work area")

    // The Scene View title grows a dirty star while the panel is maximized; the identity
    // after "###" is what keeps the restore state attached to the same window.
    g_title = "Maximize probe (edited)"
    Frame()
    DoubleClick(g_pos.x + 10.0f, g_pos.y + 5.0f)
    Check(!g_collapsed, "the restored window stays expanded")
    Check(Same(g_pos, start_pos), "the second double-click restores the position")
    Check(Same(g_size, start_size), "the second double-click restores the size")

    // The title-bar button is the discoverable form of the same toggle.
    var button = TitleButtonCenter()
    Click(button.x, button.y)
    Check(Same(g_pos, g_work_pos), "the title-bar button maximizes from the work-area origin")
    Check(Same(g_size, g_work_size), "the title-bar button fills the work area")
    button = TitleButtonCenter()
    Click(button.x, button.y)
    Check(Same(g_pos, start_pos), "the title-bar button restores the position")
    Check(Same(g_size, start_size), "the title-bar button restores the size")

    // A layout saved while maximized can be larger than the current work area (a different
    // monitor, a taller screen). It still counts as "full screen", so the button must give a
    // normal window back instead of shrinking it by a few pixels.
    SetWindowPos(Title(), g_work_pos + float2(5.0f, 5.0f), ImGuiCond.Always)
    SetWindowSize(Title(), g_work_size + float2(0.0f, 90.0f), ImGuiCond.Always)
    Frame()
    Check(g_size.y > g_work_size.y, "the probe outgrew the work area")
    button = TitleButtonCenter()
    Click(button.x, button.y)
    Check(g_size.x < g_work_size.x, "an overflowing layout restores to a normal window")

    // Closing a panel is just its live `open` flag; the Window menu writes the same flag.
    PROBE_WIN.open = false
    Frame()
    Check(!g_body_ran, "a closed window skips its body")
    PROBE_WIN.open = true
    Frame()
    Check(g_body_ran, "reopening draws the window again")

    // The Window menu and Ctrl+M call the same toggle from between frames, where no panel
    // window is open: the work area has to come from the main viewport there, not from the
    // viewport of a current window (there is none, and it reads as null).
    let before_pos = g_pos
    let before_size = g_size
    EditorWindows::ToggleFullscreenPanel()
    Frame()
    Check(Same(g_pos, g_work_pos) && Same(g_size, g_work_size),
          "the hotkey fills the work area for the focused panel")
    EditorWindows::ToggleFullscreenPanel()
    Frame()
    Check(Same(g_pos, before_pos) && Same(g_size, before_size),
          "the second hotkey restores the floating rectangle")

    DestroyContext(null)
    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("EDITOR WINDOW MAXIMIZE OK\n")
    return 0
}
