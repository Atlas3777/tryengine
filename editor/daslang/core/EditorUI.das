options gen2
options relaxed_assign = false

module EditorUI shared public

require tryengine/world/Scene
require tryengine/core/AsyncTaskManager
require tryengine/core/Input
require tryengine/core/Log
require strings
require math
require daslib/async_boost

require tryeditor/core/Editor
require tryeditor/core/PlayMode
require trygame/Game
require tryeditor/core/ReloadSession

require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Inspector
require tryeditor/panels/assets/AssetBrowser
require tryeditor/panels/scene/SceneViewPort
require tryeditor/panels/scene/SceneOverlay
require tryeditor/panels/assets/AssetSettings
require tryeditor/core/EditorContent
require tryeditor/panels/debug/QuadTreeDebugWindow
require tryeditor/panels/build/BuildManager
require tryeditor/panels/build/BundleWindow
require tryeditor/panels/assets/Material
require tryeditor/panels/scene/PrefabAuthoring
require tryeditor/panels/debug/ProfilerWindow
require tryeditor/panels/debug/LogWindow
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/scene/ProBuilder
require tryeditor/panels/scene/Primitives
require tryeditor/panels/debug/ColliderDebug
require tryeditor/panels/debug/SkeletonDebug
require tryeditor/panels/scene/AnimationPreview
require tryeditor/panels/debug/DebugRender
require tryeditor/core/EditorActions
require tryeditor/core/EditorCommands
require tryeditor/panels/scene/UndoRedo

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_docking_builtin
require imgui/imgui_boost_v2
require imgui/imgui_scope_builtin
require imgui/imgui_file_dialog

require TryEditor
require tryengine/core/Profiling

// Exit confirmation state. Both the window close button (through the C++ close hook) and
// File > Exit land here when the scene has edits that are not on disk.
var private g_quit_modal : PopupState

//! Writes the scene and only then asks the engine to quit. A failed write keeps the editor
//! open: the user asked to save, not to lose the scene.
[async]
def private SaveSceneThenQuit(path : string) : void {
    await(Scene::SaveSceneAsync(path))
    if (Scene::LastSaveSucceeded()) {
        UndoRedo::MarkSaved()
        RequestQuit()
    }
}

//! The same write for the ordinary Save menu item: the dirty marker is cleared only after
//! the file actually reached disk.
[async]
def private SaveCurrentSceneAndMark() : void {
    await(Scene::SaveCurrentScene())
    if (Scene::LastSaveSucceeded()) {
        UndoRedo::MarkSaved()
    }
}

def private RequestEditorExit() {
    if (!UndoRedo::HasUnsavedChanges()) {
        RequestQuit()
        return
    }
    open_popup(g_quit_modal)
}

//! Called by EditorApp after the window close button produced SDL_EVENT_QUIT. A clean scene
//! leaves the quit request alone (the loop exits); a dirty one withdraws it and asks.
[export]
def EditorCloseRequested() {
    if (!UndoRedo::HasUnsavedChanges()) {
        return
    }
    CancelQuit()
    open_popup(g_quit_modal)
}

//! Save / discard / cancel dialog of the exit flow. English strings: the editor UI language.
def private DrawExitConfirmation() {
    popup_modal(g_quit_modal, (text = "Unsaved Changes", closable = false,
                               flags = ImGuiWindowFlags.AlwaysAutoResize)) {
        text("The scene has unsaved changes. Save them before exiting?")
        separator()
        let button_size = float2(GetFontSize() * 9.0f, 0.0f)
        if (button(EXIT_SAVE, (text = "Save and Exit", size = button_size))) {
            close_current_popup(g_quit_modal)
            // While Play runs the open scene is the game's world: stop it first so the write
            // captures the authored editor scene and not the game state.
            if (is_playing) {
                EndPlay()
            }
            if (empty(Scene::GetScenePath())) {
                open_editor_file_dialog(
                    FileDialogConfig(
                        title = "Save Scene",
                        mode = FileDialogMode.save,
                        default_name = "new_scene.scene",
                        start_dir = "game/content",
                        filters <- file_filters("Scene Files|scene|All Files|")
                    ),
                    @(path : string; ctx : string) : void {
                        Scene::SetScenePath(path)
                        StartTask(SaveSceneThenQuit(path))
                    }
                )
            } else {
                StartTask(SaveSceneThenQuit(Scene::GetScenePath()))
            }
        }
        same_line()
        if (button(EXIT_DISCARD, (text = "Exit Without Saving", size = button_size))) {
            close_current_popup(g_quit_modal)
            RequestQuit()
        }
        same_line()
        if (button(EXIT_CANCEL, (text = "Cancel", size = button_size))) {
            close_current_popup(g_quit_modal)
        }
    }
}

[profile]
def DrawMainMenu() {
    main_menu_bar(MAIN_MENU_BAR) {
        menu(FILE_MENU, (text = "File", enabled = true)) {
            if (menu_label(FILE_NEW, (text = "New Scene", shortcut = "Ctrl+N"))) {
                Scene::Create("")
            }
            if (menu_label(FILE_OPEN, (text = "Open Scene...", shortcut = "Ctrl+O"))) {
                open_editor_file_dialog(
                    FileDialogConfig(
                        title = "Open Scene",
                        mode = FileDialogMode.open,
                        start_dir = "game/content",
                        filters <- file_filters("Scene Files|scene|All Files|")
                    ),
                    @(path : string; ctx : string) : void {
                        StartTask(EditorContent::OpenScene(path))
                    }
                )
            }

            if (menu_label(FILE_SAVE, (text = "Save Scene", shortcut = "Ctrl+S"))) {
                if (GetScenePath() == "") {
                    open_editor_file_dialog(
                        FileDialogConfig(
                            title = "Save Scene",
                            mode = FileDialogMode.save,
                            default_name = "new_scene.scene",
                            start_dir = "game/content",
                            filters <- file_filters("Scene Files|scene|All Files|")
                        ),
                        @(path : string; ctx : string) : void {
                            Scene::SetScenePath(path)
                            StartTask(SaveCurrentSceneAndMark())
                        }
                    )
                } else {
                    StartTask(SaveCurrentSceneAndMark())
                }
            }
            // if (menu_label(FILE_SAVE_AS, (text = "Save Scene As...", shortcut = "Ctrl+Shift+S"))) {
            //     open_editor_file_dialog(
            //         FileDialogConfig(
            //             title = "Save Scene As",
            //             mode = FileDialogMode.save,
            //             default_name = GetScenePath() != "" ? GetScenePath() : "new_scene.scene",
            //             filters = file_filters("Scene Files|scene|All Files|")
            //         ),
            //     )
            // }
            if (menu_label(FILE_SAVE_PREFAB, (text = "Save Selection as Prefab..."))) {
                SaveSelectionAsPrefab()
            }
            if (menu_label(FILE_RELOAD_SCRIPTS, (text = "Reload Scripts", shortcut = "F5"))) {
                ReloadScripts()
            }

            separator(FILE_SEP_1)
            menu_item(FILE_AUTOSAVE, (text = "Auto-Save"))
            separator(FILE_SEP_2)
            if (menu_label(FILE_EXIT, (text = "Exit", shortcut = "Alt+F4"))) {
                RequestEditorExit()
            }

        }

        menu(EDIT_MENU, (text = "Edit", enabled = true)) {
            // The menu names the step it would undo; the shortcut and the item run the same
            // command function the hotkey does.
            let undo_title = UndoRedo::UndoTitle()
            let redo_title = UndoRedo::RedoTitle()
            if (menu_label(EDIT_UNDO, (text = empty(undo_title) ? "Undo" : "Undo {undo_title}",
                                       shortcut = "Ctrl+Z", enabled = UndoRedo::CanUndo()))) {
                UndoCommand()
            }
            if (menu_label(EDIT_REDO, (text = empty(redo_title) ? "Redo" : "Redo {redo_title}",
                                       shortcut = "Ctrl+Y", enabled = UndoRedo::CanRedo()))) {
                RedoCommand()
            }
            separator(EDIT_SEP_1)
            if (menu_label(EDIT_CUT, (text = "Cut", shortcut = "Ctrl+X", enabled = CanModifySelection()))) {
                CutCommand()
            }
            if (menu_label(EDIT_COPY, (text = "Copy", shortcut = "Ctrl+C", enabled = CanModifySelection()))) {
                CopyCommand()
            }
            if (menu_label(EDIT_PASTE, (text = "Paste", shortcut = "Ctrl+V", enabled = UndoRedo::HasClipboard()))) {
                PasteCommand()
            }
            separator(EDIT_SEP_2)
            if (menu_label(EDIT_DELETE_ITEM, (text = "Delete Entity", shortcut = "Del",
                                              enabled = CanModifySelection()))) {
                DeleteCommand()
            }
        }

        menu(CREATE_MENU, (text = "Create", enabled = true)) {
            if (menu_label(CREATE_CUBE, (text = "Cube"))) {
                Primitives::CreateCube()
            }
            if (menu_label(CREATE_SPHERE, (text = "Sphere"))) {
                Primitives::CreateSphere()
            }
            if (menu_label(CREATE_CAPSULE, (text = "Capsule"))) {
                Primitives::CreateCapsule()
            }
            if (menu_label(CREATE_CYLINDER, (text = "Cylinder"))) {
                Primitives::CreateCylinder()
            }
            if (menu_label(CREATE_PLANE, (text = "Plane"))) {
                Primitives::CreatePlane()
            }
            separator(CREATE_SEP_1)
            if (menu_label(CREATE_LIGHT, (text = "Point Light"))) {
                Primitives::CreatePointLight()
            }
            if (menu_label(CREATE_SUN, (text = "Directional Light"))) {
                Primitives::CreateDirectionalLight()
            }
        }

        menu(WINDOW_MENU, (text = "Window", enabled = true)) {
            menu_label(WIN_HEADER, (text = "(Layout Panels)", enabled = false))
            menu_label(WIN_HIERARCHY, (text = "Hierarchy", selected = true))
            menu_label(WIN_INSPECTOR, (text = "Inspector", selected = true))
            menu_label(WIN_ASSET_BROWSER, (text = "Asset Browser", selected = true))
            menu_label(WIN_SCENE_VIEW, (text = "Scene Viewport", selected = true))
            menu_label(WIN_QUADTREE, (text = "QuadTree Debug", selected = true))
            menu_label(WIN_BUILD_MGR, (text = "Build Manager", selected = true))
            menu_label(WIN_BUNDLES, (text = "Bundles", selected = true))
            menu_label(WIN_MATERIAL, (text = "Material", selected = true))
            menu_label(WIN_PROFILER, (text = "Profiler", selected = true))
            menu_label(WIN_PROBUILDER, (text = "ProBuilder", selected = true))
            menu_label(WIN_PAK_MGR, (text = "Pak Manager", selected = true))
            menu_label(WIN_LOG, (text = "Log", selected = true))
            menu_label(WIN_ANIMATION, (text = "Animation", selected = true))
        }

        menu(GIZMO_MENU, (text = "Gizmo", enabled = true)) {
            if (menu_label(GIZMO_MOVE_ITEM,
                           (text = "Move", shortcut = "W", selected = gizmo_mode == GizmoMode.Translate))) {
                SetGizmoMode(GizmoMode.Translate)
            }
            if (menu_label(GIZMO_ROTATE_ITEM,
                           (text = "Rotate", shortcut = "E", selected = gizmo_mode == GizmoMode.Rotate))) {
                SetGizmoMode(GizmoMode.Rotate)
            }
            if (menu_label(GIZMO_SCALE_ITEM,
                           (text = "Scale", shortcut = "R", selected = gizmo_mode == GizmoMode.Scale))) {
                SetGizmoMode(GizmoMode.Scale)
            }
            separator(GIZMO_SEP_1)
            if (menu_label(GIZMO_LOCAL_ITEM,
                           (text = "Local Space", shortcut = "X", selected = gizmo_space == GizmoSpace.Local))) {
                ToggleGizmoSpace()
            }
            if (menu_label(GIZMO_DISTANCE_ITEM,
                           (text = "Scale With Distance", shortcut = "V",
                            selected = gizmo_scale_with_distance))) {
                ToggleGizmoScaleWithDistance()
            }
        }

        separator(MAIN_MENU_SEP_1)
        if (button(RELOAD_SCRIPTS_BTN, (text = "Reload Scripts (F5)"))) {
            ReloadScripts()
        }
        same_line()
        DrawPlayControls()
    }
}

def DrawDockSpace() {

}

def DrawPlayControls() {
    assume style    = GetStyle()
    let pad      = style.FramePadding.x
    let spacing  = style.ItemSpacing.x
    // A failed reload keeps the old context alive, but starting Play on code that no longer
    // compiles would hide the error behind a running game. Fix the script and reload (F5).
    let healthy  = ScriptsHealthy()

    // 1. How much room the buttons need in the current mode.
    var total_w = 0.0f
    if (!is_playing) {
        total_w = CalcTextSize("Play").x + pad * 2.0f
        if (!healthy) {
            total_w += spacing + CalcTextSize("scripts broken - F5").x
        }
    } else {
        let pause_txt = is_paused ? "Continue" : "Pause"
        total_w = CalcTextSize(pause_txt).x    + pad * 2.0f + spacing + CalcTextSize("One frame").x  + pad * 2.0f + spacing + CalcTextSize("Stop").x       + pad * 2.0f
    }

    // 2. Put the cursor so the buttons hug the right edge with a margin.
    let win_w  = GetWindowWidth()
    let margin = 12.0f
    SetCursorPosX(win_w - total_w - margin)

    // 3. Draw the buttons.
    if (!is_playing) {
        with_disabled(!healthy) {
            if (button(PLAY_BTN, (text = "Play"))) { BeginPlay() }
        }
        if (!healthy) {
            same_line()
            text_disabled(PLAY_SCRIPTS_BROKEN, (text = "scripts broken - F5"))
        }
    } else {
        if (button(PAUSE_BTN, (text = is_paused ? "Continue" : "Pause"))) {
            if (is_paused) { ResumePlay() } else { PausePlay() }
        }
        same_line()
        if (button(STEP_BTN, (text = "Step frame"))) { StepPlay() }
        same_line()
        if (button(STOP_BTN, (text = "Stop"))) { EndPlay() }
    }
}

[export, profile]
def DrawEditor() {
    unsafe {
        let ctx_address = GetEditorImGuiContext()
        if (ctx_address == null) {
            LogError("editor ImGui context is null")
        }
        let host_ctx = reinterpret<ImGuiContext?>(ctx_address)
        host_ctx.SetCurrentContext()
    }
    begin_frame()
    DrawMainMenu()
    dockspace(MAIN_DOCK_SPACE, (flags = ImGuiDockNodeFlags.None)) {}

    DrawHierarchy()
    DrawInspector()
    DrawAssetBrowser()
    // The debug line buffer is rebuilt once per frame: the collider overlay of the selected
    // entity and the ProBuilder preview both append to it. In Play the physics debug pass
    // draws the real bodies, so the Edit-mode overlay stays off.
    ClearDebugLines()
    if (!is_playing) {
        ColliderDebug::DrawSelectedCollider()
    }
    // The skeleton overlay is useful in Play as well: that is how a clip is inspected.
    SkeletonDebug::DrawSelectedSkeleton()
    // Camera frustum and sun heading are scene annotations, not panel widgets: they go into the
    // same line buffer before the viewport is laid out. The frustum uses the game viewport
    // aspect because that is the render target the player camera actually feeds.
    var game_aspect = 16.0f / 9.0f
    if (scene_game_viewport_size.y > 1.0f) {
        game_aspect = scene_game_viewport_size.x / scene_game_viewport_size.y
    }
    SceneOverlay::DrawOverlayLines(game_aspect)
    DrawProBuilder()
    DrawSceneViewPort()
    UpdateProBuilderPlacement()
    DrawGameSceneViewPort()
    DrawAssetSettings()
    DrawBuildManager()
    DrawBundleWindow()
    DrawMaterialEditor()
    AnimationPreview::Draw()
    DrawProfilerWindow()
    DrawLogWindow()
    DrawPlotWindow()
    DrawScopesWindow()
    // DrawQuadTreeDebug()

    DrawExitConfirmation()
    ProcessFileDialog()

    end_of_frame()
}
