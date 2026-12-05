options gen2
options relaxed_assign = false

//! The one message a screen sends to the game: the scene the player picked. The main menu
//! cannot import `Game` (the game imports the UI), so the request travels through the shared
//! state and the game drains it on its own frame. Covers: a request is delivered once, an
//! empty request means "nothing pending", and a second request replaces the first.

require trygame/core/GameState

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    Check(empty(GameState::TakeSceneRequest().scene), "nothing is pending before a request")

    GameState::RequestScene("main", "content/first.scene")
    let first = GameState::TakeSceneRequest()
    Check(first.bundle == "main" && first.scene == "content/first.scene",
          "the request delivers the bundle and the scene key")
    Check(empty(GameState::TakeSceneRequest().scene), "a taken request is not delivered twice")

    // A second click replaces a request the game has not drained yet.
    GameState::RequestScene("main", "content/first.scene")
    GameState::RequestScene("level2", "content/second.scene")
    let second = GameState::TakeSceneRequest()
    Check(second.bundle == "level2" && second.scene == "content/second.scene",
          "a newer request replaces the pending one")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
