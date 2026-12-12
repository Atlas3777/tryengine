options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

//! A docked panel has no title bar and no rectangle of its own: the dock node owns both. Full
//! screen for it therefore means leaving the dock, and the panel has to come back into the same
//! node afterwards. The panel this matters most for is the game view, which is normally a
//! hidden tab next to the scene view and is never drawn: its `docked` state is from the last
//! time it was the visible tab, and a toggle that trusted it would ask the node to resize its
//! own tab, which ImGui silently refuses.
//!
//! The test builds a real dockspace with two tabs in one node and drives
//! `MaximizePanel`/`RestorePanel` — the commands Play uses — plus the Ctrl+M toggle.

require tryeditor/core/EditorWindows

require imgui
require imgui_app_headless
require imgui/imgui_boost_runtime
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_docking_builtin
require imgui/imgui_boost_v2
require math

var g_failures : int
var g_drawn_a : bool
var g_docked_a : bool
var g_pos_a : float2
var g_size_a : float2
var g_drawn_b : bool
var g_docked_b : bool
var g_pos_b : float2
var g_size_b : float2
var g_work_pos : float2
var g_work_size : float2
var g_work_captured : bool = false

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Same(a, b : float2) : bool {
    return length(a - b) <= 1.0f
}

//! One editor frame: the dockspace, then the two panels the way `DrawEditor` submits them.
def private Frame() {
    begin_frame()
    NewFrame()
    EditorWindows::BeginFrame()
    g_drawn_a = false
    g_drawn_b = false
    if (!g_work_captured) {
        // The work area of the main viewport is only valid once a frame has begun.
        g_work_pos = GetMainViewport().WorkPos
        g_work_size = GetMainViewport().WorkSize
        g_work_captured = true
    }
    dockspace(DOCK, (flags = ImGuiDockNodeFlags.None)) {
        EditorWindows::BeforeWindow(PANEL_A, "PanelA", "Panel A")
        window(PANEL_A, (text = "PanelA", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
            EditorWindows::AfterWindowBegin("Panel A")
            g_drawn_a = true
            g_pos_a = GetWindowPos()
            g_size_a = GetWindowSize()
            g_docked_a = IsWindowDocked()
            text(PANEL_A_BODY, (text = "a"))
        }
        EditorWindows::BeforeWindow(PANEL_B, "PanelB", "Panel B")
        window(PANEL_B, (text = "PanelB", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
            EditorWindows::AfterWindowBegin("Panel B")
            g_drawn_b = true
            g_pos_b = GetWindowPos()
            g_size_b = GetWindowSize()
            g_docked_b = IsWindowDocked()
            text(PANEL_B_BODY, (text = "b"))
        }
    }
    Render()
    end_of_frame()
}

//! Two tabs in the dockspace's central node, which is the layout of the scene and game views.
def private DockBoth() {
    if (DOCK.dock_id == 0u) {
        return
    }
    DockBuilderSetNodeSize(DOCK.dock_id, ImVec2(g_work_size.x, g_work_size.y))
    DockBuilderDockWindow("PanelA", DOCK.dock_id)
    DockBuilderDockWindow("PanelB", DOCK.dock_id)
    DockBuilderFinish(DOCK.dock_id)
}

//! A floating window that fills the work area: what a maximized panel has to look like.
def private FillsWorkArea(pos, size : float2) : bool {
    return Same(pos, g_work_pos) && Same(size, g_work_size)
}

[export]
def main() : int {
    CreateContext(null)
    DisableIniPersistence()
    imgui_headless_init_fonts()
    imgui_headless_set_display_size(1024.0f, 640.0f)
    // The editor turns docking on in C++ (`ImGuiPass`); a script test has to ask for it.
    var io & = unsafe(GetIO())
    io.ConfigFlags |= ImGuiConfigFlags.DockingEnable

    Frame()
    Frame()
    DockBoth()
    Frame()
    Frame()

    Check(g_work_captured, "the main viewport work area was read")
    // Panel B is the visible tab and A is hidden behind it, so A is never drawn.
    Check(g_drawn_b && g_docked_b, "the visible panel is a docked tab")
    Check(!g_drawn_a, "the second panel is a hidden tab")
    Check(!FillsWorkArea(g_pos_b, g_size_b) == false, "the dock node fills the work area")

    // Play maximizes the game view by name: no focus, and the panel may be the hidden tab.
    Check(EditorWindows::MaximizePanel("Panel A"), "the hidden tab is not full screen yet")
    Frame()
    Check(g_drawn_a && !g_docked_a, "a maximized docked panel leaves the dock and is drawn")
    Check(FillsWorkArea(g_pos_a, g_size_a), "the maximized panel fills the work area")
    Check(g_docked_b && FillsWorkArea(g_pos_b, g_size_b), "the other panel keeps its dock")
    Check(EditorWindows::IsPanelFullscreen("Panel A"), "the maximized panel reports full screen")
    Check(!EditorWindows::IsPanelFullscreen("Panel B"), "the docked panel does not")

    // Stop puts it back into the same node: A becomes a hidden tab again and B keeps the node.
    EditorWindows::RestorePanel("Panel A")
    Frame()
    Frame()
    Check(!g_drawn_a, "the restored panel is a tab of the dock again")
    Check(g_docked_b && FillsWorkArea(g_pos_b, g_size_b), "the dock is back after the restore")
    Check(!EditorWindows::HasFullscreenPanel(), "no panel is left full screen")
    Check(!EditorWindows::IsPanelFullscreen("Panel A"), "a restored panel reports no full screen")

    // Restoring a panel that is not full screen is a no-op: a hidden tab keeps its stale
    // geometry from the last time it was drawn, and must not be taken full screen by it.
    EditorWindows::RestorePanel("Panel A")
    Frame()
    Check(!g_drawn_a, "restoring a hidden tab keeps it a hidden tab")
    Check(g_docked_b && FillsWorkArea(g_pos_b, g_size_b), "restoring a hidden tab leaves the dock")
    Check(!EditorWindows::HasFullscreenPanel(), "the no-op restore left nothing full screen")

    // Ctrl+M / the Window menu: the visible panel goes full screen and comes back into the dock.
    let docked_size = g_size_b
    EditorWindows::ToggleFullscreenPanel()
    Frame()
    Check(g_drawn_b && !g_docked_b, "the hotkey undocks the focused panel")
    Check(FillsWorkArea(g_pos_b, g_size_b), "the hotkey fills the work area")
    EditorWindows::ToggleFullscreenPanel()
    Frame()
    Frame()
    Check(g_drawn_b && g_docked_b, "the second hotkey puts the panel back into the dock")
    Check(!g_docked_a || !g_drawn_a, "the other panel is still a hidden tab")
    Check(Same(g_size_b, docked_size), "the dock still owns the work area")

    DestroyContext(null)
    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("EDITOR PANEL FULLSCREEN OK\n")
    return 0
}
