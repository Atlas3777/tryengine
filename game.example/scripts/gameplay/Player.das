options gen2
options relaxed_assign = false

module Player shared public

//! Player helpers the editor's Play mode calls directly: pausing or a screen above the game
//! hands the pointer back. Gameplay itself lives in systems over the player's components; a
//! game grows this module with its own input and camera code.

require tryengine/core/Input

def public ReleaseMouse() {
    SetMouseCaptured(false)
}
