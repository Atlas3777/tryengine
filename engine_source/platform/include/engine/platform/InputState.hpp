#pragma once

#include <EASTL/bitvector.h>
#include <cstdint>

#include "engine/core/Inline.hpp"

namespace tryengine::platform {

// Полностью совпадает с USB стандартом (и SDL_Scancode)
enum class Key : uint16_t {
    Unknown = 0,

    // Буквы
    A = 4,
    B = 5,
    C = 6,
    D = 7,
    E = 8,
    F = 9,
    G = 10,
    H = 11,
    I = 12,
    J = 13,
    K = 14,
    L = 15,
    M = 16,
    N = 17,
    O = 18,
    P = 19,
    Q = 20,
    R = 21,
    S = 22,
    T = 23,
    U = 24,
    V = 25,
    W = 26,
    X = 27,
    Y = 28,
    Z = 29,

    // Цифры
    Num1 = 30,
    Num2 = 31,
    Num3 = 32,
    Num4 = 33,
    Num5 = 34,
    Num6 = 35,
    Num7 = 36,
    Num8 = 37,
    Num9 = 38,
    Num0 = 39,

    // Управление
    Return = 40,
    Escape = 41,
    Backspace = 42,
    Tab = 43,
    Space = 44,
    Delete = 76,

    // F-клавиши
    F1 = 58,
    F2 = 59,
    F3 = 60,
    F4 = 61,
    F5 = 62,
    F6 = 63,
    F7 = 64,
    F8 = 65,
    F9 = 66,
    F10 = 67,
    F11 = 68,
    F12 = 69,

    // Стрелки
    Right = 79,
    Left = 80,
    Down = 81,
    Up = 82,

    // Модификаторы
    LCtrl = 224,
    LShift = 225,
    LAlt = 226,
    LGui = 227,
    RCtrl = 228,
    RShift = 229,
    RAlt = 230,
    RGui = 231,

    Count = 512  // Задает размер массива, совпадает с SDL_SCANCODE_COUNT
};

enum class Mouse : uint8_t { Left = 0, Middle = 1, Right = 2, X1 = 3, X2 = 4, Count = 5 };

struct InputState {
    static constexpr size_t kKeyCount = static_cast<size_t>(Key::Count);
    static constexpr size_t kMouseCount = static_cast<size_t>(Mouse::Count);

    InputState() : just_pressed(kKeyCount), just_released(kKeyCount) {}

    bool is_down[kKeyCount] = {false};
    //! Frame edges: one bit per key. They are rebuilt every frame, so the compact form is
    //! also the fast one to clear.
    eastl::bitvector<> just_pressed;
    eastl::bitvector<> just_released;

    TRY_INLINE bool IsDown(Key key) const {
        return is_down[static_cast<uint16_t>(key)];
    }

    TRY_INLINE bool Pressed(Key key) const {
        return just_pressed.test(static_cast<size_t>(key), false);
    }

    TRY_INLINE bool Released(Key key) const {
        return just_released.test(static_cast<size_t>(key), false);
    }

    float mouse_x = 0.0f, mouse_y = 0.0f;
    float mouse_delta_x = 0.0f, mouse_delta_y = 0.0f;
    //! Wheel notches accumulated since the last `ResetFrame`, like the motion deltas. ImGui
    //! clears its own `io.MouseWheel` at the end of its frame, so camera/zoom code that runs
    //! outside that frame (the editor camera moves in `EditorUpdate`) reads the wheel here.
    float mouse_scroll_x = 0.0f, mouse_scroll_y = 0.0f;

    bool mouse_buttons[kMouseCount] = {false};
    bool mouse_just_pressed[kMouseCount] = {false};
    bool mouse_just_released[kMouseCount] = {false};

    // Теперь принимаем Mouse вместо int
    TRY_INLINE bool IsMouseDown(Mouse button) const {
        return mouse_buttons[static_cast<int>(button)];
    }

    TRY_INLINE bool MousePressed(Mouse button) const {
        return mouse_just_pressed[static_cast<int>(button)];
    }

    TRY_INLINE bool MouseReleased(Mouse button) const {
        return mouse_just_released[static_cast<int>(button)];
    }

    void ResetFrame() {
        // clear() + resize() re-zeroes the whole word array without reallocating.
        just_pressed.clear();
        just_pressed.resize(kKeyCount);
        just_released.clear();
        just_released.resize(kKeyCount);

        for (size_t i = 0; i < kMouseCount; ++i) {
            mouse_just_pressed[i] = false;
            mouse_just_released[i] = false;
        }

        mouse_delta_x = 0.0f;
        mouse_delta_y = 0.0f;
        mouse_scroll_x = 0.0f;
        mouse_scroll_y = 0.0f;
    }
};

}  // namespace tryengine::platform