options gen2
options relaxed_assign = false

module PlayMode shared public

//! Editor play mode.
//!
//! Play is not a separate game loop: it snapshots the editor state and then calls the
//! same `GameStart` the standalone game calls. Stop restores the snapshot, including
//! unsaved scene edits. The only thing that differs between the two callers is the
//! content layer, and that difference lives in Assets/Scene/Prefab, not here.

require tryengine/ecs/Ecs
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/content/Loader
require tryengine/core/Input
require tryengine/core/Log
require tryengine/render/Model
require tryengine/physics/Physics
require tryengine/world/Scene
require tryengine/core/Time
require tryengine/ecs/TransformSystem
require TryEditor
require game/Game
require tryeditor/core/Editor
require tryeditor/core/EditorWindows
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/UndoRedo

// The ECS world is the scene: entities, components and the edited values. The scene state
// holds what the world does not: the open path and the resource references the entities
// render through. While Play is running the world holds the game world and this snapshot
// holds the editor world; `@live` carries the snapshot across a reload so that Stop still
// restores the pre-Play scene without any reload code here.
//
// The snapshot is self-describing (archetype keys, types, strides and bytes), so it rebuilds
// the world even though Play replaced it. A GC-owning component lives in a typed side table
// and travels beside the snapshot: the same chunks a hot reload archives, so a `Name` string
// survives Stop as well.
var private @live g_saved_world : Ecs::EcsSnapshot
var private @live g_saved_chunks : array<string>
var private @live g_saved_chunk_data : array<array<uint8>>
var private @live g_saved_scene : SceneState
var private @live g_saved_selected_eid : EntityId = INVALID_ENTITY_ID

//! Play can hand the whole editor window to the game view: testing a game on a tab the size of
//! a poster is not the same as testing it full screen. The panel goes back into its dock on
//! Stop, so the editor layout survives the round trip.
var private @live g_game_view_on_play : bool = true
//! Whether this Play session is what left the game view full screen; only that one is put back.
var private @live g_game_view_fullscreen : bool = false
//! A pause took the full-screen game view down; Continue puts it back.
var private @live g_game_view_paused : bool = false

def public GameViewOnPlay() : bool => g_game_view_on_play

def public SetGameViewOnPlay(enabled : bool) {
    g_game_view_on_play = enabled
}

//! Snapshot of everything Play replaces: the world and its GC chunks, the scene resource
//! set, the selection and the editor history. EndPlay installs it back.
def private SavePlayState() {
    // The editor history describes the authored world; the play snapshot replaces the whole
    // world and Stop restores it, so entries from before Play would describe nothing.
    UndoRedo::ClearHistory()
    g_saved_world <- Ecs::ecs_snapshot()
    g_saved_chunks |> clear()
    g_saved_chunk_data |> clear()
    Ecs::SaveStateChunks(g_saved_chunks, g_saved_chunk_data)
    g_saved_scene <- Scene::CaptureState()
    g_saved_selected_eid = selected_eid

    selected_eid = INVALID_ENTITY_ID

    is_playing = true
    is_paused = false

    Log::BeginPlaySession()
    // The editor has no paks: parse game/bundles and register them in the same catalog the
    // game fills from PakManager. The game's GameStart then mounts bundles by name.
    ReloadLooseBundles()
}

def private EnterPlayView() {
    TimeReset(game_clock)

    g_game_view_fullscreen = false
    g_game_view_paused = false
    if (g_game_view_on_play) {
        g_game_view_fullscreen = EditorWindows::MaximizePanel("Game View")
    }
}

def public BeginPlay() {
    SavePlayState()
    GameStart()
    EnterPlayView()
}

//! Play the scene the editor has open: the live world is serialized in memory (not written to
//! disk), so unsaved edits are exactly what starts, and the normal scene load path spawns it
//! fresh, announces the load and runs the scripts' [on_attach]. The editor camera survives
//! the swap through `Editor`'s saved transform; Stop restores the same snapshot as Play.
def public BeginPlayCurrentScene() {
    SavePlayState()
    // The writer walks the live world and leaves the editor resource set alone; the play
    // scene's own apply releases it and holds what the text names.
    let scene_text = Scene::CaptureSceneText()
    Game::StartWithScene(scene_text, Scene::GetSceneName(), Scene::GetScenePath())
    EnterPlayView()
}

def public EndPlay() {
    if (g_game_view_fullscreen) {
        EditorWindows::RestorePanel("Game View")
        g_game_view_fullscreen = false
    }
    g_game_view_paused = false
    is_playing = false
    is_paused = false
    TimeSetPaused(game_clock, false)

    // The game may be stopped while `Loader::Load` is still running. Abort releases its
    // references; the task carries its own generation and exits on the next frame.
    Loader::Abort()
    Physics::Reset()
    SetMouseCaptured(false)

    // Release the play scene's references, install the editor scene again, and then
    // restore the world. The resource cache keeps the meshes/materials: only the
    // reference counts change, so the restored entities still render through them.
    Scene::ApplyState(g_saved_scene)
    Ecs::ecs_restore(g_saved_world)
    Ecs::LoadStateChunks(g_saved_chunks, g_saved_chunk_data)
    // The snapshot carries pointer numbers, not resources: drop the restored raw pointers
    // and resolve them again from the authored `ModelRender`.
    Model::ClearRefs()
    Model::ReapplyPointers()
    // The snapshot carries the derived `WorldTransform` too, but the component writes above
    // move entities between archetypes; one pass is the frame's only place the hierarchy is
    // composed, so it also covers anything the restore left behind.
    UpdateWorldTransforms()

    selected_eid = g_saved_selected_eid
    UndoRedo::ClearHistory()
    Log::EndPlaySession()
}

def public PausePlay() {
    is_paused = true
    TimeSetPaused(game_clock, true)
    // A pause is when the editor inspects the running scene, and a full-screen game view would
    // hide everything the pause is for. Continue hands the screen back.
    if (g_game_view_on_play && EditorWindows::IsPanelFullscreen("Game View")) {
        EditorWindows::RestorePanel("Game View")
        g_game_view_paused = true
        g_game_view_fullscreen = false
    }
}

def public ResumePlay() {
    is_paused = false
    TimeSetPaused(game_clock, false)
    if (g_game_view_paused) {
        g_game_view_fullscreen = EditorWindows::MaximizePanel("Game View")
        g_game_view_paused = false
    }
}

// One synthetic frame at one fixed step: TimeStepOnce ignores the pause flag, and
// GameUpdate runs the fixed loop and declares the UI.
def public StepPlay() {
    TimeStepOnce(Physics::kFixedStep)
    GameUpdate()
}
