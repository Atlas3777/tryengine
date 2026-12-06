options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one bundle, one boot load and the player loop. `GameUpdate` declares the UI
//! first, reads `input` once per frame, runs `fixed` and exactly one `Physics::Step` per
//! fixed tick, then `present` once per frame and one world transform pass. The fixed
//! accumulator lives in `GameTime`; physics owns its step size and has no accumulator of
//! its own.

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

var private g_fixed_clock : GameTime::FixedClock = GameTime::FixedClock()

def private ResetFixedTime() {
    GameTime::ResetFixedClock(g_fixed_clock)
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
    // Physics owns the step size and has no clock: match it to the gameplay step here. A game
    // that wants a different physics rate changes this and calls Physics::Step N times per tick.
    Physics::SetFixedStep(GameTime::kFixedStep)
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

//! Gameplay runs only when the game clock is live, no screen covers the HUD and the game is
//! not paused. The UI and the transform pass are outside this gate.
def private CanAdvanceGameplay() : bool {
    let hud_on_top = GameScreens::Top().build == @@ScreenHud::Draw
    return !GameTime::IsGamePaused() && hud_on_top && TimeIsAdvancing(game_world_clock)
}

[export, profile]
def GameUpdate() {
    // UI first: it must keep running on pause, and its events must reach the fixed loop.
    GameUiFrame()

    if (Loader::IsFailed()) {
        LogError(LogCategory.Gameplay, "load failed: {Loader::Error()}")
        Loader::Abort()
    } elif (!Loader::IsActive()) {
        // Escape is the game's pause key. Do not react while the editor clock is frozen: only
        // a real game pause may be toggled from here.
        if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || GameTime::IsGamePaused())) {
            GameTime::ToggleGamePaused()
        }
        if (!CanAdvanceGameplay()) {
            Player::ReleaseMouse()
            Player::ClearPendingInput()
        } else {
            Ecs::RunSystems("input")
            GameTime::BeginFixedFrame(g_fixed_clock, TimeDelta(game_world_clock))
            while (GameTime::NextFixedStep(g_fixed_clock)) {
                Ecs::RunSystems("fixed")
                // Physics owns the step size; one call is one fixed tick. Substepping is
                // explicit: call it more than once here and set a smaller Physics::FixedStep.
                Physics::Step()
            }
            GameTime::EndFixedFrame(g_fixed_clock)
            Ecs::RunSystems("present")
        }
    }

    // One pass per frame, after the fixed loop and the present camera, before render. Engine
    // services do not own this: the loop that owns the world does.
    UpdateWorldTransforms()
}
