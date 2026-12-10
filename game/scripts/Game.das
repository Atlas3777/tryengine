options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one bundle, one boot load and the player loop. `GameUpdate` handles the
//! session controls, then `input`, the fixed gameplay loop, `present` and the world
//! transform pass; the UI is declared last, after everything it presents. The fixed clock
//! and the fixed step live in physics, so a gameplay tick and a simulation step are the
//! same tick. `Schedule::Tick` runs first in that tick: a timer fire is delivered before the
//! gameplay systems it may influence.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/ecs/Ecs
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/Schedule
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Procedural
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

def private HudOnTop() : bool {
    return GameScreens::Top().build == @@ScreenHud::Draw
}

//! Gameplay runs only when the loader is done, the game clock is live, no screen covers the
//! HUD and the game is not paused.
def private CanRun() : bool {
    if (Loader::IsActive() || Loader::IsFailed()) {
        return false
    }
    return !GameTime::IsGamePaused() && HudOnTop() && TimeIsAdvancing(game_world_clock)
}

//! Session controls, above the player loop. The pause key and the mouse release do not
//! belong to gameplay systems; a screen that pauses (inventory, menu) will call the same
//! session API once the game has a dedicated input point.
def private UpdateSession() {
    if (Loader::IsActive()) {
        return
    }
    // The game pause key. It must not react to the editor's frozen clock: only a real game
    // pause may be toggled from here.
    if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || GameTime::IsGamePaused())) {
        GameTime::ToggleGamePaused()
    }
    if (!CanRun()) {
        Player::ReleaseMouse()
        Player::ClearPendingInput()
    }
}

[export]
def GameStart() {
    RegisterGameTime()
    Physics::ResetFixedClock()
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(@@OnWorldLoaded)
}

def public RestoreUi() {
    Physics::ResetFixedClock()
    StartLoad(@@OnUiRestored)
}

def private GameUiFrame() {
    ScreenHud::SyncPause()
    Ui::Frame() {
        GameScreens::Frame()
    }
    Ecs::ecs_barrier()
}

[export, profile]
def GameUpdate() {
    UpdateSession()
    // Runtime geometry: recipe components own the meshes, the game host only keeps them in sync.
    Procedural::Update()

    if (CanRun()) {
        Ecs::RunSystems("input")
        Physics::BeginFixedFrame()
        while (Physics::NextFixedStep()) {
            Schedule::Tick(Physics::kFixedStep)
            Ecs::RunSystems("fixed")
            Physics::Step()
        }
        Physics::EndFixedFrame()
        Ecs::RunSystems("present")
    }

    UpdateWorldTransforms()
    GameUiFrame()
}
