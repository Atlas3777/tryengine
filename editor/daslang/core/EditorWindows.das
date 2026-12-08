options gen2
options relaxed_assign = false

module EditorWindows shared public

//! Tool-window behaviour of the editor panels: the Window menu can hide and restore a panel,
//! and a floating panel has the Windows-like maximize/restore button in its title bar (the
//! same toggle sits on a double-click of the title bar).
//!
//! ImGui's own double-click on a title bar collapses the window, which leaves a title-bar
//! strip that cannot be resized, so panels pass `ImGuiWindowFlags.NoCollapse`. The rectangle
//! is queued and applied by `BeforeWindow` of the next frame, before the panel's `Begin`, so
//! the running frame is never resized under its own content. Docked panels are left alone:
//! their title bar is a tab, and the docking layout owns the rectangle.
//!
//! "Maximized" is not a flag but the geometry: a floating panel whose rectangle is the work
//! area of its viewport. Nothing pins the window, so a maximized panel can still be dragged
//! away (it simply stops being maximized), and a layout saved while maximized is recognized
//! on the next start.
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
}

var private g_windows : array<EditorWindow>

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

def private DefaultRestore(var entry : EditorWindow) {
    let viewport = GetWindowViewport()
    entry.restore_size = viewport.WorkSize * 0.66f
    entry.restore_pos = viewport.WorkPos + (viewport.WorkSize - entry.restore_size) * 0.5f
    entry.restore_valid = true
}

def private ToggleMaximize(index : int; pos, size : float2) {
    let viewport = GetWindowViewport()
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
        SetWindowPos(g_windows[index].title, g_windows[index].pending_pos, ImGuiCond.Always)
        SetWindowSize(g_windows[index].title, g_windows[index].pending_size, ImGuiCond.Always)
        g_windows[index].pending = false
    }
}

//! Call inside the open window body. `caption` matches the one passed to `BeforeWindow`.
def public AfterWindowBegin(caption : string) {
    let index = IndexOf(caption)
    if (index < 0 || IsWindowDocked()) {
        return
    }

    let pos = GetWindowPos()
    let size = GetWindowSize()
    let window_pos = float2(pos.x, pos.y)
    let window_size = float2(size.x, size.y)
    let viewport = GetWindowViewport()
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
