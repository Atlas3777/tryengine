options gen2
options relaxed_assign = false
options rtti = true

module Game shared public

//! The game: one boot load and the per-frame system sequence. Scene switching, readiness
//! flags and per-session resets are gone; the world is whatever the boot scene spawned, and
//! gameplay is `Player::Input` -> `Body::Control` -> `Player::Camera`.

require tryengine/core/AsyncTaskManager
require tryengine/content/Loader
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/world/Scene
require tryengine/ui/Ui
require tryResources
require tryUi
require trygame/core/GameScreens
require trygame/core/GameTime public
require trygame/gameplay/Body
require trygame/gameplay/Player
require trygame/screens/ScreenHud
require trygame/screens/ScreenPause
require trygame/screens/ScreenShop
require trygame/ui/UiTheme

let private kSceneBundle : string = "main"
let private kSceneKey : string = "new_scene.scene"

// The screen bundles ride in the same request as the scene: their assets and the engine UI
// material must be resident before the first HUD frame.
def private StartLoad(bundle : string; on_loaded : LoaderCallback) {
    if (Loader::IsActive()) {
        Loader::Abort()
    }
    var request <- LoaderRequest()
    if (!empty(bundle)) {
        request.AddBundle(bundle)
    }
    request.AddBundle(ScreenHud::kHudBundle)
    request.AddBundle(ScreenPause::kPauseBundle)
    request.AddBundle(ScreenShop::kShopBundle)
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
//! here, not by a screen: a session has one boot scene.
[export]
def GameStart() {
    RegisterGameTime()
    Physics::Attach(game_world_clock)
    Ui::SetTheme(UiTheme::kTheme)
    StartLoad(kSceneBundle, @@OnWorldLoaded)
}

//! Hot reload: the world, the scene and the player state survived; only the screen stack and
//! the loader's holds did not. Reload the screen bundles and put the HUD back.
def public RestoreUi() {
    StartLoad("", @@OnUiRestored)
}

//! The UI is declared every frame on its own clock, separately from gameplay. The editor
//! calls this even while the game clock is paused, so a pause menu stays alive over a frozen
//! world.
[export]
def GameUiFrame() {
    ScreenHud::SyncPause()
    Ui::Frame() {
        GameScreens::Frame()
    }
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
    Player::Input()
    Body::Control()
    Player::Camera()
}
