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
require game/Game
require tryeditor/core/ReloadSession

require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Inspector
require tryeditor/panels/assets/AssetBrowser
require tryeditor/panels/scene/SceneViewPort
require tryeditor/panels/scene/SceneOverlay
require tryeditor/panels/assets/AssetSettings
require tryeditor/core/EditorContent
require tryeditor/core/AssetAuthoring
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
require tryeditor/panels/scene/TerrainTool
require tryeditor/panels/scene/WorldGenerator
require tryeditor/panels/scene/Shapes
require tryengine/render/Procedural
require tryResources
require tryeditor/panels/debug/ColliderDebug
require tryeditor/panels/debug/SkeletonDebug
require tryeditor/panels/scene/AnimationPreview
require tryeditor/panels/debug/DebugRender
require tryeditor/core/EditorActions
require tryeditor/core/EditorCommands
require tryeditor/core/EditorHotkeys
require tryeditor/core/EditorWindows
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

// Unsaved-changes dialog. Two things leave the open scene: quitting the editor and opening
// another scene. Both ask the same question about the same dirty world, so they share one
// dialog and differ only in the intent it runs once the user answered.
enum private PendingIntent {
    Quit
    NewScene
    OpenScene
}

var private g_unsaved_modal : PopupState
var private g_intent : PendingIntent = PendingIntent.Quit
var private g_intent_path : string = ""

//! Replaces the open scene with `path` ("" is a new untitled one). Play is stopped first, for
//! the same reason the exit flow stops it: while Play runs the world is the game's, and Stop
//! would restore the old editor world over the scene that was just opened.
def private SwitchScene(path : string) {
    if (is_playing) {
        EndPlay()
    }
    if (empty(path)) {
        Scene::Create("")
    } else {
        StartTask(EditorContent::OpenScene(path))
    }
}

//! A panel left full screen is put back before the editor closes: the layout written to
//! `imgui.ini` on exit would otherwise be the full-screen one, with the panel's dock node gone.
def private RestoreLayoutBeforeQuit() {
    EditorWindows::RestoreFullscreenPanel()
}

//! Runs what the dialog was opened for. Called straight away when the user chose not to save,
//! and after a successful write when they chose to.
def private ContinueIntent() {
    if (g_intent == PendingIntent.Quit) {
        RestoreLayoutBeforeQuit()
        RequestQuit()
    } elif (g_intent == PendingIntent.NewScene) {
        SwitchScene("")
    } else {
        SwitchScene(g_intent_path)
    }
}

//! File > New Scene / Open Scene and the open dialog's callback. A clean scene is replaced at
//! once; a dirty one is written or discarded first, and Cancel leaves it open.
def private RequestSceneSwitch(path : string) {
    if (!UndoRedo::HasUnsavedChanges()) {
        SwitchScene(path)
        return
    }
    g_intent = empty(path) ? PendingIntent.NewScene : PendingIntent.OpenScene
    g_intent_path = path
    open_popup(g_unsaved_modal)
}

//! Writes the scene and only then runs the intent the dialog was opened for. A failed write
//! keeps the editor open: the user asked to save, not to lose the scene.
[async]
def private SaveSceneThenContinue(path : string) : void {
    await(Scene::SaveSceneAsync(path))
    if (Scene::LastSaveSucceeded()) {
        UndoRedo::MarkSaved()
        // Save writes the file from the engine layer; the editor puts the new scene in the
        // Asset Browser at once instead of waiting for the next tree rescan.
        AssetAuthoring::RegisterCreatedAsset(Scene::GetScenePath())
        ContinueIntent()
    }
}

//! The same write for the ordinary Save menu item: the dirty marker is cleared only after
//! the file actually reached disk.
[async]
def private SaveCurrentSceneAndMark() : void {
    await(Scene::SaveCurrentScene())
    if (Scene::LastSaveSucceeded()) {
        UndoRedo::MarkSaved()
        AssetAuthoring::RegisterCreatedAsset(Scene::GetScenePath())
    }
}

//! Ctrl+S and File > Save Scene. An untitled scene has no path yet, so the first save asks
//! for one and writes there; afterwards the same key overwrites the file it came from.
def public SaveSceneCommand() {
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

[init]
def private RegisterEditorUIHotkeys() {
    RegisterHotkey(Key.S, @@SaveSceneCommand, "Save scene", ctrl = true)
    // A system hotkey: the game view captures the keyboard while it is focused, and that is
    // exactly the panel whose full-screen toggle has to keep working. Ctrl+M is a window
    // command, not game input, so it is not suppressed with the game keys.
    RegisterHotkey(Key.M, @@ToggleFullscreenPanelCommand, "Maximize panel", ctrl = true, system = true)
}

def private ToggleFullscreenPanelCommand() {
    EditorWindows::ToggleFullscreenPanel()
}

def private RequestEditorExit() {
    if (!UndoRedo::HasUnsavedChanges()) {
        RestoreLayoutBeforeQuit()
        RequestQuit()
        return
    }
    g_intent = PendingIntent.Quit
    g_intent_path = ""
    open_popup(g_unsaved_modal)
}

//! Called by EditorApp when the window close button asks to quit. A clean scene leaves the
//! request alone (the loop exits); a dirty one withdraws it and asks.
[export]
def EditorCloseRequested() {
    if (!UndoRedo::HasUnsavedChanges()) {
        RestoreLayoutBeforeQuit()
        return
    }
    CancelQuit()
    g_intent = PendingIntent.Quit
    g_intent_path = ""
    open_popup(g_unsaved_modal)
}

//! Save / discard / cancel dialog for leaving the open scene. English strings: the editor UI
//! language.
def private DrawUnsavedChanges() {
    popup_modal(g_unsaved_modal, (text = "Unsaved Changes", closable = false,
                                  flags = ImGuiWindowFlags.AlwaysAutoResize)) {
        let quitting = g_intent == PendingIntent.Quit
        text(UNSAVED_TEXT, (text = quitting
             ? "The scene has unsaved changes. Save them before exiting?"
             : "The scene has unsaved changes. Save them before opening another scene?"))
        separator()
        let button_size = float2(GetFontSize() * 9.0f, 0.0f)
        if (button(EXIT_SAVE, (text = quitting ? "Save and Exit" : "Save and Open",
                               size = button_size))) {
            close_current_popup(g_unsaved_modal)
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
                        StartTask(SaveSceneThenContinue(path))
                    }
                )
            } else {
                StartTask(SaveSceneThenContinue(Scene::GetScenePath()))
            }
        }
        same_line()
        if (button(EXIT_DISCARD, (text = quitting ? "Exit Without Saving" : "Don't Save",
                                  size = button_size))) {
            close_current_popup(g_unsaved_modal)
            ContinueIntent()
        }
        same_line()
        if (button(EXIT_CANCEL, (text = "Cancel", size = button_size))) {
            close_current_popup(g_unsaved_modal)
            g_intent = PendingIntent.Quit
            g_intent_path = ""
        }
    }
}

[profile]
def DrawMainMenu() {
    main_menu_bar(MAIN_MENU_BAR) {
        menu(FILE_MENU, (text = "File", enabled = true)) {
            if (menu_label(FILE_NEW, (text = "New Scene", shortcut = "Ctrl+N"))) {
                RequestSceneSwitch("")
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
                        RequestSceneSwitch(path)
                    }
                )
            }

            if (menu_label(FILE_SAVE, (text = "Save Scene", shortcut = "Ctrl+S"))) {
                SaveSceneCommand()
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
            menu(CREATE_SHAPE_MENU, (text = "Generated", enabled = true)) {
                if (menu_label(CREATE_SHAPE_BOX, (text = "Box"))) {
                    Shapes::Create(ProceduralShape.Box)
                }
                if (menu_label(CREATE_SHAPE_PYRAMID, (text = "Pyramid"))) {
                    Shapes::Create(ProceduralShape.Prism, 0.7f, 0.0f, 4u)
                }
                if (menu_label(CREATE_SHAPE_FRUSTUM, (text = "Truncated pyramid"))) {
                    Shapes::Create(ProceduralShape.Prism, 0.7f, 0.35f, 4u)
                }
                if (menu_label(CREATE_SHAPE_CONE, (text = "Cone"))) {
                    Shapes::Create(ProceduralShape.Prism, 0.5f, 0.0f, 24u)
                }
                if (menu_label(CREATE_SHAPE_CYLINDER, (text = "Cylinder"))) {
                    Shapes::Create(ProceduralShape.Prism)
                }
                if (menu_label(CREATE_SHAPE_SPHERE, (text = "Sphere"))) {
                    Shapes::Create(ProceduralShape.Sphere)
                }
                if (menu_label(CREATE_SHAPE_TORUS, (text = "Torus"))) {
                    Shapes::Create(ProceduralShape.Torus)
                }
                if (menu_label(CREATE_SHAPE_TUBE, (text = "Tube / cable"))) {
                    Shapes::Create(ProceduralShape.Tube)
                }
                if (menu_label(CREATE_SHAPE_TETRA, (text = "Tetrahedron"))) {
                    Shapes::Create(ProceduralShape.Tetrahedron)
                }
                if (menu_label(CREATE_SHAPE_OCTA, (text = "Octahedron"))) {
                    Shapes::Create(ProceduralShape.Octahedron)
                }
                if (menu_label(CREATE_SHAPE_HELIX, (text = "Helix / spring"))) {
                    Shapes::Create(ProceduralShape.Helix, 0.5f, 0.08f, 8u)
                }
            }
            separator(CREATE_SEP_1)
            if (menu_label(CREATE_LIGHT, (text = "Point Light"))) {
                Primitives::CreatePointLight()
            }
            if (menu_label(CREATE_SUN, (text = "Directional Light"))) {
                Primitives::CreateDirectionalLight()
            }
        }

        menu(VIEW_MENU, (text = "View", enabled = true)) {
            // The toggle is engine state; the widget only mirrors it, so a script reload or a
            // second window cannot desync the menu from what the opaque pass draws.
            VIEW_WIREFRAME.value = WireframeEnabled()
            if (menu_item(VIEW_WIREFRAME, (text = "Wireframe"))) {
                SetWireframeEnabled(VIEW_WIREFRAME.value)
            }
            VIEW_RAY_TRACE.value = RayTraceEnabled()
            if (menu_item(VIEW_RAY_TRACE, (text = "Ray tracing"))) {
                SetRayTraceEnabled(VIEW_RAY_TRACE.value)
            }
            // A mode of its own: the history refines a still image but lags behind a moving
            // camera, so the interactive preview stays one frame until this is turned on.
            VIEW_RAY_ACCUMULATE.value = RayTraceAccumulateEnabled()
            if (menu_item(VIEW_RAY_ACCUMULATE, (text = "Ray tracing: accumulate"))) {
                SetRayTraceAccumulateEnabled(VIEW_RAY_ACCUMULATE.value)
            }
            // The pass traces the whole image at full resolution; the ray count only trades
            // frame time against the noise that is left, so it is a choice, not a quality mode.
            let rays = RayTraceSamples()
            if (menu_label(VIEW_RAY_SAMPLES_4, (text = "Ray tracing: 4 rays", selected = rays == 4))) {
                SetRayTraceSamples(4)
            }
            if (menu_label(VIEW_RAY_SAMPLES_16, (text = "Ray tracing: 16 rays", selected = rays == 16))) {
                SetRayTraceSamples(16)
            }
            if (menu_label(VIEW_RAY_SAMPLES_64, (text = "Ray tracing: 64 rays", selected = rays == 64))) {
                SetRayTraceSamples(64)
            }
            separator(VIEW_SHADOWS_SEP)
            // Sun shadows are scene look, not a view mode: the scene owns the switch
            // (`SceneSettings.csm`) and the menu writes it back, so the viewport shows what
            // the game would. A device without the ray query has one shadow path only, so
            // there the traced item is greyed out and the maps are already the default.
            let sun_cascaded = SunShadowsCascaded()
            if (menu_label(VIEW_SUN_SHADOWS_RT, (text = "Sun shadows: ray traced", selected = !sun_cascaded,
                                                enabled = RayTracingAvailable()))) {
                SetSunShadowsCascaded(false)
            }
            if (menu_label(VIEW_SUN_SHADOWS_CSM, (text = "Sun shadows: cascaded maps",
                                                 selected = sun_cascaded))) {
                SetSunShadowsCascaded(true)
            }
            separator(VIEW_UPSCALER_SEP)
            // Апскейл — режим кадра, а не свойство объекта: пункты называют пару «модель +
            // качество», потому что разрешение рендера задаёт именно качество. Без DLSS на
            // машине остаётся Off или TAA: билинейный композит — запасной путь прохода, а не
            // выбор пользователя, и предлагать его в меню значило бы показывать то же самое
            // под другим именем.
            let upscaler = UpscalerMode()
            let quality = UpscaleQualityLevel()
            let dlss_ok = DlssAvailable()
            if (menu_label(VIEW_UPSCALER_OFF, (text = "Upscaler: off", selected = upscaler == 0))) {
                SetUpscalerMode(0)
            }
            // TAA — нативное сглаживание без модели и без растяжения: та же история, что у
            // DLSS, но стоит один fullscreen-проход. Это ответ на «DLSS дороже, чем экономит».
            if (menu_label(VIEW_UPSCALER_TAA, (text = "Upscaler: TAA (native)", selected = upscaler == 3))) {
                SetUpscalerMode(3)
            }
            if (menu_label(VIEW_UPSCALER_QUALITY, (text = "Upscaler: DLSS quality",
                                                   selected = upscaler == 2 && quality == 0, enabled = dlss_ok))) {
                SetUpscaleQualityLevel(0)
                SetUpscalerMode(2)
            }
            // DLAA — та же модель без растяжения кадра. Это единственный режим, который не
            // мягче натива: Quality рисует 1280x720 и растягивает до 1920x1080, DLAA рисует
            // 1920x1080 и только сглаживает историей.
            if (menu_label(VIEW_UPSCALER_DLAA, (text = "Upscaler: DLSS native (DLAA)",
                                                selected = upscaler == 2 && quality == 4, enabled = dlss_ok))) {
                SetUpscaleQualityLevel(4)
                SetUpscalerMode(2)
            }
            if (menu_label(VIEW_UPSCALER_BALANCED, (text = "Upscaler: DLSS balanced",
                                                    selected = upscaler == 2 && quality == 1, enabled = dlss_ok))) {
                SetUpscaleQualityLevel(1)
                SetUpscalerMode(2)
            }
            if (menu_label(VIEW_UPSCALER_PERFORMANCE, (text = "Upscaler: DLSS performance",
                                                       selected = upscaler == 2 && quality == 2, enabled = dlss_ok))) {
                SetUpscaleQualityLevel(2)
                SetUpscalerMode(2)
            }
            if (menu_label(VIEW_UPSCALER_ULTRA, (text = "Upscaler: DLSS ultra performance",
                                                 selected = upscaler == 2 && quality == 3, enabled = dlss_ok))) {
                SetUpscaleQualityLevel(3)
                SetUpscalerMode(2)
            }
            // Модель — вторая половина выбора: трансформер рисует чище, но стоит вдвое дороже
            // свёрточной, и на слабой карте именно она решает, окупится апскейл или нет.
            // K и J — одна и та же цена; K рисует на 1.5x сетку 4x4 на ровных светлых местах,
            // M — модель DLSS 4.5, на Ampere втрое дороже.
            separator(VIEW_UPSCALER_PRESET_SEP)
            let preset = UpscalePresetKind()
            if (menu_label(VIEW_UPSCALER_PRESET_CONVOLUTIONAL,
                           (text = "DLSS model: convolutional E (fastest)",
                            selected = preset == 1, enabled = dlss_ok))) {
                SetUpscalePresetKind(1)
            }
            if (menu_label(VIEW_UPSCALER_PRESET_TRANSFORMER,
                           (text = "DLSS model: transformer K (NGX default)",
                            selected = preset == 2, enabled = dlss_ok))) {
                SetUpscalePresetKind(2)
            }
            if (menu_label(VIEW_UPSCALER_PRESET_TRANSFORMER_J,
                           (text = "DLSS model: transformer J (no grid on white)",
                            selected = preset == 3, enabled = dlss_ok))) {
                SetUpscalePresetKind(3)
            }
            if (menu_label(VIEW_UPSCALER_PRESET_TRANSFORMER_M,
                           (text = "DLSS model: transformer M (DLSS 4.5, slow on Ampere)",
                            selected = preset == 4, enabled = dlss_ok))) {
                SetUpscalePresetKind(4)
            }
            if (menu_label(VIEW_UPSCALER_PRESET_DEFAULT,
                           (text = "DLSS model: driver default",
                            selected = preset == 0, enabled = dlss_ok))) {
                SetUpscalePresetKind(0)
            }
        }

        menu(WINDOW_MENU, (text = "Window", enabled = true)) {
            EditorWindows::DrawWindowMenuItems()
            separator(WINDOW_MENU_SEP)
            // Play takes the game view out of its dock and gives it the whole window; the
            // panel goes back on Stop, so this is a testing mode, not a layout change.
            WINDOW_GAME_ON_PLAY.value = PlayMode::GameViewOnPlay()
            if (menu_item(WINDOW_GAME_ON_PLAY, (text = "Game View Fullscreen On Play"))) {
                PlayMode::SetGameViewOnPlay(WINDOW_GAME_ON_PLAY.value)
            }
            // A docked panel is a tab of its node, so it has no title bar to hang the toggle on
            // and this is the only way in: it acts on the panel that had the focus last.
            let panel_fullscreen = EditorWindows::HasFullscreenPanel()
            if (menu_label(WINDOW_MAXIMIZE_PANEL,
                           (text = panel_fullscreen ? "Restore Panel" : "Maximize Panel",
                            shortcut = "Ctrl+M",
                            enabled = panel_fullscreen || !empty(EditorWindows::FocusedCaption())))) {
                EditorWindows::ToggleFullscreenPanel()
            }
            if (menu_label(WINDOW_FULLSCREEN, (text = "Fullscreen", shortcut = "F11",
                                               selected = EditorIsFullscreen()))) {
                EditorToggleFullscreen()
            }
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
        total_w = CalcTextSize("Play").x + pad * 2.0f + spacing + CalcTextSize("Play Current Scene").x + pad * 2.0f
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
            same_line()
            if (button(PLAY_SCENE_BTN, (text = "Play Current Scene"))) { BeginPlayCurrentScene() }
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
    EditorWindows::BeginFrame()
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
    DrawTerrainTool()
    DrawWorldGenerator()
    DrawSceneViewPort()
    UpdateProBuilderPlacement()
    UpdateTerrainTool()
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

    DrawUnsavedChanges()
    ProcessFileDialog()

    end_of_frame()
}
