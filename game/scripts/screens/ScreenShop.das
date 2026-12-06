options gen2
options relaxed_assign = false

module ScreenShop shared public

//! Shop: a second layer over the HUD, on its own ids and with its own backdrop. The HUD
//! pushes it with the shop asset map; Close pops it. Buying changes the player entity, so the
//! HUD under the layer shows the new values on the next frame.

require math
require tryengine/ecs/Ecs
require tryengine/ui/Ui
require trygame/core/GameScreens
require trygame/gameplay/Player
require trygame/ui/UiTheme
require trygame/ui/UiWidgets

//! Bundle of this screen; the boot request loads the same path.
let public kShopBundle : string = "shop"

def private OnBuyHealth() {
    let p = Player::Find()
    if (!EcsIsAlive(p.eid) || p.gold < 10) {
        return
    }
    p.gold := p.gold - 10
    var health = p.health
    health.hp := min(health.hp_max, health.hp + 25.0f)
}

def private OnCloseShop() {
    GameScreens::Pop()
}

def public Draw() {
    let p = Player::Find()
    Ui::Backdrop("##shop", UiTheme::kPauseCurtain) {
        Ui::Panel("##cart", UiTheme::kPausePanel, UiLayout(anchor = float2(0.5f, 0.5f), spacing = 12.0f)) {
            Ui::Label("##title", "Shop", UiTheme::kTitle)
            if (EcsIsAlive(p.eid)) {
                UiWidgets::StatRow("##gold_row", "Gold", "{p.gold}")
            }
            Ui::Row("##actions", UiStyle(), UiLayout(spacing = 8.0f)) {
                Ui::Button(UiTheme::kPrimaryButton, "##buy", "Buy health", @@OnBuyHealth)
                Ui::Button(UiTheme::kQuietButton, "##close", "Close", @@OnCloseShop)
            }
        }
    }
}
