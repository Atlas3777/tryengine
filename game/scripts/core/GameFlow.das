options gen2
options relaxed_assign = false

module GameFlow shared public

//! Interim home for session controls until the game has a dedicated input layer. Loader
//! state, the pause key and the mouse release live here; `GameUpdate` only asks whether the
//! player loop may run. A screen that wants to pause (inventory, menu) should eventually
//! call the same session API instead of reaching into the loop.

require tryengine/content/Loader
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Time
require trygame/core/GameScreens
require trygame/core/GameTime
require trygame/gameplay/Player
require trygame/screens/ScreenHud

def private HudOnTop() : bool {
    return GameScreens::Top().build == @@ScreenHud::Draw
}

//! Handles the loader failure and the pause key, and releases the mouse when gameplay is not
//! running. This is the single place the game decides whether it owns the mouse for now.
def public Update() {
    if (Loader::IsFailed()) {
        LogError(LogCategory.Gameplay, "load failed: {Loader::Error()}")
        Loader::Abort()
        return
    }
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

//! Gameplay runs only when the loader is done, the game clock is live, no screen covers the
//! HUD and the game is not paused.
def public CanRun() : bool {
    if (Loader::IsActive() || Loader::IsFailed()) {
        return false
    }
    if (GameTime::IsGamePaused() || !HudOnTop() || !TimeIsAdvancing(game_world_clock)) {
        return false
    }
    return true
}
