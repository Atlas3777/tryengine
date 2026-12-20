options gen2
options relaxed_assign = false

module Game shared public

//! A starter game: one bundle, one boot load and a player loop. The engine owns the frame, the
//! engine content and the editor; a game is this file plus its content under game/.
//!
//! The cycle is: the host calls `EngineStart` (from the engine module) and `GameStart` once the
//! script context is up, then `GameUpdate` every frame. `GameStart` asks the loader for the one
//! bundle; the loader reads documents and resources, and its callback applies the scene.
//! `GameUpdate` delegates the world systems to `GameLogic.Update`, the order the benchmark
//! host calls too.
//!
//! The module requires its own files relatively (`ui/UiTheme`), because a game project is
//! addressed by its own name inside the project and by `game/` from the editor. Both forms
//! resolve to the same file once the project is copied to `game/`. The clocks are not the
//! project's: `game_clock` and its subtree live in `tryengine/core/Time`, because the host
//! resets and pauses them.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Time
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/ui/Ui
require tryengine/world/Scene

require GameLogic
require ui/UiTheme

let private kBundle : string = "game"
let private kScene : string = "sample.scene"

def private StartLoad(on_loaded : LoaderCallback) {
    if (Loader::IsActive()) {
        Loader::Abort()
    }
    var request <- LoaderRequest()
    request.AddBundle(kBundle)
    StartTask(Loader::Load(request, on_loaded))
}

def private OnWorldLoaded() {
    if (!Scene::Load(kScene)) {
        LogError(LogCategory.Gameplay, "scene '{kScene}' failed to apply")
        return
    }
    LogInfo(LogCategory.Gameplay, "scene '{kScene}' loaded")
}

def private OnUiRestored() {
    StartLoad(@@OnWorldLoaded)
}

//! Gameplay runs only when the loader is done and the game is not paused.
def private CanRun() : bool {
    if (Loader::IsActive() || Loader::IsFailed()) {
        return false
    }
    return !IsGamePaused() && TimeIsAdvancing(game_world_clock)
}

[export]
def GameStart() {
    RegisterGameTime()
    Physics::ResetFixedClock()
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(@@OnWorldLoaded)
}

//! The editor calls this after a hot reload: the world came back with the engine, the UI is
//! re-requested here. The theme is game state that a reload drops, so it is installed again
//! before the screens resolve their keys.
def public RestoreUi() {
    Physics::ResetFixedClock()
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(@@OnUiRestored)
}

[export]
def GameUpdate() {
    if (Loader::IsActive()) {
        return
    }
    // Session controls sit above the player loop: the pause key is not gameplay state.
    if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || IsGamePaused())) {
        ToggleGamePaused()
    }
    if (!CanRun()) {
        SetMouseCaptured(false)
    }
    GameLogic::Update(CanRun())
}
