options gen2
options relaxed_assign = false

module Editor shared public

require tryeditor/core/Mover
require tryeditor/panels/debug/DebugRender
require tryeditor/core/EditorHotkeys
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/scene/ProBuilder
require tryeditor/panels/scene/Primitives

require trygame/Game

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Log
require tryengine/render/Model
require tryengine/world/Scene
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/TransformSystem
require tryengine/ui/Ui
require tryengine/ecs/Types
require tryengine/core/Input
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/core/AsyncTaskManager
require tryeditor/panels/debug/QuadTreeDebugWindow
require tryeditor/panels/scene/UndoRedo

require tryResources
require TryEditor

require imgui

//! Play/pause flags are editor state a reload must not flip: the world and the game UI come
//! back, so the editor has to keep rendering the same mode.
var @live is_playing : bool = false
var @live is_paused  : bool = false

// Reimporting an asset changes the contents of materials/meshes but not their id. By this
// point EditorApp has already dropped the loaded resources; here entity pointers are
// re-resolved, same as after Play/Stop. While the new resource loads, the old pointer keeps
// drawing, so the entity never disappears.
var private last_asset_generation : uint64 = 0ul

// The editor owns its clock and hangs it off the engine root: editor tools (camera, gizmos)
// keep running while the game is paused, and play mode never slows them down. The tag is
// `@live` so a reload does not reset the camera movement delta to zero.
struct EditorClock : ClockTag {}

var @live editor_clock = EditorClock()

def private OnSceneLoaded(name : string; path : string; empty : bool) {
    LogInfo("scene loaded")
    // A scene load replaces the whole ECS world, so an id from the previous scene is not
    // alive any more. Panels that read `selected_eid` would touch a dead or recycled slot;
    // clear the selection at the one place every load goes through.
    selected_eid = INVALID_ENTITY_ID
    // The history refers to entities of the world that has just been thrown away.
    UndoRedo::ClearHistory()

    // Play runs GameStart unchanged; the editor camera is editor state layered on top.
    // It carries `EditorCameraTag`, so the game camera query and GameUpdate ignore it,
    // while Mover and the Scene viewport keep working during Play.
    let eid = Spawn()
    EcsSet(eid, Tag(value = "EditorCamera"))
    ApplyEntityTransform(eid, float3(0.0f, 0.0f, 5.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, EditorCameraTag())
    EcsSet(eid, Camera())

    // A new level starts with light: an empty scene has no authored light, so every surface
    // would render unlit until the author adds one. The light is ordinary scene content and
    // is saved with the scene like any other entity.
    if (empty) {
        let light = Spawn()
        EcsSet(light, Tag(value = "Default Light"))
        ApplyEntityTransform(light, float3(3.0f, -4.0f, 4.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                             float3(1.0f, 1.0f, 1.0f))
        EcsSet(light, PointLight(color = float3(1.0f, 0.96f, 0.9f), intensity = 1.5f, radius = 20.0f))
    }
}

def private OnSceneUnloaded() {
    LogInfo("scene unloaded")
    UndoRedo::ClearHistory()
    // A scene load replaces the whole ECS world, so an id from the previous scene is not
    // alive any more. Clear the selection at the one place every load goes through.
    selected_eid = INVALID_ENTITY_ID

    // The editor camera is editor state, not scene content: it must not survive the unload
    // of the scene it was created for. Structural changes are not allowed inside a query,
    // so the ids are collected first and destroyed after it.
    var ids : array<EntityId>
    query() $(eid : EntityId; tag : EditorCameraTag) {
        ids |> push(eid)
    }
    for (eid in ids) {
        Ecs::Destroy(eid)
    }
}

[export]
def EditorStart(){
    TimeAttach(editor_clock)
    init_quadtree_debug()
    RegisterSceneLoadedListener(@@OnSceneLoaded)
    RegisterSceneUnloadedListener(@@OnSceneUnloaded)
    LoadEmptyScene()
    ProBuilderStart()
    PrimitivesStart()
}

[export, profile]
def EditorUpdate(){
    let asset_generation = AssetReimportGeneration()
    if (asset_generation != last_asset_generation) {
        last_asset_generation = asset_generation
        Model::ReapplyPointers()
    } elif (Model::HasPendingReapply()) {
        Model::ReapplyPointers()
    }

    // Play runs with a game world and its changes are thrown away on Stop, and the hotkeys are
    // gone with it: undo only records and replays edits of the scene being authored.
    UndoRedo::SetSuspended(is_playing)
    ProcessHotkeys()
    ProcessGizmoHotkeys()
    ProcessProBuilderHotkeys()
    UpdatePrimitives()
    if (is_playing) {
        StopProBuilder()
        StopPrimitives()
    }
    Move(TimeDelta(editor_clock))
    // The gizmo state is built before the frame is rendered; interaction happens later in
    // DrawSceneViewPort, so the next frame draws the handle the user is already dragging.
    UpdateGizmoDrawState()

    // Play: the UI is a peer of gameplay, not a part of it, but the editor pause freezes the
    // whole game. With no frame declared the pass re-draws the last command list, so the screens
    // stay on screen frozen and the pointer reaches nothing. Edit mode has no gameplay at all:
    // an empty frame below clears the list, so no HUD from a previous Play survives.
    if (is_playing) {
        if (TimeIsAdvancing(game_clock)) {
            GameUiFrame()
        }
    } else {
        // Edit mode has no game UI. An empty frame clears the command list, so a HUD from a
        // previous Play session cannot stay on the viewport.
        Ui::Begin()
        Ui::End()
    }

    // A paused game clock is a zero delta, and a system that integrates time has no
    // business running on a zero delta at all.
    if (is_playing && TimeIsAdvancing(game_clock)){
        GameUpdate()
    }
}
