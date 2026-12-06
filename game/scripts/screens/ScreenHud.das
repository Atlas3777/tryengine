options gen2
options relaxed_assign = false

module ScreenHud shared public

//! HUD: the bottom gameplay layer. It reads and writes the player's `PlayerScript` fields
//! through the handle `Player::Find` returns: the screen owns no copy of the state.

require math
require tryengine/content/Catalog
require tryengine/ecs/Ecs
require tryengine/ui/Ui
require trygame/core/GameScreens
require trygame/core/GameTime
require trygame/gameplay/Player
require trygame/screens/ScreenPause
require trygame/screens/ScreenShop
require trygame/ui/UiTheme
require trygame/ui/UiWidgets

//! Bundle of this screen; the boot request loads the same path.
let public kHudBundle : string = "hud"

// A pulse has to be requested while the node is declared: click callbacks run after the tree is
// built, and their id scope is already gone. The button sets the flag, the HUD consumes it.
var private g_pulse : bool = false

def private PhaseLabel() : string {
    if (GameTime::IsGamePaused()) {
        return "Paused"
    }
    if (GameScreens::Has(@@ScreenShop::Draw)) {
        return "Shop open"
    }
    return "Running"
}

def private HpText(p : Ref(type<PlayerScript>)) : string {
    return "{int(p.health.hp)} / {int(p.health.hp_max)}"
}

//! Pushes or removes the pause layer to match the clock flag. The flag is flipped by the pause
//! key in gameplay and by the HUD button; the layer follows it, so there is exactly one place
//! that decides when the menu is on screen.
def private SetPauseLayer(paused : bool) {
    let open = GameScreens::Has(@@ScreenPause::Draw)
    if (paused && !open) {
        GameScreens::Push(Ui::ScreenRef(build = @@ScreenPause::Draw))
    } elif (!paused && open) {
        GameScreens::Remove(@@ScreenPause::Draw)
    }
}

def private OnFire() {
    let p = Player::Find()
    if (!EcsIsAlive(p.eid)) {
        return
    }
    p.clicks := p.clicks + 1
    var health = p.health
    health.hp := min(health.hp_max, health.hp + 4.0f)
}

def private OnDamage() {
    let p = Player::Find()
    if (!EcsIsAlive(p.eid)) {
        return
    }
    p.damage_taken := p.damage_taken + 1
    var health = p.health
    health.hp := max(0.0f, health.hp - 20.0f)
    g_pulse = true
}

def private OnOpenShop() {
    GameScreens::Push(Ui::ScreenRef(build = @@ScreenShop::Draw))
}

def private OnTogglePause() {
    GameTime::ToggleGamePaused()
    SetPauseLayer(GameTime::IsGamePaused())
}

def public Draw() {
    let p = Player::Find()
    if (!EcsIsAlive(p.eid)) {
        return
    }
    var volume = p.volume
    Ui::Panel("##hud", UiTheme::kHudPanel, UiLayout(anchor = float2(0.0f, 0.0f), offset = float2(24.0f, 24.0f), spacing = 8.0f)) {
        // A texture asset drawn directly, without a material file: the screen's asset map
        // resolves the screen-local name to the asset id, the size comes from the layout.
        Ui::Row("##brand", UiStyle(), UiLayout(spacing = 10.0f)) {
            Ui::ImageTexture("##logo", Catalog::Texture("ui/logo.png"), float2(24.0f, 24.0f))
            Ui::Column("##brand_text", UiStyle(), UiLayout(spacing = 2.0f)) {
                Ui::Label("##title", "tryengine UI", UiTheme::kTitle)
                Ui::Label("##subtitle", "hud screen", UiTheme::kMuted)
            }
        }
        // Composite widgets: the health meter and the volume row also appear on the pause screen.
        UiWidgets::MeterRow("##hp", "HP", p.health.hp, p.health.hp_max, UiTheme::kHpBar, HpText(p))
        Ui::Row("##buttons", UiStyle(), UiLayout(spacing = 8.0f)) {
            Ui::Button(UiTheme::kPrimaryButton, "##fire", "Fire", @@OnFire)
            Ui::Button(UiTheme::kDangerButton, "##damage", "Take damage", @@OnDamage)
            Ui::Button(UiTheme::kQuietButton, "##shop", "Shop", @@OnOpenShop)
        }
        Ui::Row("##settings", UiStyle(), UiLayout(spacing = 8.0f)) {
            Ui::Button(UiTheme::kPrimaryButton, "##pause button", "TogglePause", @@OnTogglePause)
            Ui::Label("##paused_label", PhaseLabel(), UiTheme::kMuted)
        }
        UiWidgets::StatRow("##volume_row", "Volume", "{int(volume * 100.0f)}%")
        if (Ui::Slider("##volume", volume, 0.0f, 1.0f)) {
            p.volume := volume
        }
    }

    // anchor.x = 1 pins the widget's right edge to the parent's right edge, so the offset is
    // negative to leave a margin. anchor.y = 0 keeps it at the top.
    Ui::Label("##phase", PhaseLabel(), UiTheme::kMuted,
              UiLayout(anchor = float2(1.0f, 0.0f), offset = float2(-24.0f, 24.0f)))

    // anchor.y = 1 pins the bottom edge; the negative Y offset lifts the label off it.
    Ui::Label("##counter", "Fire {p.clicks} | Damage {p.damage_taken}",
              UiTheme::kMuted, UiLayout(anchor = float2(0.0f, 1.0f), offset = float2(24.0f, -40.0f)))

    if (g_pulse) {
        g_pulse = false
        Ui::Pulse("##hud")
    }
}

def public Show() {
    GameScreens::Show(Ui::ScreenRef(build = @@ScreenHud::Draw))
}

//! Reconciles the pause layer with the clock flag for a pause pressed outside the HUD button
//! (the Escape key is handled in gameplay).
def public SyncPause() {
    if (!GameScreens::Has(@@ScreenHud::Draw)) {
        return
    }
    SetPauseLayer(GameTime::IsGamePaused())
}
