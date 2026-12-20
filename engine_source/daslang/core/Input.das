options gen2
options relaxed_assign = false

module Input shared public

require tryInput public

var g_input : InputState?

def SetInputSource() {
    g_input = get_input_state()
}

//! True when the engine input source is attached by the interactive host (GameStart/EditorStart).
//! Headless scripts, tools and other non-interactive hosts run without it; every reader below is then inert.
def public HasInputSource() : bool {
    return g_input != null
}

def is_down(key : Key) : bool {
    if (g_input == null) {
        return false
    }
    return g_input.isDown[int(key)]
}

def pressed(key : Key) : bool {
    if (g_input == null) {
        return false
    }
    return input_pressed(g_input, key)
}

def released(key : Key) : bool {
    if (g_input == null) {
        return false
    }
    return input_released(g_input, key)
}

def is_mouse_down(btn : Mouse) : bool {
    if (g_input == null) {
        return false
    }
    return g_input.mouseButtons[int(btn)]
}

def mouse_pressed(btn : Mouse) : bool {
    if (g_input == null) {
        return false
    }
    return g_input.mouseJustPressed[int(btn)]
}

def mouse_released(btn : Mouse) : bool {
    if (g_input == null) {
        return false
    }
    return g_input.mouseJustReleased[int(btn)]
}

def mouse_pos() : float2 {
    if (g_input == null) {
        return float2(0.0f, 0.0f)
    }
    return float2(g_input.mouseX, g_input.mouseY)
}

def mouse_delta() : float2 {
    if (g_input == null) {
        return float2(0.0f, 0.0f)
    }
    return float2(g_input.mouseDeltaX, g_input.mouseDeltaY)
}

//! Wheel notches accumulated since this frame's events were polled, like the motion deltas.
//! ImGui's `GetIO().MouseWheel` is only valid between `NewFrame` and `EndFrame`, so code that
//! runs outside an ImGui frame — the editor camera in `EditorUpdate`, game systems — reads the
//! wheel here.
def mouse_wheel() : float {
    if (g_input == null) {
        return 0.0f
    }
    return g_input.mouseScrollY
}

//! Captures or releases the mouse: a captured mouse hides the cursor and keeps mouse_delta
//! coming from relative motion, so look controls never stop at a window edge. The game decides
//! when to call it (gameplay captures, menus and pause release). Returns false when the window
//! does not have keyboard focus, in which case the mode did not change.
def public SetMouseCaptured(captured : bool) : bool {
    if (g_input == null) {
        return false
    }
    return set_relative_mouse_mode(captured)
}
