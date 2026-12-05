options gen2
options relaxed_assign = false

//! The bundles panel, drawn in a headless ImGui context.
//!
//! The panel is a list of rows, and a widget call site that runs twice in one frame panics
//! ("rendered twice") and then leaves a child window open, which the editor reports as a
//! crash. Compiling the module cannot see that: only drawing it can. So this renders the real
//! window over the real `game/bundles` and then puts more than one row into each list, which
//! is the state a single-entry bundle never reaches.
//!
//! Rows arrive the way the mouse makes them: `SelectBundle` (what a click on the list does)
//! and `AddDroppedAsset` (what dropping an asset from the Asset Browser does).

require tryeditor/panels/build/BundleWindow

require imgui
require imgui_app_headless
require imgui/imgui_boost_runtime
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private RenderBundles(frames : int) {
    for (_ in range(frames)) {
        begin_frame()
        NewFrame()
        BundleWindow::DrawBundleWindow()
        Render()
        end_of_frame()
    }
}

[export]
def main() : int {
    CreateContext(null)
    DisableIniPersistence()
    imgui_headless_init_fonts()
    imgui_headless_set_display_size(1024.0f, 640.0f)

    // The first frame loads game/bundles/*.bundle and selects the first bundle.
    RenderBundles(2)

    // Two assets in one bundle: two key rows, each with its own `same_line` and remove button.
    Check(BundleWindow::SelectBundle("ui"), "game/bundles/ui.bundle exists")
    BundleWindow::AddDroppedAsset("game/assets/ui/drop_probe.png")
    RenderBundles(3)

    // A model is refused with a hint instead of becoming an entry: it has no bundle kind.
    BundleWindow::AddDroppedAsset("game/assets/lance.glb")
    RenderBundles(1)

    // Two documents in one bundle: the same rows through the other list.
    Check(BundleWindow::SelectBundle("main"), "game/bundles/main.bundle exists")
    BundleWindow::AddDroppedAsset("game/content/drop_probe.scene")
    RenderBundles(3)

    // requires are rows too, and both bundles require `ui`.
    RenderBundles(2)

    // A bundle with no entries at all: the empty lists are their own state.
    Check(BundleWindow::SelectBundle("main_menu"), "game/bundles/main_menu.bundle exists")
    RenderBundles(2)

    DestroyContext(null)
    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("BUNDLE WINDOW OK\n")
    return 0
}
