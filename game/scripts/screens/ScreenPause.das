options gen2
options relaxed_assign = false

module ScreenPause shared public

//! Pause menu: a layer over the HUD. `Backdrop` swallows the pointer, so the HUD underneath is
//! visible but not clickable. The layer is pushed and removed by the HUD when the clock flag
//! changes; Resume flips the flag and pops the layer, so the menu and the paused world agree.

require tryengine/ecs/Ecs
require tryengine/ui/Ui
require trygame/core/GameScreens
require trygame/core/GameTime
require trygame/gameplay/Player
require trygame/ui/UiTheme
require trygame/ui/UiWidgets

def private OnResume() {
    GameTime::ToggleGamePaused()
    GameScreens::Pop()
}

def public Draw() {
    Ui::Backdrop("##pause", UiTheme::kPauseCurtain) {
        Ui::Panel("##menu", UiTheme::kPausePanel, UiLayout(anchor = float2(0.5f, 0.5f), spacing = 12.0f)) {
            Ui::Label("##title", "Paused", UiTheme::kTitle)
            var drawn = false
            query() $(p : PlayerScript) {
                if (drawn) {
                    return
                }
                drawn = true
                let player = p.entity
                var volume = player.volume
                UiWidgets::MeterRow("##hp", "HP", player.health.hp, player.health.hp_max, UiTheme::kHpBar,
                                    "{int(player.health.hp)} / {int(player.health.hp_max)}")
                UiWidgets::StatRow("##volume_row", "Volume", "{int(volume * 100.0f)}%")
                if (Ui::Slider("##volume", volume, 0.0f, 1.0f)) {
                    player.volume := volume
                }
            }
            Ui::Button(UiTheme::kPrimaryButton, "##resume", "Resume", @@OnResume)
        }
    }
}
