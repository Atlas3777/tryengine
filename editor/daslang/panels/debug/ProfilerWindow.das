options gen2
options relaxed_assign = false
options _allow_imgui_legacy = true

module ProfilerWindow shared public

//! Profiler panel: the timeline slider, the timeline, the call tree of one frame, the scope
//! list, and a plot that lives in its own window.
//!
//! Frames come from the C++ profiler (engine/core/Profiler.hpp) through tryRenderer. The
//! engine never trims history: only Reset clears it. Export writes the whole capture to
//! logs/ in the compact format of ProfilerLog.hpp, the same format a running capture (game
//! client included) writes, and Load latest reads the newest of those back in.
//!
//! Call names and their text widths are cached per scope, and a window that holds thousands
//! of frames is drawn as an aggregate: the panel's own cost must stay out of the frame it
//! measures.
//!
//! Everything custom is painted through the window draw list (imgui_drawlist_builtin
//! primitives), which is why this file opts into the legacy imgui surface.

require tryengine/core/Profiling
require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_colors
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require tryRenderer
require TryEditor
require math
require strings
require tryeditor/core/EditorWindows

let private LANE_HEIGHT = 20.0f
let private BAR_HEIGHT = 18.0f
let private TIMELINE_TOP = 34.0f
let private TIMELINE_BAND_GAP = 26.0f
let private MIN_BAR_WIDTH = 4.0f
let private PICK_SLOP = 2.0f
let private MIN_PX_PER_FRAME = 0.5f
// Deep enough that a microsecond call in a 16 ms frame spans the window: at 1e7 px per frame
// one pixel is 1.6 ns, finer than anything the timestamps resolve.
let private MAX_PX_PER_FRAME = 1.0e7f
let private DEFAULT_PX_PER_FRAME = 8.0f
// Names next to narrow bars need room between neighbours, hence the scale floor.
let private LABEL_PX_PER_FRAME = 120.0f
let private CALL_ZOOM_FILL = 0.8f
let private CALL_ZOOM_LEFT = 0.1f
let private MAX_CPU_LANES = 10
let private MAX_GPU_LANES = 10
let private TREE_ROW_HEIGHT = 16.0f
let private SCOPE_ROW_HEIGHT = 16.0f
let private SCOPE_INDENT = 12.0f
let private SCOPE_SWATCH = 8.0f
let private SLIDER_HEIGHT = 16.0f
let private SLIDER_THUMB_MIN = 24.0f
let private PLOT_MIN_HEIGHT = 140.0f
// The plot keeps whole frames, so its window is a count, not a scale: four frames is the floor
// where a curve still reads as a curve.
let private MIN_PLOT_FRAMES = 4
// What the plot opens on: a couple of seconds at a high frame rate, wide enough that a spike is
// visible and narrow enough that the curve is not one sample per twenty frames.
let private DEFAULT_PLOT_FRAMES = 2000
// A curve this wide cannot show more than a few thousand samples, and every extra sample is a
// per-frame history read: a window over 150k frames is plotted with a stride instead.
let private PLOT_SAMPLES = 2048
let private MAX_SERIES = 8
// The zone ranking is a window of its own and reorders at most twice a second: a list that
// reshuffles every frame cannot be read.
let private RANK_REFRESH_SEC = 0.5f
let private TREE_INDENT = 14.0f
let private MAX_TREE_DEPTH = 32
// Below this many pixels per frame a bar is narrower than the space it describes: the
// timeline switches to an aggregated view instead of drawing every call of every frame.
let private AGG_COLUMN_PX = 3.0f
// A window with more calls than this is aggregated even when the bars would fit: walking
// them one by one is the cost the aggregated view exists to remove.
let private MAX_DRAWN_CALLS = 20000
// The aggregate summarises a window that moves by a frame per displayed frame; rebuilding it
// faster than this would only cost, never show.
let private AGG_REFRESH_SEC = 0.12f

let private COL_BG = rgba(18, 18, 22, 255)
let private COL_GRID = rgba(48, 48, 56, 255)
let private COL_FRAME_LINE = rgba(70, 70, 80, 255)
let private COL_TEXT = rgba(230, 230, 235, 255)
let private COL_TEXT_DIM = rgba(140, 140, 150, 255)
let private COL_FRAME_TIME = rgba(120, 120, 130, 255)
let private COL_HOVER = rgba(80, 90, 115, 90)
let private COL_SELECTED = rgba(110, 130, 175, 80)
let private COL_BAR = rgba(70, 110, 170, 55)
// The pinned frame is marked by a hairline, not a wash: a filled band hid the bars behind it.
let private COL_FOCUS = rgba(255, 200, 90, 190)
let private COL_GPU_BORDER = rgba(214, 196, 255, 170)
let private COL_GPU_DIVIDER = rgba(120, 100, 190, 180)
let private COL_OUTLINE = rgba(250, 250, 255, 230)
// One frame column out of two gets a whisper of a tint: neighbouring frames then read as
// separate columns instead of one long strip.
let private COL_COLUMN_TINT = rgba(130, 140, 170, 14)
let private COL_HOVER_OUTLINE = rgba(255, 255, 255, 110)
let private COL_BAR_TEXT = rgba(14, 14, 18, 235)

// Registration order of the zones: the aggregate timeline walks it to find its phases.
var private row_order : array<uint>
var private row_order_count : int = -1

// The zone ranking of the Scopes window: registered zones by the time they took over the whole
// capture, most expensive first.
var private scope_rank : array<uint>
var private scope_rank_count : int = -1
// Wall clock of the whole capture: the total of the depth-0 zone, so a row can say what share of
// the run it took.
var private rank_base : float = 0.0f
var private rank_clock : float = 0.0f
var private rank_stamp : float = -1000.0f
var private scopes_window_placed : bool = false

// Timeline camera. The left edge is stored split - a frame index plus the fraction of that
// frame already scrolled past - because one float cannot hold both: at 1e7 px per frame the
// offset inside a frame has to stay precise, and the frame number is the part that grows.
// `follow` pins the right edge to the newest frame; any manual move detaches it.
var private px_per_frame : float = DEFAULT_PX_PER_FRAME
var private cam_first : int = 0
var private cam_frac : float = 0.0f
var private follow : bool = true
// Content width of the last timeline draw, so the toolbar zooms the window it shows.
var private view_width : float = 400.0f

// Focused frame: -1 means "the newest frame in view". Clicking a bar pins a frame, and the
// call tree below always shows that frame.
var private focus_frame : int = -1
var private selected_event : int = -1
var private export_status : string = ""

// Cached depth-first order of one frame (event indices), rebuilt when the frame changes.
var private tree_rows : array<uint>
var private tree_frame : int = -1
var private tree_event_count : int = -1

// Right edge of the last bar label printed on each lane. A name is drawn only when it has
// room, so the timeline never turns into a pile of overlapping text.
var private label_end : array<float>

// Timeline bands: CPU calls on lanes by depth, GPU passes on their own lanes below a divider.
var private lane_scope_count : int = -1
var private cpu_lanes : int = 4
var private gpu_lanes : int = 2
var private gpu_lane_of : array<int>

// Timeline slider: the whole capture on one rail. `slider_drag` says the thumb is held,
// `slider_grab` where inside it the press landed - so the thumb does not jump under the cursor.
var private slider_drag : bool = false
var private slider_grab : float = 0.0f

// Call a menu was opened for. The menu body is drawn while the mouse is over the popup, which
// is exactly when the row or bar that opened it no longer reports being hovered.
var private menu_scope : uint = 0
var private menu_frame : int = -1
var private menu_event : int = -1
var private plot_window_placed : bool = false

// Plot series: scope indices picked from the right-click menu, plus an optional fixed scale so
// the curve does not breathe with every spike.
var private plot_series : array<uint>
var private plot_auto_scale : bool = true
var private plot_y_max : float = 16.0f

// Plot camera: the plot's own window over the capture. Whole frames - a curve reads at pixel
// resolution, not at the precision of a single call - and `plot_follow` pins the right edge to
// the newest frame.
var private plot_first : int = 0
var private plot_count : int = 0
var private plot_follow : bool = true
var private plot_slider_drag : bool = false
var private plot_slider_grab : float = 0.0f

// Names and text widths per scope, read once per scope instead of once per call in the
// window: at 54k visible frames the per-call lookup alone was most of the panel's frame cost.
var private scope_names : array<string>
var private scope_name_width : array<float>
var private scope_names_count : int = -1

// Aggregated timeline: per column the frame time, the stacked phase times and the GPU total.
var private agg_dt : array<float>
var private agg_gpu : array<float>
var private agg_ms : array<float>
var private agg_phases : array<uint>
var private agg_columns : int = 0
var private agg_first : int = -1
var private agg_last : int = -1
var private agg_dt_max : float = 0.0f
var private agg_gpu_max : float = 0.0f
var private agg_stamp : float = -1000.0f
var private agg_clock : float = 0.0f

var private palette : array<uint>
var private gpu_palette : array<uint>
var private initialized : bool = false

def private EnsureInit() {
    if (initialized) {
        return
    }
    initialized = true
    palette |> push(rgba(94, 170, 255, 255))
    palette |> push(rgba(255, 150, 90, 255))
    palette |> push(rgba(150, 220, 120, 255))
    palette |> push(rgba(230, 120, 200, 255))
    palette |> push(rgba(240, 210, 110, 255))
    palette |> push(rgba(120, 220, 220, 255))
    palette |> push(rgba(200, 160, 250, 255))
    palette |> push(rgba(240, 120, 120, 255))
    // GPU passes stay in the violet family: the band, the outline and the hue all say "GPU".
    gpu_palette |> push(rgba(150, 120, 240, 235))
    gpu_palette |> push(rgba(196, 124, 232, 235))
    gpu_palette |> push(rgba(120, 140, 255, 235))
    gpu_palette |> push(rgba(222, 132, 214, 235))
    gpu_palette |> push(rgba(128, 166, 255, 235))
    gpu_palette |> push(rgba(176, 110, 232, 235))
    PROFILE_RECORD_TOGGLE.value = ProfileIsRecording()
    PROFILE_FOLLOW.value = follow
    PROFILE_AUTOSCALE.value = plot_auto_scale
    PROFILE_CAPTURE.value = ProfileIsCapturing()
    PROFILE_PLOT_YMAX.value = plot_y_max
    PROFILE_VSYNC.value = EditorIsVSync()
}

def private SeriesColor(scope : uint) : uint {
    if (empty(palette)) {
        return COL_TEXT
    }
    return palette[int(scope) % length(palette)]
}

def private IsPlotted(scope : uint) : bool {
    for (item in plot_series) {
        if (item == scope) {
            return true
        }
    }
    return false
}

def private TogglePlot(scope : uint) {
    for (i in range(0, length(plot_series))) {
        if (plot_series[i] == scope) {
            plot_series |> erase(i)
            return
        }
    }
    if (length(plot_series) < MAX_SERIES) {
        plot_series |> push(scope)
    }
}

/// Registration order, rebuilt only when the scope set changes: no per-frame reshuffling.
def private EnsureRowOrder() {
    let count = int(ProfileScopeCount())
    if (count == row_order_count) {
        return
    }
    row_order_count = count
    row_order.clear()
    for (i in range(0, count)) {
        row_order |> push(uint(i))
    }
}

/// Names and text widths, refreshed only when the scope set changes. Reset and import change
/// the names behind the same count, so both call InvalidateScopeNames.
def private EnsureScopeNames() {
    let count = int(ProfileScopeCount())
    if (count == scope_names_count) {
        return
    }
    scope_names_count = count
    scope_names.clear()
    scope_name_width.clear()
    for (i in range(0, count)) {
        let name = ProfileScopeName(uint(i))
        scope_names |> push(name)
        scope_name_width |> push(CalcTextSize(name).x)
    }
}

def private InvalidateScopeNames() {
    scope_names_count = -1
}

def private ScopeName(scope : uint) : string {
    let index = int(scope)
    if (index < length(scope_names)) {
        return scope_names[index]
    }
    return ""
}

def private ScopeNameWidth(scope : uint) : float {
    let index = int(scope)
    if (index < length(scope_name_width)) {
        return scope_name_width[index]
    }
    return 0.0f
}

/// Zones ranked by the time they took over the whole capture, most expensive first.
///
/// The order comes from the profiler's own per-zone counters (`total_ms`), which are cheap to
/// read once per zone, and the rebuild is throttled: the totals only grow, so the ranking stays
/// put, and a list that reorders on every frame would be unreadable anyway.
def private RefreshScopeRank() {
    let count = int(ProfileScopeCount())
    scope_rank.clear()
    rank_base = 0.0f
    for (i in range(0, count)) {
        scope_rank |> push(uint(i))
        // The frame root is the only CPU zone at depth 0: its total is the wall clock.
        if (ProfileScopeDepth(uint(i)) == 0 && ProfileScopeKind(uint(i)) == 0) {
            rank_base = max(rank_base, ProfileScopeTotalMs(uint(i)))
        }
    }
    scope_rank_count = count
    // Insertion sort: the keys are floats read once per comparison and the list is dozens of
    // zones, so this costs less than building a key array and sorting that.
    for (i in range(1, count)) {
        let value = scope_rank[i]
        let key = ProfileScopeTotalMs(value)
        var j = i - 1
        while (j >= 0 && ProfileScopeTotalMs(scope_rank[j]) < key) {
            scope_rank[j + 1] = scope_rank[j]
            j -= 1
        }
        scope_rank[j + 1] = value
    }
}

def private EnsureScopeRank() {
    rank_clock += GetIO().DeltaTime
    let count = int(ProfileScopeCount())
    if (count != scope_rank_count || rank_clock - rank_stamp > RANK_REFRESH_SEC) {
        RefreshScopeRank()
        rank_stamp = rank_clock
    }
}

/// Width of the visible window, in frames: `width` pixels at the current scale, never more
/// than the whole capture.
def private ViewSpan(frames : int; width : float) : float {
    if (frames <= 0) {
        return 1.0f
    }
    return min(width / px_per_frame, float(frames))
}

/// Left edge of a frame's column in pixels. Deliberately relative to `cam_first`: the frame
/// number of a long capture never enters the float math, only the small offset into it.
def private FrameX(frame : int; origin_x : float; px : float) : float {
    return origin_x + (float(frame - cam_first) - cam_frac) * px
}

/// Park the window on the newest frame: the live edge is the right side of the view.
def private FollowCamera(frames : int; span : float) {
    let whole = int(floor(span))
    let part = span - float(whole)
    if (part <= 0.0f) {
        cam_first = max(0, frames - whole)
        cam_frac = 0.0f
    } else {
        cam_first = max(0, frames - whole - 1)
        cam_frac = 1.0f - part
    }
}

/// Keep the window inside the capture after a pan or a zoom. The fraction is normalized into
/// [0, 1) here, which is what lets the callers move the camera by per-pixel steps: those
/// steps are tiny next to a frame, and never touch the frame index itself.
def private ClampCamera(frames : int; span : float) {
    let shift = floor(cam_frac)
    cam_first += int(shift)
    cam_frac -= shift
    if (cam_first < 0) {
        cam_first = 0
        cam_frac = 0.0f
    }
    if (cam_first > frames - 1) {
        cam_first = frames - 1
        cam_frac = 0.0f
    }
    // Right edge past the newest frame: slide back by the overshoot, then re-normalize.
    let over = cam_frac + span - float(frames - cam_first)
    if (over > 0.0f) {
        cam_frac -= over
        let back = floor(cam_frac)
        cam_first = max(0, cam_first + int(back))
        cam_frac -= back
        if (cam_frac < 0.0f) {
            cam_frac = 0.0f
        }
    }
}

/// Leaving the live edge: the camera keeps its place and scale until the user re-attaches.
def private FreezeCamera() {
    follow = false
    PROFILE_FOLLOW.value = false
}

/// Everything "Reset" means: history, series, camera and the capture stream. One function so
/// the toolbar button and the row menu can never drift apart again.
def private ResetAll() {
    ProfileReset()
    InvalidateScopeNames()
    if (ProfileIsCapturing()) {
        ProfileStopCapture()
    }
    PROFILE_CAPTURE.value = false
    plot_series.clear()
    plot_count = 0
    plot_follow = true
    row_order_count = -1
    scope_rank_count = -1
    cam_first = 0
    cam_frac = 0.0f
    px_per_frame = DEFAULT_PX_PER_FRAME
    follow = true
    PROFILE_FOLLOW.value = true
    focus_frame = -1
    selected_event = -1
    export_status = ""
}

/// The menu of a call: the same items wherever a call can be right-clicked - a bar on the
/// timeline, a row of the call tree, a row of the scope list. `frame` and `event` are -1 for a
/// scope row: that is a function over history, not one call.
def private DrawScopeMenuBody(scope : uint; frame : int; event : int; frames_total : int; width : float) {
    let plotted = IsPlotted(scope)
    let room = length(plot_series) < MAX_SERIES
    if (MenuItem(plotted ? "Remove from plot" : "Add to plot", "", false, plotted || room)) {
        TogglePlot(scope)
        if (!plotted) {
            // The plot is its own window: a series added while it is closed would look like the
            // click did nothing.
            PROFILER_PLOT_WIN.open = true
        }
    }
    if (frame >= 0 && event >= 0) {
        if (MenuItem("Zoom to this call", "", false, true)) {
            ZoomToCall(frame, event, frames_total, width)
        }
        if (MenuItem("Pin this frame", "", false, true)) {
            focus_frame = frame
            selected_event = event
            FreezeCamera()
        }
    }
    if (MenuItem("Reset all history", "", false, true)) {
        ResetAll()
    }
}

/// Popup of a call picked off the timeline or the call tree, drawn where nothing clips it.
def private DrawPickedCallPopup(id : string; frames : int; width : float) {
    if (BeginPopup(id)) {
        DrawScopeMenuBody(menu_scope, menu_frame, menu_event, frames, width)
        EndPopup()
    }
}

/// Frame the call tree shows: the pinned one, or the newest one inside the window.
def private ResolveFocus(frames : int; span : float) : int {
    if (frames <= 0) {
        return -1
    }
    if (focus_frame >= 0) {
        return clamp(focus_frame, 0, frames - 1)
    }
    return clamp(cam_first + int(ceil(cam_frac + span)) - 1, 0, frames - 1)
}

/// Zoom by `factor`, keeping the frame `offset` pixels from the left edge in place. Detaches
/// the camera: zooming in means the user stopped to look at one call.
def private ZoomAt(factor : float; offset : float; frames : int; width : float) {
    let before = width / ViewSpan(frames, width)
    let anchor = cam_frac + offset / before
    px_per_frame = clamp(px_per_frame * factor, MIN_PX_PER_FRAME, MAX_PX_PER_FRAME)
    FreezeCamera()
    if (frames <= 0) {
        return
    }
    let span = ViewSpan(frames, width)
    cam_frac = anchor - offset / (width / span)
    ClampCamera(frames, span)
}

/// Frame one call: its duration fills most of the width. The shortcut for "the smallest
/// thing in this frame, full screen".
def private ZoomToCall(frame : int; event : int; frames : int; width : float) {
    let dt = max(ProfileFrameMs(uint(frame)), 0.001f)
    let duration = ProfileEventDuration(uint(frame), uint(event))
    if (duration <= 0.0f) {
        return
    }
    px_per_frame = clamp(width * CALL_ZOOM_FILL * dt / duration, MIN_PX_PER_FRAME, MAX_PX_PER_FRAME)
    FreezeCamera()
    let span = ViewSpan(frames, width)
    // The call starts a tenth of a screen in, so what led up to it stays visible.
    cam_first = frame
    cam_frac = ProfileEventStart(uint(frame), uint(event)) / dt - CALL_ZOOM_LEFT * span
    ClampCamera(frames, span)
}

/// Depth-first order of one frame: every call right after its parent, siblings by start.
///
/// Events are stored in the order they finish, so a parent sits after its children. Children
/// lists are prepended while walking the events backwards, which keeps them ascending: for
/// calls of one thread that order is also the order they started in.
def private BuildTree(frame : int) {
    tree_frame = frame
    tree_rows.clear()
    tree_event_count = int(ProfileFrameEventCount(uint(frame)))
    if (tree_event_count <= 0) {
        return
    }

    var first_child : array<int>
    var next_sibling : array<int>
    var roots : array<int>
    first_child |> resize(tree_event_count)
    next_sibling |> resize(tree_event_count)
    for (i in range(0, tree_event_count)) {
        first_child[i] = -1
        next_sibling[i] = -1
    }

    for (k in range(0, tree_event_count)) {
        let i = tree_event_count - 1 - k
        let parent = int(ProfileEventParent(uint(frame), uint(i)))
        if (parent < 0 || parent >= tree_event_count) {
            roots |> push(i)
            continue
        }
        next_sibling[i] = first_child[parent]
        first_child[parent] = i
    }

    var stack : array<int>
    for (k in range(0, length(roots))) {
        stack |> push(roots[length(roots) - 1 - k])
    }
    var kids : array<int>
    while (length(stack) > 0) {
        let node = stack[length(stack) - 1]
        pop(stack)
        tree_rows |> push(uint(node))
        kids.clear()
        var child = first_child[node]
        while (child >= 0) {
            kids |> push(child)
            child = next_sibling[child]
        }
        for (k in range(0, length(kids))) {
            stack |> push(kids[length(kids) - 1 - k])
        }
    }
}

def private EnsureTree(frame : int) {
    let count = int(ProfileFrameEventCount(uint(frame)))
    if (tree_frame == frame && tree_event_count == count) {
        return
    }
    BuildTree(frame)
}

/// "Root > Parent > Leaf" of one event, walking the parent links upwards.
def private EventPath(frame : int; event : int) : string {
    let count = int(ProfileFrameEventCount(uint(frame)))
    if (event < 0 || event >= count) {
        return ""
    }
    var path = ProfileScopeName(ProfileEventScope(uint(frame), uint(event)))
    var parent = int(ProfileEventParent(uint(frame), uint(event)))
    var guard = 0
    while (parent >= 0 && parent < count && guard < MAX_TREE_DEPTH) {
        let scope = ProfileEventScope(uint(frame), uint(parent))
        path = ProfileScopeName(scope) + " > " + path
        parent = int(ProfileEventParent(uint(frame), uint(parent)))
        guard += 1
    }
    return path
}

def private GpuColor(scope : uint) : uint {
    if (empty(gpu_palette)) {
        return COL_TEXT
    }
    return gpu_palette[int(scope) % length(gpu_palette)]
}

/// Lane counts come from the scope table: CPU lanes are the deepest nesting, GPU lanes are
/// the number of distinct passes. Cached because it walks every registered scope.
def private EnsureLaneCounts() {
    let count = int(ProfileScopeCount())
    if (count == lane_scope_count) {
        return
    }
    lane_scope_count = count
    var cpu = 1
    var gpu = 0
    gpu_lane_of |> resize(count)
    for (i in range(0, count)) {
        if (ProfileScopeKind(uint(i)) == 1) {
            // Пасс получает свою дорожку: два Opaque кадра лягут в одну полосу и не
            // перекроются, потому что они идут в разные моменты кадра.
            gpu_lane_of[i] = gpu < MAX_GPU_LANES ? gpu : MAX_GPU_LANES - 1
            gpu += 1
        } else {
            gpu_lane_of[i] = -1
            cpu = max(cpu, int(ProfileScopeDepth(uint(i))) + 1)
        }
    }
    cpu_lanes = clamp(cpu, 1, MAX_CPU_LANES)
    gpu_lanes = clamp(gpu, 0, MAX_GPU_LANES)
}

/// Vertical position of one call inside the timeline bands.
def private LaneY(gpu : bool; lane : int; top : float; gpu_top : float) : float {
    if (gpu) {
        return gpu_top + float(clamp(lane, 0, max(gpu_lanes - 1, 0))) * LANE_HEIGHT
    }
    return top + float(min(lane, cpu_lanes - 1)) * LANE_HEIGHT
}

/// Lane of a GPU pass: its index among the GPU scopes, so it never moves between frames.
def private GpuLane(scope : uint) : int {
    let index = int(scope)
    if (index < 0 || index >= length(gpu_lane_of)) {
        return 0
    }
    return max(gpu_lane_of[index], 0)
}

/// Pixel span of one call: the frame column, then the call inside it. Bars keep a 4 px
/// minimum, so a call of a few microseconds still has something to aim at.
def private BarSpan(frame : int; px : float; origin_x : float; start : float; duration : float; dt : float) : tuple<float; float> {
    let x0 = FrameX(frame, origin_x, px)
    let x1 = x0 + clamp(start / dt, 0.0f, 1.0f) * px
    let x2 = max(x1 + MIN_BAR_WIDTH, x0 + clamp((start + duration) / dt, 0.0f, 1.0f) * px)
    return (x1, x2)
}

/// Which of two candidate bars wins: the deepest, so a click inside a nested call never
/// reports its parent; a bar the cursor is strictly inside over one it reached only through
/// the slop; and the narrower call between near equals.
def private PickWins(strict : bool; depth : int; duration : float; best_strict : bool; best_depth : int; best_duration : float) : bool {
    if (best_depth < 0) {
        return true
    }
    if (strict != best_strict) {
        return strict
    }
    if (depth != best_depth) {
        return depth > best_depth
    }
    return duration < best_duration
}

/// Call under the cursor, or -1 for empty canvas (then only the frame is selected).
def private PickCall(frame : int; mouse : float2; origin_x : float; px : float; cpu_top : float; gpu_top : float) : int {
    let count = int(ProfileFrameEventCount(uint(frame)))
    let dt = max(ProfileFrameMs(uint(frame)), 0.001f)
    var best = -1
    var best_strict = false
    var best_depth = -1
    var best_duration = 0.0f
    for (e in range(0, count)) {
        let gpu = ProfileEventKind(uint(frame), uint(e)) == 1
        let scope = ProfileEventScope(uint(frame), uint(e))
        let lane = gpu ? GpuLane(scope) : int(ProfileEventDepth(uint(frame), uint(e)))
        let lane_y = LaneY(gpu, lane, cpu_top, gpu_top)
        if (mouse.y < lane_y || mouse.y > lane_y + BAR_HEIGHT) {
            continue
        }
        let depth = int(ProfileEventDepth(uint(frame), uint(e)))
        let duration = ProfileEventDuration(uint(frame), uint(e))
        let (x1, x2) = BarSpan(frame, px, origin_x, ProfileEventStart(uint(frame), uint(e)), duration, dt)
        let strict = mouse.x >= x1 && mouse.x <= x2
        if (!strict && (mouse.x < x1 - PICK_SLOP || mouse.x > x2 + PICK_SLOP)) {
            continue
        }
        if (PickWins(strict, depth, duration, best_strict, best_depth, best_duration)) {
            best = e
            best_strict = strict
            best_depth = depth
            best_duration = duration
        }
    }
    return best
}

/// Outline of one call. It reads the same rect the bars are drawn from, so a highlight can
/// never land on a different bar than the one the cursor is on.
def private DrawCallOutline(frame : int; event : int; origin_x : float; px : float; cpu_top : float; gpu_top : float; color : uint; thickness : float) {
    let gpu = ProfileEventKind(uint(frame), uint(event)) == 1
    let scope = ProfileEventScope(uint(frame), uint(event))
    let lane = gpu ? GpuLane(scope) : int(ProfileEventDepth(uint(frame), uint(event)))
    let lane_y = LaneY(gpu, lane, cpu_top, gpu_top)
    let dt = max(ProfileFrameMs(uint(frame)), 0.001f)
    let (x1, x2) = BarSpan(frame, px, origin_x, ProfileEventStart(uint(frame), uint(event)), ProfileEventDuration(uint(frame), uint(event)), dt)
    var dl = GetWindowDrawList()
    *dl |> AddRect(float2(x1 - 1.0f, lane_y - 1.0f), float2(x2 + 1.0f, lane_y + BAR_HEIGHT + 1.0f), color, 2.0f,
                   ImDrawFlags.None, thickness)
}

/// Zoom printed compactly: the useful range covers six orders of magnitude.
def private ZoomLabel(px : float) : string {
    if (px >= 1.0e6f) {
        let millions = px / 1.0e6f
        return "{millions:5.2f}M px/frame"
    }
    if (px >= 1.0e3f) {
        let thousands = px / 1.0e3f
        return "{thousands:5.2f}k px/frame"
    }
    return "{px:5.2f} px/frame"
}

/// A window of thousands of frames is a summary, not a wall of hairlines: one column per few
/// pixels, the frame time as a pale bar and the phase scopes stacked over it. Whole-window
/// work is a few hundred calls, where one bar per call would be one per call of every frame.
def private IsAggregateView(px : float; first : int; last : int) : bool {
    if (px < MIN_BAR_WIDTH) {
        return true
    }
    return ProfileRangeEventCount(uint(first), uint(last)) > uint64(MAX_DRAWN_CALLS)
}

/// Rebuilds the aggregated columns for [first, last]. Phases are the root's direct CPU
/// children: deeper calls nest, and stacking nested calls would count the same time twice.
def private RefreshAggregate(first : int; last : int; columns : int) {
    let span = last - first + 1
    if (span < 1) {
        return
    }
    // The aggregate is drawn before the scope list is built, so it cannot rely on row order.
    EnsureRowOrder()
    agg_first = first
    agg_last = last
    agg_columns = columns

    agg_phases.clear()
    var gpu_scopes : array<uint>
    for (scope in row_order) {
        if (int(ProfileScopeKind(scope)) == 1) {
            gpu_scopes |> push(scope)
        } elif (int(ProfileScopeDepth(scope)) == 1) {
            agg_phases |> push(scope)
        }
    }
    let phases = length(agg_phases)
    agg_ms |> resize(columns * max(1, phases))
    agg_dt |> resize(columns)
    agg_gpu |> resize(columns)
    agg_dt_max = 0.0f
    agg_gpu_max = 0.0f
    for (i in range(0, length(agg_ms))) {
        agg_ms[i] = 0.0f
    }

    for (c in range(0, columns)) {
        let lo_index = first + int(float(span) * float(c) / float(columns))
        let hi_index = first + int(float(span) * float(c + 1) / float(columns)) - 1
        let lo = uint(clamp(lo_index, first, last))
        let hi = uint(clamp(max(lo_index, hi_index), first, last))
        let dt = ProfileRangeFrameMsMax(lo, hi)
        agg_dt[c] = dt
        agg_dt_max = max(agg_dt_max, dt)
        for (p in range(0, phases)) {
            agg_ms[c * phases + p] = ProfileRangeScopeMs(agg_phases[p], lo, hi)
        }
        var gpu = 0.0f
        for (scope in gpu_scopes) {
            gpu += ProfileRangeScopeMs(scope, lo, hi)
        }
        agg_gpu[c] = gpu
        agg_gpu_max = max(agg_gpu_max, gpu)
    }
}

def private DrawTimelineAggregate(focus : int; first_frame : int; last_frame : int; rmin : float2; rmax : float2;
                                  cpu_top : float; gpu_top : float; px : float; width : float) {
    let columns = max(1, int(width / AGG_COLUMN_PX))
    agg_clock += GetIO().DeltaTime
    // Refreshing on every displayed frame would rebuild the summary faster than it can
    // change: while the camera follows the live edge the window moves by one frame per frame,
    // a fraction of a percent of its width. The summary is rebuilt on the throttle, on a
    // zoom (column count changes) and on a jump the cached window no longer covers.
    let span_frames = max(1, last_frame - first_frame)
    let shift = abs(first_frame - agg_first)
    let moved = shift * 16 > span_frames
    let expired = agg_clock - agg_stamp > AGG_REFRESH_SEC
    let stale = agg_first < 0 || agg_columns != columns || moved || expired
    if (stale) {
        RefreshAggregate(first_frame, last_frame, columns)
        agg_stamp = agg_clock
    }

    var dl = GetWindowDrawList()
    let band = float(cpu_lanes) * LANE_HEIGHT
    let dt_ref = max(agg_dt_max, 0.0001f)
    let phases = length(agg_phases)
    for (c in range(0, agg_columns)) {
        let x0 = rmin.x + float(c) * AGG_COLUMN_PX
        let x1 = x0 + AGG_COLUMN_PX - 1.0f
        if (x1 < rmin.x || x0 > rmax.x) {
            continue
        }
        // Pale bar: what the frame cost against the tallest column in the window.
        let dt_height = band * agg_dt[c] / dt_ref
        *dl |> AddRectFilled(float2(x0, cpu_top + band - dt_height), float2(x1, cpu_top + band), COL_BAR, 0.0f,
                             ImDrawFlags.None)
        // Stacked phases from the bottom up. A column never grows past the band: the sum of
        // the phases can exceed the frame (a gap in the names, not a lie about the frame).
        var used = 0.0f
        for (p in range(0, phases)) {
            let ms = agg_ms[c * phases + p]
            if (ms <= 0.0f) {
                continue
            }
            let y1 = cpu_top + band - used
            if (y1 <= cpu_top) {
                break
            }
            let y0 = max(cpu_top, y1 - band * ms / dt_ref)
            used += y1 - y0
            *dl |> AddRectFilled(float2(x0, y0), float2(x1, y1), SeriesColor(agg_phases[p]), 0.0f, ImDrawFlags.None)
        }
    }

    if (gpu_lanes > 0) {
        let gpu_band = float(gpu_lanes) * LANE_HEIGHT
        let gpu_ref = max(agg_gpu_max, 0.0001f)
        let divider_y = gpu_top - TIMELINE_BAND_GAP + 6.0f
        *dl |> AddLine(float2(rmin.x, divider_y), float2(rmax.x, divider_y), COL_GPU_DIVIDER, 1.0f)
        *dl |> AddText(float2(rmin.x + 8.0f, divider_y + 2.0f), COL_GPU_BORDER, "GPU")
        for (c in range(0, agg_columns)) {
            let x0 = rmin.x + float(c) * AGG_COLUMN_PX
            let x1 = x0 + AGG_COLUMN_PX - 1.0f
            if (x1 < rmin.x || x0 > rmax.x || agg_gpu[c] <= 0.0f) {
                continue
            }
            let height = gpu_band * agg_gpu[c] / gpu_ref
            *dl |> AddRectFilled(float2(x0, gpu_top + gpu_band - height), float2(x1, gpu_top + gpu_band),
                                 COL_GPU_DIVIDER, 0.0f, ImDrawFlags.None)
        }
    }

    // Pinned frame: the same hairline as the detailed view, so freezing one frame reads the
    // same in both views.
    if (focus >= first_frame && focus <= last_frame) {
        let fx = FrameX(focus, rmin.x, px)
        *dl |> AddLine(float2(fx, rmin.y), float2(fx, rmax.y), COL_FOCUS, 2.0f)
    }

    let frames = int(ProfileFrameCount())
    let avg = ProfileRangeFrameMsAvg(uint(first_frame), uint(last_frame))
    let mode = follow ? "live" : "frozen"
    var header = "frames {first_frame}..{last_frame} / {frames}   aggregated {last_frame - first_frame + 1} frames"
    header += "   avg {avg:5.2f} ms   max {agg_dt_max:5.2f} ms   {ZoomLabel(px)}   {mode}"
    *dl |> AddText(rmin + float2(8.0f, 4.0f), COL_TEXT_DIM, header)

    // Legend of the stacked phases, left to right, only the ones the window actually shows.
    var legend_x = rmin.x + 8.0f
    let legend_y = rmin.y + 19.0f
    for (p in range(0, min(phases, 8))) {
        let name = ScopeName(agg_phases[p])
        let name_w = ScopeNameWidth(agg_phases[p])
        if (legend_x + name_w + 16.0f > rmax.x) {
            break
        }
        *dl |> AddRectFilled(float2(legend_x, legend_y + 3.0f), float2(legend_x + 8.0f, legend_y + 11.0f),
                             SeriesColor(agg_phases[p]), 0.0f, ImDrawFlags.None)
        *dl |> AddText(float2(legend_x + 12.0f, legend_y), COL_TEXT, name)
        legend_x += name_w + 24.0f
    }
}

/// Where the left edge of the window sits on the rail, 0 (first frame) to 1 (last frame).
def private RailPos(frames : int; visible : float; travel : float) : float {
    let max_left = max(float(frames) - visible, 0.0f)
    if (max_left <= 0.0f || travel <= 0.0f) {
        return 0.0f
    }
    let left = float(cam_first) + cam_frac
    return clamp(left / max_left, 0.0f, 1.0f)
}

/// The whole capture on one rail, right under the title bar: the thumb is the window the
/// timeline shows. It is the fast way to the first or the last frame, and reaching the right end
/// re-attaches the camera to the live edge.
def private DrawTimelineSlider(frames : int; span : float) {
    let width = max(80.0f, GetContentRegionAvail().x)
    InvisibleButton("##profiler_slider", ImVec2(width, SLIDER_HEIGHT))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    if (frames <= 0) {
        DrawRail(rmin, rmax, rmin.x, max(SLIDER_THUMB_MIN, width), false)
        return
    }

    let visible = clamp(span, 1.0f, float(frames))
    let thumb_w = max(SLIDER_THUMB_MIN, width * visible / float(frames))
    let travel = max(1.0f, width - thumb_w)

    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    let mouse = GetMousePos()
    if (hovered && IsMouseClicked(ImGuiMouseButton.Left, false)) {
        // Grab the thumb where it was pressed. A press on the empty rail centres the thumb under
        // the cursor first, so clicking and dragging are one gesture.
        slider_grab = mouse.x - (rmin.x + RailPos(frames, visible, travel) * travel)
        if (slider_grab < 0.0f || slider_grab > thumb_w) {
            slider_grab = thumb_w * 0.5f
        }
        slider_drag = true
    }
    let max_left = max(float(frames) - visible, 0.0f)
    if (slider_drag) {
        if (IsMouseDown(ImGuiMouseButton.Left)) {
            // Nothing to drag when the whole capture fits: moving the thumb would only decide
            // the camera mode, which is not what a drag on a full rail means.
            if (max_left > 0.0f) {
                let t = clamp((mouse.x - slider_grab - rmin.x) / travel, 0.0f, 1.0f)
                let new_left = t * max_left
                cam_first = int(floor(new_left))
                cam_frac = new_left - float(cam_first)
                // The right end is the live edge, not a frozen copy of it.
                follow = t >= 1.0f
                PROFILE_FOLLOW.value = follow
                ClampCamera(frames, span)
            }
        } else {
            slider_drag = false
        }
    }

    let thumb_x = rmin.x + RailPos(frames, visible, travel) * travel
    DrawRail(rmin, rmax, thumb_x, thumb_w, hovered || slider_drag)
}

def private DrawTimeline(focus : int) {
    EnsureScopeNames()
    let width = max(120.0f, GetContentRegionAvail().x)
    view_width = width
    let band_gap = gpu_lanes > 0 ? TIMELINE_BAND_GAP : 0.0f
    let height = TIMELINE_TOP + float(cpu_lanes) * LANE_HEIGHT + band_gap + float(gpu_lanes) * LANE_HEIGHT + 6.0f
    InvisibleButton("##profiler_timeline", ImVec2(width, height))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    var dl = GetWindowDrawList()

    *dl |> AddRectFilled(rmin, rmax, COL_BG, 0.0f, ImDrawFlags.None)

    let frames = int(ProfileFrameCount())
    if (frames <= 0) {
        *dl |> AddText(rmin + float2(8.0f, 6.0f), COL_TEXT_DIM, "no frames recorded yet")
        return
    }

    var span = ViewSpan(frames, width)
    if (follow) {
        FollowCamera(frames, span)
    }
    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    let mouse = GetMousePos()
    let cpu_top = rmin.y + TIMELINE_TOP
    let gpu_top = cpu_top + float(cpu_lanes) * LANE_HEIGHT + band_gap
    let px_in = width / span
    // The frame under the cursor, in camera-relative terms: the same sum done against the
    // absolute frame number would lose the sub-frame part at a long capture.
    let mouse_frame = clamp(cam_first + int(floor(cam_frac + (mouse.x - rmin.x) / px_in)), 0, frames - 1)

    // Ctrl+wheel zooms at the cursor: the call under the mouse stays under the mouse, which is
    // the only way to open up a call that is a hairline at frame scale. A plain wheel is left to
    // ImGui, so scrolling the panel can never change the zoom by accident.
    let wheel = GetIO().MouseWheel
    if (hovered && wheel != 0.0f && GetIO().KeyCtrl) {
        ZoomAt(pow(1.3f, wheel), mouse.x - rmin.x, frames, width)
        span = ViewSpan(frames, width)
    }

    // A click on a bar selects that call; a click on empty space selects only the frame. A
    // double click also zooms the picked call, so one gesture answers "what is this thing".
    if (hovered && IsMouseClicked(ImGuiMouseButton.Left, false)) {
        let hit = PickCall(mouse_frame, mouse, rmin.x, px_in, cpu_top, gpu_top)
        focus_frame = mouse_frame
        selected_event = hit
        FreezeCamera()
        if (hit >= 0 && IsMouseDoubleClicked(ImGuiMouseButton.Left)) {
            ZoomToCall(mouse_frame, hit, frames, width)
        }
    }

    // Dragging pans, and detaches the camera: the user is looking at a piece of the past.
    if (IsItemActive()) {
        let delta = GetIO().MouseDelta.x
        if (abs(delta) > 0.0f) {
            cam_frac -= delta / (width / span)
            FreezeCamera()
            ClampCamera(frames, span)
        }
    }

    // The camera as it stands after the input; a double click can have changed it mid-frame.
    span = ViewSpan(frames, width)
    let px = width / span
    let first_frame = max(0, min(frames - 1, cam_first))
    let last_frame = max(first_frame, min(frames - 1, cam_first + int(ceil(cam_frac + span))))
    let hover_frame = clamp(cam_first + int(floor(cam_frac + (mouse.x - rmin.x) / px)), 0, frames - 1)
    var hover_event = -1
    if (hovered) {
        hover_event = PickCall(hover_frame, mouse, rmin.x, px, cpu_top, gpu_top)
    }

    // Right click on a bar: the menu of that call (add it to the plot, zoom to it). The popup
    // outlives the hover, so it reads the stored call instead of the one under the mouse.
    if (hovered && hover_event >= 0 && IsMouseClicked(ImGuiMouseButton.Right, false)) {
        menu_scope = ProfileEventScope(uint(hover_frame), uint(hover_event))
        menu_frame = hover_frame
        menu_event = hover_event
        OpenPopup("profiler_call_menu")
    }

    PushClipRect(rmin, rmax, true)

    // A window of thousands of frames is drawn as a summary: the per-frame column work below
    // is linear in the number of visible frames, which is exactly what must not happen when
    // the whole capture is on screen.
    if (IsAggregateView(px, first_frame, last_frame)) {
        DrawTimelineAggregate(focus, first_frame, last_frame, rmin, rmax, cpu_top, gpu_top, px, width)
        PopClipRect()
        DrawPickedCallPopup("profiler_call_menu", frames, width)
        return
    }

    // Column background and the frame index above it: without them a column that the window
    // cuts in half reads as a broken bar instead of a frame that continues off screen.
    let lanes_bottom = cpu_top + float(cpu_lanes) * LANE_HEIGHT + band_gap + float(gpu_lanes) * LANE_HEIGHT
    for (f in range(first_frame, last_frame + 1)) {
        let x = FrameX(f, rmin.x, px)
        let next_x = x + px
        if (next_x < rmin.x || x > rmax.x) {
            continue
        }
        if ((f % 2) != 0) {
            *dl |> AddRectFilled(float2(max(x, rmin.x), rmin.y + 17.0f), float2(min(next_x, rmax.x), lanes_bottom),
                                 COL_COLUMN_TINT, 0.0f, ImDrawFlags.None)
        }
        if (px >= 60.0f && x >= rmin.x - 1.0f) {
            *dl |> AddText(float2(x + 4.0f, rmin.y + 19.0f), COL_TEXT_DIM, "{f}")
        }
    }

    for (f in range(first_frame, last_frame + 1)) {
        let x = FrameX(f, rmin.x, px)
        if (x < rmin.x - 1.0f || x > rmax.x + 1.0f) {
            continue
        }
        *dl |> AddLine(float2(x, rmin.y), float2(x, rmax.y), COL_FRAME_LINE, 1.0f)
    }

    // GPU band sits below a divider and keeps its own violet palette: the two kinds of time
    // must never be confused for one another.
    if (gpu_lanes > 0) {
        let divider_y = gpu_top - band_gap + 6.0f
        *dl |> AddLine(float2(rmin.x, divider_y), float2(rmax.x, divider_y), COL_GPU_DIVIDER, 1.0f)
        *dl |> AddText(float2(rmin.x + 8.0f, divider_y + 2.0f), COL_GPU_BORDER, "GPU")
    }

    // One label slot per lane: a name is printed only when it does not run into the previous
    // one, so the timeline stays readable at any zoom instead of turning into a text pile.
    let lane_total = cpu_lanes + gpu_lanes
    if (length(label_end) != lane_total) {
        label_end |> resize(lane_total)
    }
    for (i in range(0, lane_total)) {
        label_end[i] = -1.0e9f
    }

    for (f in range(first_frame, last_frame + 1)) {
        let dt = max(ProfileFrameMs(uint(f)), 0.001f)
        for (e in range(0, int(ProfileFrameEventCount(uint(f))))) {
            let scope = ProfileEventScope(uint(f), uint(e))
            let gpu = ProfileEventKind(uint(f), uint(e)) == 1
            let lane = gpu ? GpuLane(scope) : int(ProfileEventDepth(uint(f), uint(e)))
            let lane_y = LaneY(gpu, lane, cpu_top, gpu_top)
            let duration = ProfileEventDuration(uint(f), uint(e))
            let (x1, x2) = BarSpan(f, px, rmin.x, ProfileEventStart(uint(f), uint(e)), duration, dt)
            if (x2 < rmin.x - 4.0f || x1 > rmax.x + 4.0f) {
                // Off screen: this is what keeps a deep zoom from feeding the draw list
                // coordinates in the millions.
                continue
            }
            let lane_slot = min(lane_total - 1, gpu ? cpu_lanes + lane : lane)
            let color = gpu ? GpuColor(scope) : SeriesColor(scope)
            *dl |> AddRectFilled(float2(x1, lane_y), float2(x2, lane_y + BAR_HEIGHT), color, 2.0f, ImDrawFlags.None)
            if (gpu) {
                *dl |> AddRect(float2(x1, lane_y), float2(x2, lane_y + BAR_HEIGHT), COL_GPU_BORDER, 2.0f,
                               ImDrawFlags.None, 1.0f)
            }

            // The name goes inside the bar as soon as it fits; a bar too narrow for it gets
            // the name to the right, but only when that space is free.
            let name = ScopeName(scope)
            let name_w = ScopeNameWidth(scope)
            if (x2 - x1 >= name_w + 8.0f) {
                let clip_lo = max(x1, rmin.x) + 2.0f
                let clip_hi = min(x2, rmax.x) - 2.0f
                PushClipRect(float2(clip_lo, lane_y), float2(clip_hi, lane_y + BAR_HEIGHT), true)
                *dl |> AddText(float2(clip_lo + 2.0f, lane_y + 2.0f), COL_BAR_TEXT, name)
                PopClipRect()
                label_end[lane_slot] = max(label_end[lane_slot], x2)
            } elif (px >= LABEL_PX_PER_FRAME && x1 > label_end[lane_slot]) {
                *dl |> AddText(float2(x2 + 6.0f, lane_y + 2.0f), COL_TEXT, name)
                label_end[lane_slot] = x2 + 6.0f + name_w
            }
        }
    }

    // What a click would pick, drawn before the click lands: the highlight and the pick come
    // from one rect, so they cannot disagree about which call is under the cursor.
    if (hover_event >= 0 && !(hover_frame == focus && hover_event == selected_event)) {
        DrawCallOutline(hover_frame, hover_event, rmin.x, px, cpu_top, gpu_top, COL_HOVER_OUTLINE, 1.0f)
    }
    if (selected_event >= 0 && focus >= first_frame && focus <= last_frame &&
        selected_event < int(ProfileFrameEventCount(uint(focus)))) {
        DrawCallOutline(focus, selected_event, rmin.x, px, cpu_top, gpu_top, COL_OUTLINE, 2.0f)
    }

    // Pinned frame: a hairline at the frame's left edge, so the bars behind it stay readable.
    if (focus >= first_frame && focus <= last_frame) {
        let fx = FrameX(focus, rmin.x, px)
        *dl |> AddLine(float2(fx, rmin.y), float2(fx, rmax.y), COL_FOCUS, 2.0f)
    }

    let mode = follow ? "live" : "frozen"
    var header = "frames {first_frame}..{last_frame} / {frames}   {ZoomLabel(px)}   cpu 0..{cpu_lanes - 1}   {mode}"
    if (gpu_lanes > 0) {
        header = header + "   gpu lanes below"
    }
    *dl |> AddText(rmin + float2(8.0f, 4.0f), COL_TEXT_DIM, header)

    PopClipRect()
    DrawPickedCallPopup("profiler_call_menu", frames, width)
}

/// The plot camera: whole frames, kept inside the capture. The plot keeps its own window
/// instead of following the timeline, because zooming into a call on the timeline would leave
/// the curve with two points.
def private ClampPlotWindow(frames : int) {
    if (frames <= 0) {
        return
    }
    let least = min(MIN_PLOT_FRAMES, frames)
    plot_count = clamp(plot_count, least, frames)
    plot_first = clamp(plot_first, 0, frames - plot_count)
}

/// Zoom the plot's window by `factor` (>1 zooms in), keeping the frame under `anchor` - the
/// fraction of the width from the left edge - where it is.
def private ZoomPlot(factor : float; anchor : float; frames : int) {
    if (frames <= 0 || plot_count <= 0) {
        return
    }
    let anchor_frame = float(plot_first) + anchor * float(plot_count)
    plot_count = clamp(int(float(plot_count) / factor), min(MIN_PLOT_FRAMES, frames), frames)
    plot_first = int(anchor_frame - anchor * float(plot_count))
    ClampPlotWindow(frames)
}

/// One rail for both cameras: the track, the thumb and the hover highlight. The callers own the
/// mapping and the dragging, this only paints.
def private DrawRail(rmin : float2; rmax : float2; thumb_x : float; thumb_w : float; hot : bool) {
    var dl = GetWindowDrawList()
    let track_y = (rmin.y + rmax.y) * 0.5f
    *dl |> AddRectFilled(float2(rmin.x, track_y - 2.0f), float2(rmax.x, track_y + 2.0f), COL_FRAME_LINE, 2.0f,
                         ImDrawFlags.None)
    let color = hot ? COL_OUTLINE : COL_TEXT_DIM
    *dl |> AddRectFilled(float2(thumb_x, track_y - 6.0f), float2(thumb_x + thumb_w, track_y + 6.0f), color, 3.0f,
                         ImDrawFlags.None)
}

/// The plot's rail: the same control as the panel's, over the plot's own window. Reaching the
/// right end re-attaches the plot to the live edge.
def private DrawPlotSlider(frames : int; count : int) {
    let width = max(80.0f, GetContentRegionAvail().x)
    InvisibleButton("##profiler_plot_slider", ImVec2(width, SLIDER_HEIGHT))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    if (frames <= 0) {
        return
    }
    let visible = float(clamp(count, 1, frames))
    let thumb_w = max(SLIDER_THUMB_MIN, width * visible / float(frames))
    let travel = max(1.0f, width - thumb_w)
    let max_left = max(float(frames) - visible, 0.0f)
    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    let mouse = GetMousePos()
    let pos = max_left > 0.0f ? clamp(float(plot_first) / max_left, 0.0f, 1.0f) : 0.0f
    if (hovered && IsMouseClicked(ImGuiMouseButton.Left, false)) {
        plot_slider_grab = mouse.x - (rmin.x + pos * travel)
        if (plot_slider_grab < 0.0f || plot_slider_grab > thumb_w) {
            plot_slider_grab = thumb_w * 0.5f
        }
        plot_slider_drag = true
    }
    if (plot_slider_drag) {
        if (IsMouseDown(ImGuiMouseButton.Left)) {
            if (max_left > 0.0f) {
                let t = clamp((mouse.x - plot_slider_grab - rmin.x) / travel, 0.0f, 1.0f)
                plot_first = int(t * max_left)
                plot_follow = t >= 1.0f
                ClampPlotWindow(frames)
            }
        } else {
            plot_slider_drag = false
        }
    }
    let thumb_x = rmin.x + (max_left > 0.0f ? clamp(float(plot_first) / max_left, 0.0f, 1.0f) : 0.0f) * travel
    DrawRail(rmin, rmax, thumb_x, thumb_w, hovered || plot_slider_drag)
}

/// The plot of the plot's own window, filling the window it is drawn in.
///
/// It keeps history on its own camera: the series come from the profiler's per-frame totals, so
/// the curve covers whatever range the plot was left at, not the range the timeline happens to
/// show. One sample per frame would cost one history read per frame per series, so past
/// PLOT_SAMPLES frames the curve is drawn with a stride.
def private DrawPlot(frames : int) {
    let width = max(120.0f, GetContentRegionAvail().x)
    let height = max(PLOT_MIN_HEIGHT, GetContentRegionAvail().y)
    InvisibleButton("##profiler_plot", ImVec2(width, height))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    var dl = GetWindowDrawList()

    *dl |> AddRectFilled(rmin, rmax, COL_BG, 0.0f, ImDrawFlags.None)
    if (frames <= 0) {
        return
    }
    let plot_w = max(1.0f, rmax.x - rmin.x)

    // Camera first, with the same gestures as the timeline: Ctrl+wheel zooms at the cursor, a
    // drag pans, a double click fits the whole capture.
    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    let mouse = GetMousePos()
    let wheel = GetIO().MouseWheel
    if (hovered && wheel != 0.0f && GetIO().KeyCtrl) {
        ZoomPlot(pow(1.3f, wheel), clamp((mouse.x - rmin.x) / plot_w, 0.0f, 1.0f), frames)
    }
    if (hovered && IsMouseDoubleClicked(ImGuiMouseButton.Left)) {
        plot_count = frames
        plot_first = 0
        plot_follow = true
    }
    if (IsItemActive()) {
        let delta = GetIO().MouseDelta.x
        if (abs(delta) > 0.0f) {
            plot_first -= int(delta * float(max(plot_count, 1)) / plot_w)
            plot_follow = false
        }
    }
    if (plot_follow) {
        plot_first = max(0, frames - min(plot_count, frames))
    }
    ClampPlotWindow(frames)
    let count = max(1, min(plot_count, frames))
    let first = plot_first
    let last = first + count
    let step = max(1, int(ceil(float(count) / float(PLOT_SAMPLES))))

    // The reference curve is the frame time, so the scale has to cover it: a spike that leaves
    // the top of the plot would look like a bug in the series.
    var y_max = plot_y_max
    if (plot_auto_scale) {
        y_max = 0.0f
        var f = first
        while (f < last) {
            y_max = max(y_max, ProfileFrameMs(uint(f)))
            for (scope in plot_series) {
                y_max = max(y_max, ProfileScopeHistoryAt(scope, uint(f)))
            }
            f += step
        }
        y_max = max(y_max * 1.15f, 1.0f)
    }
    let y_scale = max(y_max, 0.001f)
    let plot_span = float(count)
    let plot_h = rmax.y - rmin.y

    for (i in range(0, 5)) {
        let ty = rmin.y + plot_h * float(i) / 4.0f
        *dl |> AddLine(float2(rmin.x, ty), float2(rmax.x, ty), COL_GRID, 1.0f)
        let value = y_scale * (1.0f - float(i) / 4.0f)
        *dl |> AddText(float2(rmin.x + 4.0f, ty + 1.0f), COL_TEXT_DIM, "{value:.1f}")
    }

    var f = first
    var prev_x = rmin.x
    var prev_y = rmin.y + plot_h
    while (f < last) {
        let x = rmin.x + float(f - first) / plot_span * plot_w
        let y = rmin.y + plot_h * (1.0f - clamp(ProfileFrameMs(uint(f)) / y_scale, 0.0f, 1.0f))
        if (f > first) {
            *dl |> AddLine(float2(prev_x, prev_y), float2(x, y), COL_FRAME_TIME, 1.0f)
        }
        prev_x = x
        prev_y = y
        f += step
    }

    for (scope in plot_series) {
        let color = SeriesColor(scope)
        var line_x = rmin.x
        var line_y = rmin.y + plot_h
        var sf = first
        while (sf < last) {
            let x = rmin.x + float(sf - first) / plot_span * plot_w
            let value = clamp(ProfileScopeHistoryAt(scope, uint(sf)) / y_scale, 0.0f, 1.0f)
            let y = rmin.y + plot_h * (1.0f - value)
            if (sf > first) {
                *dl |> AddLine(float2(line_x, line_y), float2(x, y), color, 1.5f)
            }
            line_x = x
            line_y = y
            sf += step
        }
    }

    // Legend down the right edge: a series list that grows with the plot, not a fixed box.
    var legend_y = rmin.y + 4.0f
    for (scope in plot_series) {
        let name_w = ScopeNameWidth(scope)
        let lx = max(rmin.x + 40.0f, rmax.x - 22.0f - name_w)
        *dl |> AddRectFilled(float2(lx, legend_y + 2.0f), float2(lx + 10.0f, legend_y + 10.0f), SeriesColor(scope),
                             0.0f, ImDrawFlags.None)
        *dl |> AddText(float2(lx + 14.0f, legend_y), COL_TEXT, ScopeName(scope))
        legend_y += 13.0f
    }

    // A sampled curve hides the frames between samples, so say so instead of pretending the
    // curve is the whole truth.
    if (step > 1) {
        let note = "1 sample in {step} frames"
        *dl |> AddText(float2(rmax.x - 8.0f - CalcTextSize(note).x, rmax.y - 15.0f), COL_TEXT_DIM, note)
    }
}

/// The plot is its own window with its own window over the capture: inside the panel it was a
/// hundred pixels tall and the curves ran through the legend, and following the timeline meant a
/// curve of two points as soon as the timeline was zoomed into a call.
[profile]
def DrawPlotWindow() {
    if (!ProfileIsEnabled()) {
        return
    }
    // Closed at start: an empty plot window on every launch is noise. After that the state lives
    // in the window widget, which survives a script reload.
    if (!plot_window_placed) {
        plot_window_placed = true
        if (empty(plot_series)) {
            PROFILER_PLOT_WIN.open = false
        }
    }
    SetNextWindowSize(ImVec2(760.0f, 420.0f), ImGuiCond.FirstUseEver)
    // No scrollbar: the plot fills the rest of the window, so a bar would only cover the curve.
    EditorWindows::BeforeWindow(PROFILER_PLOT_WIN, "Plot")
    window(PROFILER_PLOT_WIN, (text = "Plot", closable = true, flags = ImGuiWindowFlags.NoScrollbar | ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Plot")
        // No `return` in here: leaving the block early would skip the container's End() and
        // unbalance the window stack.
        let frames = int(ProfileFrameCount())
        if (frames <= 0) {
            text(PROFILER_PLOT_EMPTY, (text = "no frames recorded yet"))
        } else {
            if (plot_count <= 0) {
                // Opened for the first time: the live edge and a readable width, not the whole
                // capture squeezed into one column per twenty frames. Double click fits it all.
                plot_count = min(frames, DEFAULT_PLOT_FRAMES)
                plot_first = max(0, frames - plot_count)
                plot_follow = true
            }
            ClampPlotWindow(frames)
            if (plot_follow) {
                plot_first = max(0, frames - min(plot_count, frames))
            }
            let count = max(1, min(plot_count, frames))
            var header = "frames {plot_first}..{plot_first + count - 1} of {frames}   {count} wide"
            if (plot_follow) {
                header += "   live"
            }
            text(PROFILER_PLOT_HEADER, (text = header))
            text(PROFILER_PLOT_SPAN_LABEL, (text = "window"))
            same_line(PROFILER_PLOT_SPAN_ROW)
            DrawPlotSlider(frames, count)

            if (checkbox(PROFILE_AUTOSCALE, "Auto scale")) {
                plot_auto_scale = PROFILE_AUTOSCALE.value
            }
            same_line(PROFILER_PLOT_ROW_1)
            if (!plot_auto_scale) {
                // Manual scale: the only way to compare two runs without the axis breathing.
                if (slider_float(PROFILE_PLOT_YMAX, (text = "Y max", bounds = (0.1f, 500.0f), format = "%.2f"))) {
                    plot_y_max = PROFILE_PLOT_YMAX.value
                }
                same_line(PROFILER_PLOT_ROW_2)
            }
            if (button(PROFILE_PLOT_ZOOM_OUT, (text = "-"))) {
                ZoomPlot(1.0f / 1.5f, 0.5f, frames)
            }
            same_line(PROFILER_PLOT_ROW_3)
            if (button(PROFILE_PLOT_ZOOM_IN, (text = "+"))) {
                ZoomPlot(1.5f, 0.5f, frames)
            }
            same_line(PROFILER_PLOT_ROW_4)
            if (button(PROFILE_PLOT_FIT, (text = "Fit"))) {
                // The whole capture, the same gesture as a double click in the plot itself.
                plot_count = frames
                plot_first = 0
                plot_follow = true
            }

            if (!empty(plot_series)) {
                // The plot owns the rest of the window, however the user sized it.
                DrawPlot(frames)
            } else {
                text(PROFILER_PLOT_EMPTY, (text = "pick a function in the timeline, the call tree or Scopes"))
            }
        }
    }
}

/// Details of the selected call: the call itself plus what the function costs over history.
def private DrawSelectionDetails(frame : int) {
    separator(PROFILER_SEP_SELECTION)
    let count = int(ProfileFrameEventCount(uint(frame)))
    if (selected_event < 0 || selected_event >= count) {
        // Without a call the block still says which frame is pinned, otherwise a click on
        // empty canvas looks like nothing happened.
        let frame_ms = max(ProfileFrameMs(uint(frame)), 0.001f)
        text(PROFILER_SEL_TITLE, (text = "frame {frame}   {frame_ms:7.3f} ms   {count} calls"))
        text(PROFILER_SEL_HINT, (text = "no call selected: click a bar on the timeline or a row in the tree"))
        return
    }
    let event = selected_event
    let scope = ProfileEventScope(uint(frame), uint(event))
    let gpu = ProfileEventKind(uint(frame), uint(event)) == 1
    let start = ProfileEventStart(uint(frame), uint(event))
    let duration = ProfileEventDuration(uint(frame), uint(event))
    let frame_ms = max(ProfileFrameMs(uint(frame)), 0.001f)
    let share = duration / frame_ms * 100.0f

    var calls_here = 0
    for (e in range(0, count)) {
        if (ProfileEventScope(uint(frame), uint(e)) == scope) {
            calls_here += 1
        }
    }

    let total_calls = ProfileScopeTotalCalls(scope)
    let total_ms = ProfileScopeTotalMs(scope)
    let min_ms = ProfileScopeMinMs(scope)
    let max_ms = ProfileScopeMaxMs(scope)
    let avg_ms = float(total_calls) > 0.0f ? total_ms / float(total_calls) : 0.0f
    // uint64 interpolates as hex, so the call count goes through int64 to read as a number.
    let calls_shown = int64(total_calls)

    var title = ProfileScopeName(scope)
    if (gpu) {
        title = title + "   (GPU pass)"
    }
    text(PROFILER_SEL_TITLE, (text = title))
    let call_line = "frame {frame}   start {start:7.3f} ms   duration {duration:7.3f} ms   {share:5.1f}% of frame"
    text(PROFILER_SEL_CALL, (text = call_line))
    let frame_line = "this frame: {calls_here} calls"
    text(PROFILER_SEL_FRAME, (text = frame_line))
    let history_line = "history: {calls_shown} calls   {total_ms:9.2f} ms total   avg {avg_ms:6.3f}   min {min_ms:6.3f}   max {max_ms:6.3f} ms"
    text(PROFILER_SEL_HISTORY, (text = history_line))
    text(PROFILER_SEL_PATH, (text = EventPath(frame, event)))
}

/// One row per call of the pinned frame: children below their parents, indented by depth,
/// with a bar sized by the share of the frame the call took.
def private DrawFrameTree(frame : int) {
    EnsureTree(frame)
    let count = length(tree_rows)
    let frame_ms = max(ProfileFrameMs(uint(frame)), 0.001f)
    let header = "frame {frame}   {frame_ms:7.2f} ms   {count} calls   click a frame to pin and freeze"
    text(PROFILER_TREE_HEADER, (text = header))
    if (count <= 0) {
        text(PROFILER_TREE_EMPTY, (text = "no calls recorded in this frame"))
        return
    }

    let width = max(120.0f, GetContentRegionAvail().x)
    InvisibleButton("##profiler_tree", ImVec2(width, float(count) * TREE_ROW_HEIGHT + 2.0f))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    var dl = GetWindowDrawList()

    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    var hover_row = -1
    if (hovered) {
        hover_row = int((GetMousePos().y - rmin.y) / TREE_ROW_HEIGHT)
        if (hover_row < 0 || hover_row >= count) {
            hover_row = -1
        }
    }
    if (hover_row >= 0 && IsMouseClicked(ImGuiMouseButton.Left, false)) {
        // Selecting a call pins its frame and freezes the camera: otherwise the tree would
        // keep following the live edge and the selection would point into another frame.
        focus_frame = frame
        selected_event = int(tree_rows[hover_row])
        FreezeCamera()
    }
    if (hover_row >= 0 && IsMouseClicked(ImGuiMouseButton.Right, false)) {
        let event = int(tree_rows[hover_row])
        menu_scope = ProfileEventScope(uint(frame), uint(event))
        menu_frame = frame
        menu_event = event
        OpenPopup("profiler_tree_menu")
    }

    let bar_width = max(1.0f, rmax.x - rmin.x - 24.0f)

    PushClipRect(rmin, rmax, true)
    for (i in range(0, count)) {
        let event = int(tree_rows[i])
        let scope = ProfileEventScope(uint(frame), uint(event))
        let depth = min(int(ProfileEventDepth(uint(frame), uint(event))), MAX_TREE_DEPTH)
        let start = ProfileEventStart(uint(frame), uint(event))
        let duration = ProfileEventDuration(uint(frame), uint(event))
        let y = rmin.y + float(i) * TREE_ROW_HEIGHT
        let x = rmin.x + 8.0f + float(depth) * TREE_INDENT

        if (i == hover_row) {
            *dl |> AddRectFilled(float2(rmin.x, y), float2(rmax.x, y + TREE_ROW_HEIGHT), COL_HOVER, 0.0f,
                                 ImDrawFlags.None)
        }
        if (event == selected_event) {
            *dl |> AddRectFilled(float2(rmin.x, y), float2(rmax.x, y + TREE_ROW_HEIGHT), COL_SELECTED, 0.0f,
                                 ImDrawFlags.None)
        }

        let bar = clamp(duration / frame_ms, 0.0f, 1.0f) * bar_width
        *dl |> AddRectFilled(float2(x, y + 4.0f), float2(x + max(bar, 1.0f), y + TREE_ROW_HEIGHT - 4.0f), COL_BAR,
                             1.0f, ImDrawFlags.None)
        *dl |> AddRectFilled(float2(x - 5.0f, y + 4.0f), float2(x - 2.0f, y + TREE_ROW_HEIGHT - 4.0f),
                             SeriesColor(scope), 0.0f, ImDrawFlags.None)
        *dl |> AddText(float2(x + 1.0f, y + 1.0f), COL_TEXT, ProfileScopeName(scope))

        // A GPU pass has its own clock base (first timestamp of the frame), so its start is
        // not comparable with the CPU rows: print the kind instead.
        var numbers = "{duration:7.2f} ms  {start:6.2f}"
        if (ProfileEventKind(uint(frame), uint(event)) == 1) {
            numbers = "{duration:7.2f} ms      gpu"
        }
        *dl |> AddText(float2(rmax.x - 8.0f - CalcTextSize(numbers).x, y + 1.0f), COL_TEXT_DIM, numbers)
    }
    PopClipRect()
    DrawPickedCallPopup("profiler_tree_menu", int(ProfileFrameCount()), width)

    if (selected_event >= 0) {
        let path = EventPath(frame, selected_event)
        if (length(path) > 0) {
            let duration = ProfileEventDuration(uint(frame), uint(selected_event))
            let start = ProfileEventStart(uint(frame), uint(selected_event))
            text(PROFILER_EVENT_DETAILS, (text = "{path}   start {start:7.3f} ms   {duration:7.3f} ms"))
        }
    }
}

/// One row of the Scopes window: rank, name, the numbers and a right-click menu.
///
/// The row paints itself instead of stacking three widgets, so the row has one hover surface
/// and one place to right-click. The colour square means exactly one thing: this zone is on the
/// plot, in this colour. Nothing is drawn for the zones that are not plotted.
def private DrawScopeRow(scope : uint) {
    let kind = ProfileScopeKind(scope)
    // uint64/uint32 interpolate as hex, so both go through int to read as a number.
    let calls = int(ProfileScopeTotalCalls(scope))
    let total = ProfileScopeTotalMs(scope)
    let peak = ProfileScopeMaxMs(scope)
    let avg = calls > 0 ? total / float(calls) : 0.0f
    let share = rank_base > 0.0f ? total / rank_base * 100.0f : 0.0f
    let numbers = "{total:9.2f} ms  {share:5.1f}%  avg {avg:6.3f}  max {peak:7.3f}  x{calls}"

    let width = max(120.0f, GetContentRegionAvail().x)
    InvisibleButton("##profiler_scope_{scope}", ImVec2(width, SCOPE_ROW_HEIGHT))
    let rmin = GetItemRectMin()
    let rmax = GetItemRectMax()
    let hovered = IsItemHovered(ImGuiHoveredFlags.None)
    if (hovered && IsMouseClicked(ImGuiMouseButton.Right, false)) {
        OpenPopup("scope_menu_{scope}")
    }

    var dl = GetWindowDrawList()
    if (hovered) {
        *dl |> AddRectFilled(rmin, rmax, COL_HOVER, 0.0f, ImDrawFlags.None)
    }

    let depth = min(int(ProfileScopeDepth(scope)), MAX_TREE_DEPTH)
    let x = rmin.x + 4.0f + float(depth) * SCOPE_INDENT
    if (IsPlotted(scope)) {
        *dl |> AddRectFilled(float2(x, rmin.y + 4.0f), float2(x + SCOPE_SWATCH, rmax.y - 4.0f),
                             SeriesColor(scope), 1.0f, ImDrawFlags.None)
    }
    var name_x = x + SCOPE_SWATCH + 5.0f
    let name_room = rmax.x - 8.0f - CalcTextSize(numbers).x
    PushClipRect(float2(rmin.x, rmin.y), float2(max(name_room, rmin.x + 1.0f), rmax.y), true)
    if (kind == 1) {
        *dl |> AddText(float2(name_x, rmin.y + 1.0f), COL_GPU_BORDER, "GPU ")
        name_x += CalcTextSize("GPU ").x
    }
    *dl |> AddText(float2(name_x, rmin.y + 1.0f), COL_TEXT, ScopeName(scope))
    PopClipRect()
    *dl |> AddText(float2(rmax.x - 8.0f - CalcTextSize(numbers).x, rmin.y + 1.0f), COL_TEXT_DIM, numbers)

    if (BeginPopup("scope_menu_{scope}")) {
        DrawScopeMenuBody(scope, -1, -1, int(ProfileFrameCount()), width)
        EndPopup()
    }
}

/// Every registered zone, ranked by the time it took over the whole capture: the live version of
/// the table `tools/prof-report.sh` prints. The panel only ever shows one frame, so a function
/// that runs once in a thousand frames has nowhere else to appear.
[profile]
def DrawScopesWindow() {
    if (!ProfileIsEnabled()) {
        return
    }
    if (!scopes_window_placed) {
        scopes_window_placed = true
        PROFILER_SCOPES_WIN.open = false
    }
    SetNextWindowSize(ImVec2(560.0f, 420.0f), ImGuiCond.FirstUseEver)
    EditorWindows::BeforeWindow(PROFILER_SCOPES_WIN, "Scopes")
    window(PROFILER_SCOPES_WIN, (text = "Scopes", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Scopes")
        EnsureScopeRank()
        if (empty(scope_rank)) {
            text(PROFILER_SCOPES_EMPTY, (text = "no zones recorded yet"))
        } else {
            var header = "{length(scope_rank)} zones   total = summed call time, children included   "
            header += "share = of the frame root over the whole capture"
            text_wrapped(PROFILER_SCOPES_HEADER, (text = header))
            for (scope in scope_rank) {
                // The row menu can reset the history: the rest of the ranked list then points at
                // zones that no longer exist, and the next frame rebuilds it.
                if (scope_rank_count < 0) {
                    break
                }
                DrawScopeRow(scope)
            }
        }
    }
}

[export, profile]
def DrawProfilerWindow() {
    EnsureInit()
    EditorWindows::BeforeWindow(PROFILER_WIN, "Profiler")
    window(PROFILER_WIN, (text = "Profiler", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Profiler")
        if (!ProfileIsEnabled()) {
            text(PROFILER_DISABLED_TEXT, (text = "Profiling is compiled out: rebuild with TRY_PROFILE_ENABLED=1"))
        } else {
            let frames = int(ProfileFrameCount())
            // The timeline's width, before anything else is laid out: the slider at the top and
            // the timeline below it must agree on how many frames fit.
            view_width = max(120.0f, GetContentRegionAvail().x)
            var span = ViewSpan(frames, view_width)
            if (frames > 0) {
                if (follow) {
                    FollowCamera(frames, span)
                } else {
                    ClampCamera(frames, span)
                }
                // The whole capture on one rail, at the very top: the timeline, the tree and the
                // plot all read the window this slider moves.
                text(PROFILER_SLIDER_LABEL, (text = "timeline"))
                same_line(PROFILER_SLIDER_ROW)
                DrawTimelineSlider(frames, span)
            }
            if (checkbox(PROFILE_RECORD_TOGGLE, "Record")) {
                ProfileSetRecording(PROFILE_RECORD_TOGGLE.value)
                if (!PROFILE_RECORD_TOGGLE.value && ProfileIsCapturing()) {
                    // A capture writes frames out of the history: with Record off there is
                    // nothing to write, so the two switches go off together.
                    ProfileStopCapture()
                    PROFILE_CAPTURE.value = false
                }
            }
            same_line(PROFILER_TOOLBAR_1)
            if (button(PROFILE_RESET_BTN, (text = "Reset"))) {
                ResetAll()
            }
            same_line(PROFILER_TOOLBAR_2)
            if (button(PROFILE_EXPORT_BTN, (text = "Save to logs"))) {
                let path = ProfileExportToLogs()
                if (length(path) == 0) {
                    export_status = "nothing to save: turn Record on first, or logs/ is not writable"
                } else {
                    export_status = "saved " + path
                }
            }
            same_line(PROFILER_TOOLBAR_7)
            if (checkbox(PROFILE_CAPTURE, "Capture")) {
                if (PROFILE_CAPTURE.value) {
                    // 64 MB of frames is a few minutes at 1000 fps; the status file next to it
                    // is tiny and keeps going even after the stream hits the cap.
                    ProfileStartCapture(uint64(64 * 1024 * 1024))
                    // Capture includes Record: a file of empty frames would be useless.
                    PROFILE_RECORD_TOGGLE.value = true
                } else {
                    ProfileStopCapture()
                }
            }
            same_line(PROFILER_TOOLBAR_8)
            if (button(PROFILE_LOAD_BTN, (text = "Open latest"))) {
                if (ProfileImportLatestLog()) {
                    InvalidateScopeNames()
                    PROFILE_CAPTURE.value = false
                    // Series are scope indices of the capture that was open: the imported file
                    // has its own scope table, so a kept series would plot another function.
                    plot_series.clear()
                    plot_count = 0
                    plot_follow = true
                    row_order_count = -1
                    scope_rank_count = -1
                    cam_first = 0
                    cam_frac = 0.0f
                    px_per_frame = DEFAULT_PX_PER_FRAME
                    follow = true
                    PROFILE_FOLLOW.value = true
                    focus_frame = -1
                    selected_event = -1
                    export_status = "loaded newest capture from logs/"
                } else {
                    export_status = "no capture in logs/"
                }
            }
            same_line(PROFILER_TOOLBAR_3)
            if (checkbox(PROFILE_FOLLOW, "Follow live")) {
                follow = PROFILE_FOLLOW.value
                if (follow) {
                    // Re-attach at the current scale: only the right edge moves.
                    focus_frame = -1
                    selected_event = -1
                }
            }
            same_line(PROFILER_TOOLBAR_4)
            if (button(PROFILE_ZOOM_IN, (text = "+"))) {
                ZoomAt(1.5f, view_width * 0.5f, frames, view_width)
            }
            same_line(PROFILER_TOOLBAR_5)
            if (button(PROFILE_ZOOM_OUT, (text = "-"))) {
                ZoomAt(1.0f / 1.5f, view_width * 0.5f, frames, view_width)
            }
            same_line(PROFILER_TOOLBAR_6)
            if (button(PROFILE_PLOT_BTN, (text = "Plot"))) {
                // The plot is a window of its own: a few hundred pixels between the tree and the
                // scope list was never enough to read a curve.
                PROFILER_PLOT_WIN.open = !PROFILER_PLOT_WIN.open
            }
            same_line(PROFILER_ZONES_BTN)
            if (button(PROFILE_SCOPES_BTN, (text = "Scopes"))) {
                // Ranked list of every zone over the whole capture, in a window of its own: it is
                // an overview, not something to keep under the timeline you are reading.
                PROFILER_SCOPES_WIN.open = !PROFILER_SCOPES_WIN.open
            }
            same_line(PROFILER_TOOLBAR_9)
            if (checkbox(PROFILE_VSYNC, "VSync")) {
                // The swapchain is rebuilt at the next frame start, so the change lands without
                // a restart - and the fps number right below shows what it did.
                EditorSetVSync(PROFILE_VSYNC.value)
            }

            // With recording off there are no calls, but the frame time is still measured: the
            // panel keeps showing the fps it would be measuring.
            let recording = ProfileIsRecording()
            let last_ms = frames > 0 ? ProfileFrameMs(uint(frames - 1)) : ProfileLastFrameMs()
            let fps = last_ms > 0.0f ? 1000.0f / last_ms : 0.0f
            var summary = "{frames} frames   last {last_ms:7.2f} ms   {fps:6.1f} fps"
            if (!recording) {
                summary += "   recording is off"
            }
            text(PROFILER_SUMMARY, (text = summary))
            text(PROFILER_BUTTONS_HINT,
                 (text = "Record: keep frames in memory for this panel.  Save to logs: write them out now.  "
                         + "Capture to file: write to logs/ while the app runs (turns Record on).  "
                         + "Open latest: read the newest file back.  Plot: the series window.  "
                         + "Scopes: every zone ranked by its cost over the whole capture."))
            text(PROFILER_MOUSE_HINT,
                 (text = "Right-click a bar, or a row in Scopes, to add it to the plot.  "
                         + "Timeline: drag to pan, double-click a bar to fill the view, Ctrl+wheel to zoom; "
                         + "a plain wheel scrolls the panel."))
            if (ProfileIsCapturing()) {
                let megabytes = float(int64(ProfileCaptureBytes())) / (1024.0f * 1024.0f)
                var info = "capture {ProfileCapturedFrames()} frames, {megabytes:5.2f} MB -> {ProfileCapturePath()}"
                if (ProfileCaptureCapped()) {
                    info += "  (frame stream stopped at the cap, status keeps going)"
                }
                text(PROFILER_CAPTURE_INFO, (text = info))
            }
            if (length(export_status) > 0) {
                text(PROFILER_EXPORT_STATUS, (text = export_status))
            }

            EnsureLaneCounts()
            if (frames > 0) {
                // The camera settles here too: the toolbar's zoom buttons have moved it after the
                // slider read it.
                span = ViewSpan(frames, view_width)
                if (follow) {
                    FollowCamera(frames, span)
                } else {
                    ClampCamera(frames, span)
                }
                let focus = ResolveFocus(frames, span)
                separator(PROFILER_SEP_TIMELINE)
                DrawTimeline(focus)
                DrawSelectionDetails(focus)
                separator(PROFILER_SEP_TREE)
                DrawFrameTree(focus)
            }
        }
    }
}
