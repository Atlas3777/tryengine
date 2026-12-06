options gen2
options relaxed_assign = false

module ScreenShop shared public

//! Shop: a second layer over the HUD, on its own ids and with its own backdrop. The HUD
//! pushes it with the shop asset map; Close pops it. Buying emits a player event, so the
//! script applies the purchase and the HUD under the layer shows the new values next frame.

require tryengine/ecs/Ecs
require tryengine/ui/Ui
require trygame/core/GameScreens
require trygame/gameplay/Player
require trygame/ui/UiTheme
require trygame/ui/UiWidgets

def private OnBuyHealth() {
    query() $(p : PlayerScript) {
        emit(p.entity.eid, PlayerBuyHealth(cost = 10, amount = 25.0f))
    }
}

def private OnCloseShop() {
    GameScreens::Pop()
}

def public Draw() {
    Ui::Backdrop("##shop", UiTheme::kPauseCurtain) {
        Ui::Panel("##cart", UiTheme::kPausePanel, UiLayout(anchor = float2(0.5f, 0.5f), spacing = 12.0f)) {
            Ui::Label("##title", "Shop", UiTheme::kTitle)
            var drawn = false
            query() $(p : PlayerScript) {
                if (drawn) {
                    return
                }
                drawn = true
                UiWidgets::StatRow("##gold_row", "Gold", "{p.entity.gold}")
            }
            Ui::Row("##actions", UiStyle(), UiLayout(spacing = 8.0f)) {
                Ui::Button(UiTheme::kPrimaryButton, "##buy", "Buy health", @@OnBuyHealth)
                Ui::Button(UiTheme::kQuietButton, "##close", "Close", @@OnCloseShop)
            }
        }
    }
}
