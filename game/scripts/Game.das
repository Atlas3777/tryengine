options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one bundle, one boot load and a fixed gameplay loop. `GameUpdate` declares the
//! UI first, reads `input` once per frame, then runs `fixed` + `Physics::StepFixed` at
//! `GameTime::kFixedStep`; `present` runs once per frame. Both accumulators live here, not in
//! C++: the physics step has its own constant and can differ from the gameplay step.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/ecs/Ecs
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/ui/Ui
require tryengine/world/Scene
require tryUi
require trygame/core/GameScreens
require trygame/core/GameTime public
require trygame/gameplay/Body
require trygame/gameplay/Player
require trygame/screens/ScreenHud
require trygame/ui/UiTheme

let private kGameBundleName : string = "game"
let private kSceneKey : string = "new_scene.scene"

// Gameplay and physics are independent fixed steps. The gameplay step is
// `GameTime::kFixedStep`; physics can be tuned separately. The loop owns both accumulators,
// so `PhysicsWorld` only ever performs exactly one step per call.
let private kPhysicsStep : float = 1.0f / 60.0f
let private kMaxFixedSteps : int = 8
let private kMaxPhysicsSteps : int = 4

var private g_fixed_accumulator : float
var private g_physics_accumulator : float

def private ResetFixedTime() {
    g_fixed_accumulator = 0.0f
    g_physics_accumulator = 0.0f
}

def private StartLoad(on_loaded : LoaderCallback) {
    if (Loader::IsActive()) {
        Loader::Abort()
    }
    var request <- LoaderRequest()
    request.AddBundle(kGameBundleName)
    StartTask(Loader::Load(request, on_loaded))
}

def private OnWorldLoaded() {
    if (!Scene::Load(kSceneKey)) {
        LogError(LogCategory.Gameplay, "scene '{kSceneKey}' failed to apply")
        return
    }
    LogInfo(LogCategory.Gameplay, "scene '{kSceneKey}' loaded")
    ScreenHud::Show()
}

def private OnUiRestored() {
    ScreenHud::Show()
}

//! Explicit entry point, shared by the standalone game and editor Play. The scene is loaded
//! here, not by a screen: a session has one boot scene and one bundle.
[export]
def GameStart() {
    RegisterGameTime()
    ResetFixedTime()
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(@@OnWorldLoaded)
}

//! Hot reload: the world, the scene and the player state survived; only the screen stack and
//! the loader's holds did not. Reload the bundle and put the HUD back.
def public RestoreUi() {
    ResetFixedTime()
    StartLoad(@@OnUiRestored)
}

//! The UI is declared every frame on its own clock. It is called from `GameUpdate`, not from
//! C++: the host has one game entry point. Screens emit gameplay events; the barrier after
//! the frame delivers them even when gameplay is paused or a layer above the HUD is open.
def private GameUiFrame() {
    ScreenHud::SyncPause()
    Ui::Frame() {
        GameScreens::Frame()
    }
    Ecs::ecs_barrier()
}

[export, profile]
def GameUpdate() {
    // UI first: it must keep running on pause, and its events must reach the fixed loop.
    GameUiFrame()

    if (Loader::IsFailed()) {
        LogError(LogCategory.Gameplay, "load failed: {Loader::Error()}")
        Loader::Abort()
    }
    if (Loader::IsActive()) {
        return
    }
    // Escape is the game's pause key. Do not react while the editor clock is frozen: only a
    // real game pause may be toggled from here.
    if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || GameTime::IsGamePaused())) {
        GameTime::ToggleGamePaused()
    }
    if (GameTime::IsGamePaused() || GameScreens::Top().build != @@ScreenHud::Draw ||
        !TimeIsAdvancing(game_world_clock)) {
        Player::ReleaseMouse()
        return
    }

    Ecs::RunSystems("input")
    g_fixed_accumulator += TimeDelta(game_world_clock)

    var fixed_steps = 0
    while (g_fixed_accumulator >= GameTime::kFixedStep && fixed_steps < kMaxFixedSteps) {
        Ecs::RunSystems("fixed")

        g_physics_accumulator += GameTime::kFixedStep
        var physics_steps = 0
        while (g_physics_accumulator >= kPhysicsStep && physics_steps < kMaxPhysicsSteps) {
            Physics::StepFixed(kPhysicsStep)
            UpdateWorldTransforms()
            g_physics_accumulator -= kPhysicsStep
            physics_steps++
        }
        if (physics_steps == kMaxPhysicsSteps) {
            g_physics_accumulator = 0.0f
        }

        g_fixed_accumulator -= GameTime::kFixedStep
        fixed_steps++
    }
    if (fixed_steps == kMaxFixedSteps) {
        // A long stall must not turn into an unbounded catch-up spiral.
        g_fixed_accumulator = 0.0f
        g_physics_accumulator = 0.0f
    }

    Ecs::RunSystems("present")
    // The camera writes its Transform after the last physics sync; compose the world pose
    // before the render pass reads it.
    UpdateWorldTransforms()
}
