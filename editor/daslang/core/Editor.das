options gen2
options relaxed_assign = false

module Editor shared public

require tryeditor/core/EditorCamera
require tryeditor/core/Mover
require tryeditor/panels/debug/DebugRender
require tryeditor/core/EditorHotkeys
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/Gizmo
require tryeditor/panels/scene/ProBuilder
require tryeditor/panels/scene/Primitives

require game/Game

require math
require tryengine/ecs/Ecs
require tryeditor/core/EditorTypes
require tryengine/ecs/EcsMacros
require tryengine/core/Log
require tryengine/world/Terrain
require tryengine/world/TerrainPhysics
require tryengine/render/Model
require tryengine/world/Scene
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/Interpolation
require tryengine/ecs/TransformSystem
require tryengine/ui/Ui
require tryengine/ecs/Types
require tryengine/render/Procedural
require tryengine/core/Input
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/core/AsyncTaskManager
require tryeditor/panels/debug/QuadTreeDebugWindow
require tryeditor/panels/scene/UndoRedo
require tryeditor/panels/scene/AnimationPreview
require tryeditor/panels/scene/TerrainTool

require tryResources
require TryEditor

var @live is_playing : bool = false
var @live is_paused  : bool = false

// Reimporting an asset changes the contents of materials/meshes but not their id. By this
// point EditorApp has already dropped the loaded resources; here entity pointers are
// re-resolved, same as after Play/Stop. While the new resource loads, the old pointer keeps
// drawing, so the entity never disappears.
var private last_asset_generation : uint64 = 0ul

struct EditorClock : ClockTag {}

var @live editor_clock = EditorClock()

// Editor camera state that must survive a scene swap while Play owns the world. Play
// replaces the editor world with the game scene; the editor camera is editor state, not
// scene content, so it is re-created at the pose it had instead of the default one. Stop
// restores the world snapshot, which still holds the same camera.
struct private SavedEditorCamera {
    transform : Transform = Transform()
    camera : Camera = Camera()
    tag : EditorCameraTag = EditorCameraTag()
}

var private @live g_saved_editor_camera : SavedEditorCamera = SavedEditorCamera()
var private @live g_saved_editor_camera_valid : bool = false

def private OnSceneLoaded(name : string; path : string; empty : bool) {
    LogInfo("scene loaded")
    // The preview holds joint ids of the previous world; they are dead or recycled now.
    AnimationPreview::Reset()
    ResetTerrainTool()
    selected_eid = INVALID_ENTITY_ID
    UndoRedo::ClearHistory()
    if (!is_playing) {
        UndoRedo::MarkSaved()
    }

    let eid = Spawn()
    EcsSet(eid, Name(value = "Editor Camera"))
    if (is_playing && g_saved_editor_camera_valid) {
        EcsSet(eid, g_saved_editor_camera.transform)
        EcsSet(eid, g_saved_editor_camera.camera)
        EcsSet(eid, g_saved_editor_camera.tag)
    } else {
        ApplyEntityTransform(eid, float3(0.0f, 0.0f, 5.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
        EcsSet(eid, EditorCameraTag())
        EcsSet(eid, Camera())
    }

    if (empty) {
        let game_camera = Spawn()
        EcsSet(game_camera, Name(value = "Game Camera"))
        ApplyEntityTransform(game_camera, float3(0.0f, 0.0f, 5.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
        EcsSet(game_camera, Camera())
        EcsSet(game_camera, MainCameraTag())

        let dir_light = Spawn()
        EcsSet(dir_light, Name(value = "Directional Light"))
        ApplyEntityTransform(dir_light, float3(3.0f, -4.0f, 4.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
        EcsSet(dir_light, DirectionalLight())

        // A new scene has a sky like it has a sun: the node makes the atmosphere, the weather
        // and the aurora reachable in the Inspector without hiding them in a defaults table.
        let sky = Spawn()
        EcsSet(sky, Name(value = "Sky"))
        EcsSet(sky, Sky())
    }
}

//! The editor viewport camera is editor state: keep it out of the saved scene document while
//! every authored camera, with or without `MainCameraTag`, stays in it.
def private IsSavedSceneRoot(eid : EntityId) : bool {
    return !EcsHas(eid, type<EditorCameraTag>)
}

def private OnSceneUnloaded() {
    LogInfo("scene unloaded")
    AnimationPreview::Reset()
    ResetTerrainTool()
    UndoRedo::ClearHistory()
    if (!is_playing) {
        UndoRedo::MarkSaved()
    }
    selected_eid = INVALID_ENTITY_ID

    var ids : array<EntityId>
    query() $(eid : EntityId; tag : EditorCameraTag) {
        ids |> push(eid)
    }
    // Capture before the world is cleared, but only for the camera the play scene is about
    // to replace; in Edit a scene switch still starts from the default view.
    g_saved_editor_camera_valid = false
    if (is_playing) {
        query() $(eid : EntityId; transform : Transform; camera : Camera; tag : EditorCameraTag) {
            if (g_saved_editor_camera_valid) {
                return
            }
            g_saved_editor_camera.transform = transform
            g_saved_editor_camera.camera = camera
            g_saved_editor_camera.tag = tag
            g_saved_editor_camera_valid = true
        }
    }
    for (eid in ids) {
        Ecs::Destroy(eid)
    }
}

//! Where the scene's sun shadows come from: `true` for cascaded maps, `false` for a ray query
//! against the TLAS. The first entity carrying `SceneSettings` owns the switch — the same rule
//! `GetSceneSettings` follows — and a device without the ray query has maps only, so that is
//! what the menu shows there whatever the component says.
def public SunShadowsCascaded() : bool {
    if (!RayTracingAvailable()) {
        return true
    }
    var cascaded = false
    var found = false
    query() $(eid : EntityId; look : SceneSettings) {
        if (found) {
            return
        }
        found = true
        cascaded = look.csm
    }
    return cascaded
}

//! Writes the switch back to the scene. A scene without the look gets the Settings node now:
//! the switch has to own a component to be saved, and undo takes the whole creation back.
def public SetSunShadowsCascaded(cascaded : bool) {
    var target = INVALID_ENTITY_ID
    var found = false
    query() $(eid : EntityId; look : SceneSettings) {
        if (found) {
            return
        }
        found = true
        target = eid
    }

    if (target == INVALID_ENTITY_ID) {
        target = Spawn()
        ApplyEntityTransform(target, float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
        EcsSet(target, Name(value = "Scene Settings"))
        var created = SceneSettings()
        created.csm = cascaded
        EcsSet(target, created)
        UndoRedo::RecordCreated(target, "Create scene settings")
        return
    }

    UndoRedo::BeginEdit(target)
    var look = EcsGet(target, type<SceneSettings>)
    look.csm = cascaded
    EcsSet(target, look)
    UndoRedo::EndEdit()
}

[export]
def EditorStart(){
    SetInputSource()
    TimeAttach(editor_clock)
    init_quadtree_debug()
    RegisterSceneLoadedListener(@@OnSceneLoaded)
    RegisterSceneUnloadedListener(@@OnSceneUnloaded)
    RegisterSceneRootFilter(@@IsSavedSceneRoot)
    LoadEmptyScene()
    ProBuilderStart()
    PrimitivesStart()
    TerrainToolStart()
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

    UndoRedo::SetSuspended(is_playing)
    ProcessHotkeys()
    ProcessGizmoHotkeys()
    ProcessProBuilderHotkeys()
    ProcessTerrainToolHotkeys()
    UpdatePrimitives()

    if (is_playing) {
        StopProBuilder()
        StopPrimitives()
        ResetTerrainTool()
    }

    let editor_dt = TimeDelta(editor_clock)
    Move(editor_dt)
    // Before the world pass: the preview writes joint transforms, and the pass at the end of
    // this loop composes them into the frame that is about to be rendered.
    AnimationPreview::Update(editor_dt)
    SetTerrainToolFrameDelta(editor_dt)
    // The gizmo state is built before the frame is rendered; interaction happens later in
    // DrawSceneViewPort, so the next frame draws the handle the user is already dragging.
    UpdateGizmoDrawState()

    if (is_playing) {
        // GameUpdate owns the player loop and its single world transform pass.
        GameUpdate()
    } else {
        // Generated geometry (shape recipes, cables) syncs before the world pass so the frame
        // renders this update rather than the previous one.
        Procedural::Update()
        Ui::Begin()
        Ui::End()
        // Edit mode has no player loop, but the editor camera and gizmos still move the world:
        // this loop owns the one pass before render, not EngineUpdate. Nothing simulates here,
        // so the interpolation pass draws the current pose (`alpha = 1`) instead of blending.
        UpdateWorldTransforms()
        UpdateRenderTransforms(1.0f)
        var focus = float3(0.0f, 0.0f, 0.0f)
        var have_focus = false
        query() $(world : WorldTransform; camera : Camera; tag : EditorCameraTag) {
            focus = world.position
            have_focus = true
        }
        Terrain::Update(focus, have_focus)
    }
    // Edit mode has no player loop, so the editor is the one that publishes: panel and scene
    // actions reach scripts here, at the end of the frame. Play already published inside
    // GameUpdate; an empty queue makes this call a no-op.
    Ecs::DispatchScripts()
}
