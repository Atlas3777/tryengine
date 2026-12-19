---
name: tryengine-cpp
description: 'Правила C++ в tryengine: слои и зоны ответственности, Engine/системы, Result/Error/Log, EASTL без исключений и RTTI, async, ресурсы, рендер-граф, стиль и проверка.'
---

# tryengine: C++

Читай перед правкой любого `.cpp/.hpp` и перед добавлением системы или зависимости.

## Слои

| Слой | Отвечает | Не знает |
| --- | --- | --- |
| `engine_source/core`, `async` | `Engine`, `Result`/`Error`, логи, `ScriptSystem`, `Task<T>` | Vulkan, SDL, ImGui, editor, game |
| `engine_source/platform` | окно SDL3, события, ввод, файловая система | editor, game |
| `engine_source/resources` | pak, `ResourceManager`, `AsyncFileManager`, артефакты | editor, game |
| `engine_source/graphics` | Vulkan, RenderGraph, проходы, загрузчики, UI | editor, game |
| `engine_source/physics` | Jolt, коллайдеры, контакты, рейкасты | editor, game |
| `editor` | приложение редактора, панели, импортёры | — |
| `game_client`, `bench` | приложения-потребители | — |

- Зависимости только вниз. Модуль движка не включает заголовки редактора и не спрашивает,
  кто его вызвал; место расширения даёт интерфейс/колбэк/система, настроенные наверху.
- `EditorApp::Init` / `GameApp::Init` / `BenchApp` — точки сборки. Они выбирают системы,
  политики и скрипты; ниже шаг выполняется безусловно. Вариант поведения — параметр
  конфигурации, а не `if` по вызывающему внутри оркестратора.
- `engine_core` не тянет Vulkan, SDL, ImGui: headless-сервер линкует его.
- Новая зависимость — только через `CPMAddPackage` в CMake нужной библиотеки; это
  изменение уровня сборки, согласуй.
- ECS в C++ нет: сущности и компоненты живут в daslang (`tryengine/ecs/*`). `SlotMap` и
  `TypeRegistry` в `core` — утилиты, не реестр сущностей.

## Раскладка и имена

- `<lib>/include/engine/<lib>/Name.hpp` — заголовок, `<lib>/src/Name.cpp` — реализация.
- Include от корня include-каталога: `#include "engine/core/Engine.hpp"`.
- Типы и методы — `PascalCase`, поля — `snake_case_`, свободные функции — `PascalCase`,
  константы — `UPPER_CASE` или `static constexpr`.
- `#pragma once`; forward declaration, если хватает.

## Engine и системы

```cpp
class MySystem { public: explicit MySystem(Args...); ... };

auto& system = engine.RegisterSystem<MySystem>(args...);
auto& again = engine.Get<MySystem>();       // assert, если не зарегистрирована
MySystem* maybe = engine.TryGet<MySystem>();
```

Порядок регистрации задаёт зависимости; системы получают друг друга через `engine.Get<>()`.
Регистрация — в точке сборки приложения, второго контейнера не заводи.

## Ошибки и логи

- `tryengine::Result<T>` = `std::expected<T, core::Error>`; `Error` помечен
  `[[nodiscard]]`. Возврат ошибки — `return LogAndMakeError("... {}", value);`.
- Проверяй результат явно или `TRY_ASSERT` для внутренних инвариантов; выходные параметры
  под коды ошибок не заводи.
- Логи: `LogInfo/LogWarn/LogError/LogCritical(LogCategory::X, "...")`; категория
  расширяется осознанно. Исключений нет: `Result`, ранний возврат, assert.

## EASTL и std

- Контейнеры и строки — EASTL (`eastl::vector`, `eastl::string`, `eastl::function`,
  `eastl::unique_ptr`). Не смешивай `std`-контейнеры с EASTL в одном типе.
- Из `std` разрешено то, что уже используется: `std::expected`, `std::move`,
  `std::forward`, `std::unique_ptr`, `std::source_location`, `std::format`,
  `std::chrono`, `std::atomic`.
- RTTI и исключения выключены (`-fno-rtti -fno-exceptions`): без `dynamic_cast`, `typeid`,
  `throw`, `try`.

## Async и ресурсы

- `Task<T>` и корутины; запуск — `RunAndForget(ThreadPool(), task)` или
  `RunPollable(ThreadPool(), task)` для опроса `IsReady()`/`GetResult()`.
- Переключение на главный поток — `co_await ExecutorSwitch{MainThread()};`.
- Файловый ввод-вывод — `AsyncFileManager` (io_uring), не блокируй главный поток.
  Кадровый цикл крутит `fm.Pull()`, `MainThread().Pull()`, `fm.Submit()`.
- Ассеты не читаются «как есть»: импортёр делает артефакты, `PakManager`/`ResourceManager`
  грузят по id. Файловая система — через `engine/platform/Directory.hpp` и
  `AsyncFileManager`; новый `std::filesystem` не появляется.

## Рендер и редактор

- Vulkan 1.4 напрямую: `VulkanDevice`, `VulkanSwapchain`, dynamic rendering; SDL GPU не
  используется. `RenderGraph` — узел = pass + scope; проход получает ресурсы через граф.
- ImGui — `imgui_impl_vulkan`; панели в `editor/daslang`, C++-часть в `editor/src`.
- `EditorApp` и `GameApp` конфигурируют `ScriptSystem`, `ScriptBuildSystem`,
  `EditorRender`/`GameRender`; имена `[export]`-функций (`EngineStart`, `GameStart`,
  `EngineUpdate`, `GameUpdate`, `EditorStart`, `EditorUpdate`) — контракт с C++.
- Live-хост (`DAS::LiveHost`) линкует только редактор и пробы, не игра.
- Сменил биндинг/тип для `.das` — пересобери модули в Release
  (`tools/agent/build.sh modules`).

## Стиль и проверка

- `.clang-format`: Google, 120 колонок, 4 пробела, указатель слева. `.clang-tidy`:
  `bugprone-*` + `performance-*`.
- Комментарии — по языку файла, по делу; без закомментированного кода, `print` и TODO-заглушек.
- Перед ответом — `tools/agent/verify.sh` (формат, синтакс, гейт, сюита, сборка затронутого),
  при необходимости `--tidy`.

## Грабли

- Не заводи `std::mutex`/`std::thread` там, где есть `ThreadPool`/`Task`.
- Не держи указатели на системы между кадрами, если система может быть уничтожена.
- `ScriptSystemConfig` собирается designated initializers — порядок полей не меняй.
- Не трогай `3rdparty/`, `build-*`, `.cache/`.
