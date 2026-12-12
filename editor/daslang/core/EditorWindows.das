options gen2
options relaxed_assign = false

module EditorWindows shared public

//! Tool-window behaviour of the editor panels: the Window menu can hide and restore a panel,
//! and a panel can be shown full screen (the Windows-like maximize/restore button in the title
//! bar of a floating window, the same toggle on a double-click of its title bar, or the Window
//! menu / Ctrl+M for the focused panel — a docked panel has no title bar of its own).
//!
//! ImGui's own double-click on a title bar collapses the window, which leaves a title-bar
//! strip that cannot be resized, so panels pass `ImGuiWindowFlags.NoCollapse`. The rectangle
//! is queued and applied by `BeforeWindow` of the next frame, before the panel's `Begin`, so
//! the running frame is never resized under its own content.
//!
//! A floating panel is maximized by geometry: its rectangle is the work area of its viewport,
//! and the state is recognized from that rectangle, so a layout saved while maximized still
//! reads as maximized on the next start. Nothing pins the window, so a maximized panel can
//! still be dragged away (it simply stops being maximized).
//!
//! A docked panel is maximized by leaving the dock: a dock node owns the rectangle of its tabs,
//! so the panel cannot grow inside it. The dock layout is saved as `imgui.ini` text first and
//! loaded back on restore, which is what puts the panel into its own node with the split sizes
//! and tab order of every other panel untouched.
//!
//! `BeforeWindow` runs every frame, also for a closed panel (the panel function itself is
//! always called), which keeps the menu entry and its `open` pointer valid across a script
//! reload even while the window is hidden.

// The host-specific calls below (window geometry, the window's viewport, the title-bar
// button) are not wrapped by dasImgui's widget layer because they implement the host's own
// window policy.
options _allow_imgui_legacy = true

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_boost_runtime
require TryEditor
require math
require strings

struct EditorWindow {
    caption : string
    title : string
    open : bool?
    maximized : bool = false
    restore_pos : float2
    restore_size : float2
    restore_valid : bool = false
    pending : bool = false
    pending_pos : float2
    pending_size : float2
    //! Observed last frame: the Window menu has no cursor position to take them from.
    last_pos : float2
    last_size : float2
    //! The panel was drawn this frame. A hidden tab of a dock node is not, and then everything
    //! else here is from the last time it was the visible tab: such a panel is docked, whatever
    //! the stale geometry says.
    drawn : bool = false
    //! The panel is a tab of a dock node, so the node owns its rectangle and its title bar.
    docked : bool = false
    //! The panel left the dock for the full-screen view; `layout` is the `imgui.ini` text of the
    //! dock layout from before it left, put back on restore.
    docked_max : bool = false
    pending_undock : bool = false
    layout : string
}

var private g_windows : array<EditorWindow>

//! The dock layout to put back, applied at the start of the next frame. Loading `imgui.ini`
//! text rebuilds the whole dock tree, so it happens before any panel window is submitted
//! rather than in the middle of the panel that asked for it.
var private g_pending_layout : string

def private ApplyPendingLayout() {
    if (empty(g_pending_layout)) {
        return
    }
    LoadEditorLayout(g_pending_layout)
    g_pending_layout = ""
}

//! Call once per frame, before the first panel: applies a deferred layout restore and forgets
//! which panels were drawn last frame.
def public BeginFrame() {
    for (i in range(length(g_windows))) {
        g_windows[i].drawn = false
    }
    ApplyPendingLayout()
}

//! The last panel that had the focus. A docked panel has no title bar of its own to hang the
//! button on, so the Window menu and Ctrl+M act on this one.
var private g_focused_caption : string

def public FocusedCaption() : string => g_focused_caption

def private IndexOf(caption : string) : int {
    for (i in range(length(g_windows))) {
        if (g_windows[i].caption == caption) {
            return i
        }
    }
    return -1
}

def private Entry(caption : string) : int {
    var index = IndexOf(caption)
    if (index < 0) {
        g_windows |> push(EditorWindow(caption = caption))
        index = length(g_windows) - 1
    }
    return index
}

def private VisibleTitle(title : string) : string {
    let marker = find(title, "###")
    return marker < 0 ? title : slice(title, 0, marker)
}

//! A window counts as maximized when it covers (almost) the whole work area. Exact equality is
//! too strict: a layout saved on another monitor can stick out past the edges, and one saved
//! while the work area was taller can overflow it. Anything that covers 85% of both axes reads
//! as "full screen" to the user, so the button must offer restore for it.
def private Covers(pos, size, work_pos, work_size : float2) : bool {
    let covered_x = min(pos.x + size.x, work_pos.x + work_size.x) - max(pos.x, work_pos.x)
    let covered_y = min(pos.y + size.y, work_pos.y + work_size.y) - max(pos.y, work_pos.y)
    return covered_x >= work_size.x * 0.85f && covered_y >= work_size.y * 0.85f
}

//! Whether the rectangle is a sane thing to return to: inside the work area and not bigger than it.
def private Fits(pos, size, work_pos, work_size : float2) : bool {
    let inside = pos.x >= work_pos.x - 1.0f && pos.y >= work_pos.y - 1.0f
    let small_enough = size.x <= work_size.x + 1.0f && size.y <= work_size.y + 1.0f
    return inside && small_enough
}

def private OverTitle(pos, size : float2; mouse : float2; title_height : float) : bool {
    return mouse.x >= pos.x && mouse.x < pos.x + size.x && mouse.y >= pos.y && mouse.y < pos.y + title_height
}

def private Inside(rect : float4; point : float2) : bool {
    return point.x >= rect.x && point.x < rect.z && point.y >= rect.y && point.y < rect.w
}

//! Geometry of the title-bar button: left of ImGui's close button, one font height square.
def private TitleButtonRect(pos, size : float2) : float4 {
    let style & = GetStyle()
    let button_size = GetFontSize()
    let close_left = pos.x + size.x - style.FramePadding.x - button_size
    let min_x = close_left - style.ItemInnerSpacing.x - button_size
    let min_y = pos.y + style.FramePadding.y
    return float4(min_x, min_y, min_x + button_size, min_y + button_size)
}

//! The work area the editor lays panels out in. It is the main viewport, not the viewport of
//! the current window: the Window menu and the hotkey toggle geometry outside any window, where
//! `GetWindowViewport` has no window to answer from and is null.
def private WorkViewport() => GetMainViewport()

def private DefaultRestore(var entry : EditorWindow) {
    let viewport = WorkViewport()
    entry.restore_size = viewport.WorkSize * 0.66f
    entry.restore_pos = viewport.WorkPos + (viewport.WorkSize - entry.restore_size) * 0.5f
    entry.restore_valid = true
}

def private ToggleMaximize(index : int; pos, size : float2) {
    let viewport = WorkViewport()
    // A hidden tab is a docked panel, but its body does not run, so `docked` was never
    // refreshed: taking the floating branch would ask a dock node to resize its own tab, which
    // it silently refuses. Deciding by "was it drawn" is what makes the hotkey and Play work on
    // a panel the user is not looking at.
    let docked = g_windows[index].docked || !g_windows[index].drawn
    if (g_windows[index].docked_max) {
        // Back into the dock exactly as it was: the saved text carries the dock id and the tab
        // order of every panel, so nothing else moves. It is applied at the start of the next
        // frame, when no panel window is half-submitted.
        g_pending_layout = g_windows[index].layout
        g_windows[index].docked_max = false
        g_windows[index].maximized = false
        g_windows[index].pending = false
        g_windows[index].pending_undock = false
        return
    }
    if (docked) {
        // A dock node owns its tabs' rectangle, so a full-screen tab has to leave the dock. The
        // layout is saved as ImGui ini text first: that text is the only description of the
        // split sizes, and re-docking by hand would rebuild the tree and lose them.
        g_windows[index].layout = SaveEditorLayout()
        if (empty(g_windows[index].layout)) {
            return
        }
        g_windows[index].docked_max = true
        g_windows[index].pending_undock = true
        g_windows[index].pending = true
        g_windows[index].pending_pos = viewport.WorkPos
        g_windows[index].pending_size = viewport.WorkSize
        return
    }
    if (g_windows[index].maximized) {
        if (!g_windows[index].restore_valid) {
            DefaultRestore(g_windows[index])
        }
        g_windows[index].pending_pos = g_windows[index].restore_pos
        g_windows[index].pending_size = g_windows[index].restore_size
    } else {
        if (Fits(pos, size, viewport.WorkPos, viewport.WorkSize)) {
            g_windows[index].restore_pos = pos
            g_windows[index].restore_size = size
            g_windows[index].restore_valid = true
        } else {
            // The window already overflows the work area, so there is nothing sensible to
            // return to; restore will hand out a centred smaller window instead.
            g_windows[index].restore_valid = false
        }
        g_windows[index].pending_pos = viewport.WorkPos
        g_windows[index].pending_size = viewport.WorkSize
    }
    g_windows[index].pending = true
}

//! True while a panel (docked or not) is showing full screen. A hidden tab is not drawn, so its
//! `maximized` is from the last time it was the visible tab and a panel that is not drawn cannot
//! be the one covering the screen; `docked_max` is the state it left behind when it undocked.
def public IsPanelFullscreen(caption : string) : bool {
    let index = IndexOf(caption)
    if (index < 0) {
        return false
    }
    return g_windows[index].docked_max || (g_windows[index].drawn && g_windows[index].maximized)
}

//! True while any panel is showing full screen: the Window menu offers restore.
def public HasFullscreenPanel() : bool {
    for (window in g_windows) {
        if (IsPanelFullscreen(window.caption)) {
            return true
        }
    }
    return false
}

def private IsPanelOpen(index : int) : bool {
    let open = g_windows[index].open
    if (open == null) {
        return false
    }
    return unsafe(*open)
}

//! Maximize the focused panel to the whole work area, or put it back. It is the keyboard-side
//! twin of the title-bar button: a docked panel has no title bar, so this is how it gets the
//! same toggle.
def public ToggleMaximizeFocused() {
    let index = IndexOf(g_focused_caption)
    if (index < 0 || !IsPanelOpen(index)) {
        return
    }
    ToggleMaximize(index, g_windows[index].last_pos, g_windows[index].last_size)
}

//! Full screen for a panel named by its caption, whatever the focus is. A caller that knows
//! the panel it wants does not go through the focus at all — Play hands the screen to the game
//! view, which is normally a hidden tab next to the scene view and never held the focus.
def public MaximizePanel(caption : string) : bool {
    let index = IndexOf(caption)
    if (index < 0 || !IsPanelOpen(index) || IsPanelFullscreen(caption)) {
        return false
    }
    ToggleMaximize(index, g_windows[index].last_pos, g_windows[index].last_size)
    return true
}

//! Puts a named panel back from full screen. Nothing happens when it is not the full-screen
//! one: the user may have put it back by hand while Play was running.
def public RestorePanel(caption : string) {
    if (!IsPanelFullscreen(caption)) {
        return
    }
    let index = IndexOf(caption)
    ToggleMaximize(index, g_windows[index].last_pos, g_windows[index].last_size)
}

//! Puts a maximized panel back before the editor closes: a panel left full screen would be
//! written to `imgui.ini` as a floating window, and the next start would begin with a layout
//! that has lost the panel's dock node.
def public RestoreFullscreenPanel() {
    for (i in range(length(g_windows))) {
        if (g_windows[i].docked_max) {
            ToggleMaximize(i, g_windows[i].last_pos, g_windows[i].last_size)
            // The editor closes right after this: no frame will draw a `BeginFrame`, and the
            // layout ImGui writes on shutdown is taken from the live windows, so the restore
            // has to happen here and now.
            ApplyPendingLayout()
            return
        }
    }
}

//! Ctrl+M and the Window menu: the full-screen panel goes back to where it was, or the focused
//! panel takes the whole work area. One command for both, so the keyboard cannot leave two
//! panels thinking they are the full-screen one.
def public ToggleFullscreenPanel() {
    for (i in range(length(g_windows))) {
        if (IsPanelFullscreen(g_windows[i].caption)) {
            ToggleMaximize(i, g_windows[i].last_pos, g_windows[i].last_size)
            return
        }
    }
    ToggleMaximizeFocused()
}

//! The title-bar button. ImGui clips items to the content area, so the title bar is submitted
//! under an explicit clip rect; the item then owns the click, which also keeps ImGui from
//! starting a window drag under the button.
def private DrawMaximizeButton(index : int; pos, size : float2) : bool {
    let style & = GetStyle()
    let rect = TitleButtonRect(pos, size)
    let bb = float4(rect.x, rect.y, rect.z, rect.w)
    let button_id = GetID("##window-maximize")
    var clicked = false

    PushClipRect(ImVec2(pos.x, pos.y), ImVec2(pos.x + size.x, pos.y + size.y), false)
    if (ItemAdd(bb, button_id)) {
        var hovered = false
        var held = false
        clicked = ButtonBehavior(bb, button_id, hovered, held, ImGuiButtonFlags.None)

        var dl = GetWindowDrawList()
        if (hovered || held) {
            let bg = GetColorU32(held ? ImGuiCol.ButtonActive : ImGuiCol.ButtonHovered)
            *dl |> AddRectFilled(ImVec2(rect.x, rect.y), ImVec2(rect.z, rect.w), bg, style.FrameRounding,
                                 ImDrawFlags.None)
        }

        let icon_col = GetColorU32(ImGuiCol.Text)
        let inset = (rect.z - rect.x) * 0.25f
        if (g_windows[index].maximized) {
            // Two overlapping squares: the Windows "restore" glyph.
            let offset = (rect.z - rect.x) * 0.22f
            *dl |> AddRect(ImVec2(rect.x + inset + offset, rect.y + inset),
                           ImVec2(rect.z - inset, rect.w - inset - offset), icon_col, 0.0f,
                           ImDrawFlags.None, 1.0f)
            *dl |> AddRect(ImVec2(rect.x + inset, rect.y + inset + offset),
                           ImVec2(rect.z - inset - offset, rect.w - inset), icon_col, 0.0f,
                           ImDrawFlags.None, 1.0f)
        } else {
            *dl |> AddRect(ImVec2(rect.x + inset, rect.y + inset), ImVec2(rect.z - inset, rect.w - inset),
                           icon_col, 0.0f, ImDrawFlags.None, 1.0f)
        }
    }
    PopClipRect()
    return clicked
}

//! Call once before the panel's `window(...)`: `title` is the string passed to `Begin` (the
//! key `SetWindowPos` looks the window up by), `caption` is the stable name in the Window menu.
def public BeforeWindow(var state : WindowState; title : string; caption : string = "") {
    let index = Entry(empty(caption) ? VisibleTitle(title) : caption)
    g_windows[index].title = title
    g_windows[index].open = unsafe(addr(state.open))
    if (g_windows[index].pending) {
        if (g_windows[index].pending_undock) {
            // Leaving the dock is a one-frame request on the window's own `Begin`.
            SetNextWindowDockID(0u, ImGuiCond.Always)
            g_windows[index].pending_undock = false
        }
        SetWindowPos(g_windows[index].title, g_windows[index].pending_pos, ImGuiCond.Always)
        SetWindowSize(g_windows[index].title, g_windows[index].pending_size, ImGuiCond.Always)
        g_windows[index].pending = false
    }
}

//! Call inside the open window body. `caption` matches the one passed to `BeforeWindow`.
def public AfterWindowBegin(caption : string) {
    let index = IndexOf(caption)
    if (index < 0) {
        return
    }

    let pos = GetWindowPos()
    let size = GetWindowSize()
    let window_pos = float2(pos.x, pos.y)
    let window_size = float2(size.x, size.y)
    g_windows[index].last_pos = window_pos
    g_windows[index].last_size = window_size
    g_windows[index].drawn = true
    g_windows[index].docked = IsWindowDocked()
    if (IsWindowFocused()) {
        g_focused_caption = caption
    }

    // A docked panel is a tab: its rectangle and its title bar belong to the node, so there is
    // no title-bar button and no geometry to track. The full-screen toggle for it is the
    // Window menu / Ctrl+M, which acts on the focused panel.
    if (g_windows[index].docked) {
        g_windows[index].maximized = false
        g_windows[index].docked_max = false
        g_windows[index].layout = ""
        return
    }

    let viewport = WorkViewport()
    g_windows[index].maximized = Covers(window_pos, window_size, viewport.WorkPos, viewport.WorkSize)

    let button = TitleButtonRect(window_pos, window_size)
    let over_button = Inside(button, GetMousePos())
    if (DrawMaximizeButton(index, window_pos, window_size)) {
        ToggleMaximize(index, window_pos, window_size)
    }

    let over_title = OverTitle(window_pos, window_size, GetMousePos(), GetFrameHeight())
    if (over_title && !over_button) {
        if (IsWindowHovered(ImGuiHoveredFlags.None) && IsMouseDoubleClicked(ImGuiMouseButton.Left)) {
            ToggleMaximize(index, window_pos, window_size)
        }
    }
}

//! The Window menu: one checkable item per panel, bound directly to the panel's `open` state.
def public DrawWindowMenuItems() {
    for (window in g_windows) {
        MenuItem(window.caption, "", window.open, true)
    }
}
