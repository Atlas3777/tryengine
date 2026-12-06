options gen2
options relaxed_assign = false

module ReloadSession shared public

//! Editor reload session: the one piece of state a serializer cannot carry.
//!
//! The editor asks for a reload through RequestScriptReload() (button / F5). The actual
//! recompilation runs in the C++ frame loop after EditorUpdate returns, because a context
//! cannot be replaced while one of its functions is still on the stack.
//!
//! Everything that can be serialized is restored by the engine without code here:
//! * module globals marked `@live` (the clocks and their tags, the active scene, the Play
//!   snapshot, editor flags, physics attachment) carry themselves;
//! * the world and the player state (script fields are ECS components) are restored by
//!   `tryengine/ecs/LiveEcs`.
//!
//! What is left is the game's screen stack: a `ScreenRef` is a function pointer, and it does
//! not survive a new script generation. The catalog itself lives in C++, so there is no asset
//! table to carry across. This module captures whether Play was running and whether its boot
//! load had finished, then rebuilds the UI on the new context.

require TryEditor
require tryeditor/core/Editor
require tryeditor/core/EditorHotkeys
require tryengine/content/Loader
require tryengine/core/Input
require tryengine/core/Log
require tryengine/ui/Ui
require trygame/Game
require trygame/ui/UiTheme
require live_host
require daslib/archive

//! The part of the session the coordinator has to read while the old context is still alive.
struct private ReloadUiState {
    is_playing : bool
    load_pending : bool
}

let private kReloadUiKey : string = "__tryeditor_reload_ui"

//! Asks the C++ frame loop to recompile the scripts. Safe to call from a widget or a hotkey:
//! it only raises a flag, the context is swapped after the current EditorUpdate returns.
def public ReloadScripts() {
    if (!RequestScriptReload()) {
        LogError("script reload request was rejected")
    }
}

[init]
def RegisterReloadHotkey() {
    RegisterHotkey(Key.F5, @@ReloadScripts, "Reload scripts", system = true)
}

[before_reload]
def private SaveReloadUiState() {
    var state : ReloadUiState
    state.is_playing = is_playing
    state.load_pending = Loader::IsActive()
    let data <- mem_archive_save(state)
    live_store_bytes(kReloadUiKey, data)
}

[after_reload]
def private RestoreReloadUiState() {
    var data : array<uint8>
    if (!live_load_bytes(kReloadUiKey, data) || length(data) == 0) {
        LogInfo("no saved UI session; the game UI starts empty")
        return
    }

    var state : ReloadUiState
    if (!mem_archive_load(data, state, canfail = true)) {
        LogWarn("saved UI session cannot be read; the game UI starts empty")
        return
    }

    if (!state.is_playing) {
        // Edit mode declares no game UI; the next Play calls GameStart and boots the scene.
        return
    }
    // The theme is game policy, not engine state: re-install it before the screens resolve
    // their font and material keys.
    Ui::SetTheme(UiTheme::kTheme)
    if (state.load_pending) {
        // Play was reloaded before its boot load finished; the loader task died with the old
        // context, so there is no world to resume and the boot starts again.
        GameStart()
        return
    }
    // The world, the scene and the player fields are back. Only the screen stack and the
    // loader's holds are gone; Game reloads the screen bundles and shows the HUD.
    Game::RestoreUi()
}
