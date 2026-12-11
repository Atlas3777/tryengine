options gen2
options relaxed_assign = false

module UiTheme shared public

//! The game theme. `Ui::SetTheme` merges it over the engine defaults, so an empty theme is the
//! default look; a game names what it wants here instead of in the screen code. A font is a
//! bundle key, not a path: `UiStyle(font = "ui/body.ttf")`, and the bundle supplies the file.

require tryengine/ui/Ui

let public kTheme = UiTheme()
