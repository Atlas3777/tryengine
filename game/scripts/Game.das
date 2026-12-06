options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one bundle, one boot load and the player loop. `GameUpdate` runs session flow,
//! `input`, the fixed gameplay loop, `Physics::Update` (physics owns its own timer), `present`
//! and the world transform pass; the UI is declared last, after everything it presents. The
//! fixed accumulator lives in `GameTime`, the physics timer in physics.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/ecs/Ecs
require tryengine/core/Engine
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/ui/Ui
require tryengine/world/Scene
require tryUi
require trygame/core/GameFlow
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
//! C++: the host has one game entry point. It is the last phase of the frame, so it presents
//! the world after gameplay, physics and the present camera have finished. Screens emit
//! gameplay events; the barrier after the frame delivers them to the next fixed tick.
def private GameUiFrame() {
    ScreenHud::SyncPause()
    Ui::Frame() {
        GameScreens::Frame()
    }
    Ecs::ecs_barrier()
}

[export, profile]
def GameUpdate() {
    // Session flow, loader state and controls are not part of the player loop.
    GameFlow::Update()

    if (GameFlow::CanRun()) {
        Ecs::RunSystems("input")
        GameTime::BeginFixedFrame(g_fixed_clock, TimeDelta(game_world_clock))
        while (GameTime::NextFixedStep(g_fixed_clock)) {
            Ecs::RunSystems("fixed")
        }
        GameTime::EndFixedFrame(g_fixed_clock)
        // Physics owns its fixed step, its accumulator and its catch-up limit: pass the frame
        // delta and let it decide how many simulation steps this frame needs.
        Physics::Update(TimeDelta(game_world_clock))
        Ecs::RunSystems("present")
    }

    UpdateWorldTransforms()
    // Presentation is last and only reads the finished frame.
    GameUiFrame()
}
