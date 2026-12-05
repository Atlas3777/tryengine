options gen2
options relaxed_assign = false

module ScreenMainMenu shared public

//! The main menu: one button per scene plus Exit. It is the initial screen; a scene load
//! replaces it with the HUD. `GameUi::Start` shows it after the menu bundle is ready.

require tryengine/core/Input
require tryengine/content/Loader
require tryengine/ui/Ui
require trygame/core/GameState
require trygame/ui/UiTheme

//! Bundle of this screen; the boot request loads the same path (its parent is the shared UI
//! bundle with the fonts).
let public kMenuBundle : string = "main_menu"

// The menu is the place to edit the scene list: the game knows a bundle name and a catalog key.
// `main` is the level bundle this repository ships; the player entity lives in it.
let private kNewSceneTitle : string = "New Scene"
let private kLevelBundle : string = "main"
let private kLevelScene : string = "new_scene.scene"

def private LoadNewScene() {
    GameState::RequestScene(kLevelBundle, kLevelScene)
}

// Exit is the same quit flag as closing the window: the standalone game ends, the editor closes
// too.
def private ExitGame() {
    RequestQuit()
}

def public Draw() {
    Ui::Backdrop("##menu_backdrop", UiTheme::kPauseCurtain) {
        Ui::Panel("##menu", UiTheme::kPausePanel, UiLayout(anchor = float2(0.5f, 0.5f), spacing = 12.0f)) {
            Ui::Label("##title", "Main Menu", UiTheme::kTitle)
            Ui::Label("##subtitle", "choose a scene", UiTheme::kMuted)
            Ui::Button(UiTheme::kPrimaryButton, "##scene_new", kNewSceneTitle, @@LoadNewScene)
            if (Loader::IsActive()) {
                Ui::Label("##loading", "Loading...", UiTheme::kMuted)
            }
            Ui::Button(UiTheme::kQuietButton, "##exit", "Exit", @@ExitGame)
        }
    }
}
