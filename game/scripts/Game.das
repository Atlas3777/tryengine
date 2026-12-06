options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one bundle, one boot load and three system phases per frame:
//! `input` (keyboard/mouse -> components), `fixed` (body command -> Jolt) and `present`
//! (dirty camera). `GameUpdate` does not call gameplay methods; the systems and the script
//! reactions do.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/ecs/Ecs
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/ui/Ui
require tryengine/world/Scene
require tryResources
require tryUi
require trygame/core/GameScreens
require trygame/core/GameTime public
require trygame/gameplay/Body
require trygame/gameplay/Player
require trygame/screens/ScreenHud
require trygame/ui/UiTheme

let private kGameBundle : string = "game"
let private kSceneKey : string = "new_scene.scene"

def private StartLoad(on_loaded : LoaderCallback) {
    if (Loader::IsActive()) {
        Loader::Abort()
    }
    var request <- LoaderRequest()
    request.AddBundle(kGameBundle)
    // The base UI material is engine-owned: its path is a C++ constant, resolved to the uid
    // from the pak path table, so it is added as a ready resource instead of a document.
    request.AddResource("material", ResolveAssetPath(UiMaterialPath()))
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
    Physics::Attach(game_world_clock)
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(@@OnWorldLoaded)
}

//! Hot reload: the world, the scene and the player state survived; only the screen stack and
//! the loader's holds did not. Reload the bundle and put the HUD back.
def public RestoreUi() {
    StartLoad(@@OnUiRestored)
}

//! The UI is declared every frame on its own clock, separately from gameplay. Screens emit
//! gameplay events; the barrier after the frame delivers them even when `GameUpdate` is
//! paused or a layer above the HUD is open.
[export]
def GameUiFrame() {
    ScreenHud::SyncPause()
    Ui::Frame() {
        GameScreens::Frame()
    }
    Ecs::ecs_barrier()
}

[export, profile]
def GameUpdate() {
    if (Loader::IsFailed()) {
        LogError(LogCategory.Gameplay, "load failed: {Loader::Error()}")
        Loader::Abort()
    }
    if (Loader::IsActive()) {
        return
    }
    // Escape is the game's pause key: the pause layer follows the clock flag in GameUiFrame.
    if (pressed(Key.Escape)) {
        GameTime::ToggleGamePaused()
    }
    if (GameTime::IsGamePaused() || GameScreens::Top().build != @@ScreenHud::Draw) {
        Player::ReleaseMouse()
        return
    }
    Ecs::RunSystems("input")
    Ecs::RunSystems("fixed")
    Ecs::RunSystems("present")
}
