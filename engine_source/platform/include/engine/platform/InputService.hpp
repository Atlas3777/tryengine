#pragma once

#include <EASTL/vector.h>
#include <SDL3/SDL.h>
#include <memory>

#include "ISDLEventFilter.hpp"
#include "InputState.hpp"

namespace tryengine::platform {

inline void ProcessEvent(const SDL_Event& event, InputState& state) {
    switch (event.type) {
        case SDL_EVENT_KEY_DOWN: {
            auto key = static_cast<uint16_t>(event.key.scancode);
            if (key < static_cast<uint16_t>(Key::Count)) {
                if (!event.key.repeat)
                    state.just_pressed.set(key, true);
                state.is_down[key] = true;
            }
            break;
        }

        case SDL_EVENT_KEY_UP: {
            auto key = static_cast<uint16_t>(event.key.scancode);
            if (key < static_cast<uint16_t>(Key::Count)) {
                state.just_released.set(key, true);
                state.is_down[key] = false;
            }
            break;
        }

        case SDL_EVENT_MOUSE_MOTION: {
            state.mouse_x = event.motion.x;
            state.mouse_y = event.motion.y;
            state.mouse_delta_x += event.motion.xrel;
            state.mouse_delta_y += event.motion.yrel;
            break;
        }

        case SDL_EVENT_MOUSE_BUTTON_DOWN: {
            int btnIdx = event.button.button - 1;
            if (btnIdx >= 0 && btnIdx < static_cast<int>(Mouse::Count)) {
                if (!state.mouse_buttons[btnIdx])
                    state.mouse_just_pressed[btnIdx] = true;
                state.mouse_buttons[btnIdx] = true;
            }
            break;
        }

        case SDL_EVENT_MOUSE_BUTTON_UP: {
            int btnIdx = event.button.button - 1;
            if (btnIdx >= 0 && btnIdx < static_cast<int>(Mouse::Count)) {
                state.mouse_just_released[btnIdx] = true;
                state.mouse_buttons[btnIdx] = false;
            }
            break;
        }

        case SDL_EVENT_MOUSE_WHEEL: {
            // The wheel is input, not decoration: ImGui gets the same event through its filter,
            // but its `io.MouseWheel` only lives inside its own frame, and the editor camera
            // runs outside it. `InputService` keeps the notches for the whole frame.
            state.mouse_scroll_x += event.wheel.x;
            state.mouse_scroll_y += event.wheel.y;
            break;
        }
    }
}

class InputService {
public:
    template <typename T, typename... Args>
    T& CreateFilter(Args&&... args) {
        auto filter = std::make_unique<T>(std::forward<Args>(args)...);
        T& ref = *filter;
        filters_.push_back(std::move(filter));
        return ref;
    }

    void PollEvents() {
        input_state_.ResetFrame();

        SDL_Event event;
        while (SDL_PollEvent(&event)) {
            bool handled = false;
            for (auto& filter : filters_) {
                if (filter->OnSDLEvent(event)) {
                    handled = true;
                    break;  // Фильтр (например ImGui) забрал событие себе
                }
            }

            if (handled)
                continue;

            if (event.type == SDL_EVENT_QUIT) {
                // The click on the window's close button is also a quit request. The host
                // consumes `close_requested_` to give the scripts a chance to veto it (the
                // editor asks about unsaved changes); `CancelQuit` then clears the request.
                close_requested_ = true;
                quit_requested_ = true;
                continue;
            }

            ProcessEvent(event, input_state_);
        }
    }

    [[nodiscard]] bool IsQuitRequested() const noexcept {
        return quit_requested_;
    }

    //! True once since the last `ClearCloseRequest`: the user asked to close the window. A
    //! host that wants a confirmation workflow checks this right after `PollEvents` and calls
    //! `CancelQuit` from the script side while the dialog is open.
    [[nodiscard]] bool IsCloseRequested() const noexcept {
        return close_requested_;
    }

    void ClearCloseRequest() noexcept {
        close_requested_ = false;
    }

    //! Withdraws a quit request, including the one SDL produced for the window close button.
    void CancelQuit() noexcept {
        quit_requested_ = false;
    }

    //! Просит цикл приложения завершиться — то же, что закрытие окна. Кнопка выхода в
    //! игровом меню; оба цикла (EditorApp и GameApp) проверяют IsQuitRequested().
    void RequestQuit() noexcept {
        quit_requested_ = true;
    }

    //! Относительный режим мыши: курсор скрыт, движение приходит только в mouse_delta.
    //! Включает/выключает сама игра; окно берётся по фокусу клавиатуры. Возвращает false,
    //! если окна в фокусе нет или SDL отказал (тогда режим не изменился).
    bool SetRelativeMouseMode(bool enabled) {
        SDL_Window* window = SDL_GetKeyboardFocus();
        if (window == nullptr)
            return false;
        if (!SDL_SetWindowRelativeMouseMode(window, enabled))
            return false;
        relative_mouse_mode_ = enabled;
        return true;
    }

    //! Действующий относительный режим. Редактор по нему выключает мышь ImGui, пока игра
    //! захватила курсор: иначе скрытый курсор продолжает наводиться на панели.
    [[nodiscard]] bool IsRelativeMouseMode() const noexcept {
        return relative_mouse_mode_;
    }

    [[nodiscard]] InputState& GetState() noexcept {
        return input_state_;
    }

private:
    InputState input_state_;
    eastl::vector<std::unique_ptr<ISDLEventFilter>> filters_;
    bool quit_requested_ = false;
    bool close_requested_ = false;
    bool relative_mouse_mode_ = false;
};

}  // namespace tryengine::platform