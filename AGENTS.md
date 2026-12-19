# AGENTS.md

Правила для AI-агентов, работающих в этом репозитории. Файл загружается автоматически в
начале каждой сессии, если рабочий каталог внутри чекаута. Держи его коротким: подробности
по задачам лежат в `.dsh/skills/` и подгружаются по запросу через инструмент `skill`.

## 1. Что это

`tryengine` — небольшой 3D-движок на C++23. Рендер — Vulkan 1.4 напрямую (volk,
vk-bootstrap, VMA, dynamic rendering), окно и ввод — SDL3, интерфейс
редактора — ImGui с Vulkan backend. ECS — `tryengine/ecs/Ecs` внутри daslang: типизированные архетипы,
сущности и компоненты живут в скриптах. Игровая и редакторская логика написана на daslang 0.6.5.
Ассеты препроцессируются в собственные бинарные артефакты. Платформа разработки — Fedora
Linux; сборка — CMake + Ninja с GCC 15, `ccache` и `mold`.
Разделение и между C++ и Daslang такое же как в Unity с С++ и C#.
На Daslang вся игровая логика и редактор. C++ низкоуровневая прослойка.

## 2. Раскладка

| Путь | Содержимое |
| --- | --- |
| `engine_source/core` | `Engine` (реестр систем), `Result`/`Error`, логи, `ScriptSystem`, script pak, `SlotMap`/`TypeRegistry` |
| `engine_source/graphics` | `VulkanDevice`, `VulkanSwapchain`, `RenderGraph`, проходы, загрузчики, игровой UI (`UiPass`/`UiSystem`); биндинги `tryRenderer`, `tryResources`, `tryUi` (`src/Module_Renderer.cpp`, `Module_Resources.cpp`, `Module_Ui.cpp`) |
| `engine_source/platform` | окно SDL3, события, `InputService`, SDL-фильтры; биндинг `tryInput` (`src/Module_Input.cpp`) |
| `engine_source/resources` | загрузка pak/артефактов, `ResourceManager`, `AsyncFileManager` (io_uring), загрузчики; биндинг `tryAsyncFile` (`src/Module_AsyncFileManager.cpp`) |
| `engine_source/async` | корутины `Task<T>`, пул потоков и главный исполнитель, pollable-хендлы |
| `engine_source/physics` | `PhysicsWorld` на Jolt Physics: тела, примитивные коллайдеры, heightfield террейна, рейкасты, контакты, debug-линии (по умолчанию выключены); биндинг `tryPhysics` (`src/Module_Physics.cpp`); ECS-компоненты `RigidBody`/`*Collider`, runtime-компонент `PhysicsBody` и синхронизация с ними — `engine_source/daslang/physics/Physics.das` |
| `engine_source/daslang` | исходники API движка для `.das` (`require tryengine/...`): `core/`, `ecs/`, `content/`, `world/`, `render/`, `physics/`, `ui/`, `inspect/` |
| `editor/src`, `editor/include` | приложение редактора, панели ImGui, импортеры (glTF, Slang, текстуры), asset pipeline, `Module_TryEditor` |
| `editor/daslang` | редакторские скрипты (`require tryeditor/...`): `EntryPoint.das` остаётся в корне, остальное — `core/` и `panels/{assets,build,scene,debug}/` |
| `game_client` | рантайм-приложение (читает `./script_pak`, `.das` не компилирует) |
| `bench` | приложение бенчмарка: те же системы, что у `game_client`, скрипт сцены читается с диска; прогон запускает `tools/bench.sh` |
| `game_server` | headless-заглушка; в сборку пока не добавлена |
| `game/` | **проект игры, а не часть движка**: свой репозиторий, движок его не отслеживает (`.gitignore`). Логика (`scripts/`), контент, шейдеры, артефакты. Шаблон — `game.example/`, копируется в `game/` при развёртывании |
| `engine_content` | поставляемый с движком контент: `assets`, `shaders`, `shader_modules` и их артефакты |
| `modules/` | по папке на daslang-модуль: дескриптор `.das_module` (в git) и собранный `.shared_module` |
| `build-debug`, `build-release` | каталоги сборки CMake (генерируются) |
| `tools/agent/`, `tools/tests/`, `.dsh/skills/` | скрипты для агентов, headless-сюита `.das`, скиллы |
| `cmake/`, `3rdparty/` | кеш пакетов CPM и CMake-обвязка (кеш не редактировать) |

## 3. Сборка

Только две конфигурации: `build-debug` (Debug) и `build-release` (Release). Они делят кеш
исходников CPM в `3rdparty/` и кеш `ccache`.

```bash
tools/agent/build.sh editor                 # Debug-редактор (по умолчанию)
tools/agent/build.sh game_client --release  # Release-клиент
tools/agent/build.sh modules                # модули-биндинги daslang, всегда Release
tools/agent/build.sh all                    # editor + game_client в одной конфигурации
```

Вручную один таргет:

```bash
cmake --build build-debug --target editor -j "$(nproc)"
```

Жёсткие правила:

- Используй `cmake --build <каталог> --target <таргет>`. .
- Не создавай третью конфигурацию и не удаляй, не переноси и не перенастраивай две
  существующие. Не передавай `-D` в существующий каталог сборки, если задача не про саму
  сборку.
- Никогда не редактируй `3rdparty/` (общий кеш исходников CPM) и ничего внутри
  `build-*`.
- Бинарники лежат в `<каталог>/bin/editor` и `<каталог>/bin/game_client`. Запускать их
  нужно из корня репозитория: `project.das_project`, `script_pak`, `bundles/`,
  `game/artifacts` открываются по относительным путям. Оба приложения GUI и требуют
  дисплей; headless-режима нет.
- Агентские сборки используют локальный для workspace кеш `ccache` (`.cache/ccache`),
  потому что песочница не может писать в `~/.cache/ccache`. Первая сборка с пустым
  кешем компилирует всё; расположение меняется через `TRY_CCACHE_DIR`, параллелизм — через
  `TRY_JOBS` (по умолчанию `nproc`, но не больше 8).

### Модули-биндинги daslang (`das_modules`)

- Один C++-модуль = один файл = одна shared-библиотека
  `modules/<имя модуля>/<имя модуля>.shared_module`. Файл лежит в том слое, чьи типы он
  отдаёт в скрипт: `engine_source/platform/src/Module_Input.cpp`,
  `engine_source/resources/src/Module_AsyncFileManager.cpp`,
  `engine_source/graphics/src/Module_Renderer.cpp` и `Module_Resources.cpp`,
  `engine_source/physics/src/Module_Physics.cpp`, `editor/src/Module_TryEditor.cpp`,
  `editor/terrain/src/Module_TryTerrainEditor.cpp` (редакторский слой террейна),
  `engine_source/core/src/Module_Log.cpp` (журнал — тип ядра).
- Рядом с библиотекой лежит дескриптор `modules/<имя>/.das_module`: daslang читает его для
  `-load_module` и при скане `modules/`, поэтому дескриптор **хранится в git**.
- Цели CMake заводит `tryengine_add_das_module()` (`cmake/DasModule.cmake`):
  `tryRenderer_shared`, `tryResources_shared`, `tryInput_shared`, `tryAsyncFile_shared`,
  `tryeditor_shared`, `tryPhysics_shared`, `tryUi_shared`, `tryLog_shared`,
  `tryTerrainEditor_shared`; агрегат для всех — `das_modules` (`tools/agent/build.sh modules`).
- Live-хост — не наш модуль, а `liblibDasModuleLiveHost.a` из SDK: target `DAS::LiveHost`.
  Его линкуют и регистрируют статически только редактор и пробники; игра — нет (см. §6).
  Динамическую копию из `<dasroot>/modules` ScriptSystem запрещает (`disabled_modules`),
  иначе в процессе две копии live-хоста с разными хранилищами и флагами.
- Собирай их **только в Release**. Обе конфигурации пишут один и тот же файл
  `modules/<имя>/<имя>.shared_module`; Debug-сборка затирает Release-модуль, и редактор с
  CLI начинают грузить debug-бинарник.
- В приложениях те же `.cpp` линкуются статически (`engine_graphics`/`editor_core`), модули
  регистрируются через `DECLARE_MODULE`/`PULL_MODULE` в
  `engine_source/core/include/engine/core/GameScriptSetup.hpp` и
  `editor/include/editor/EditorScriptSetup.hpp`. Shared-копии нужны внешнему daslang: CLI-гейту
  и редактору скриптов.
- Пересобирай модули после правок файла модуля, setup-файлов и любого `addExtern` /
  регистрации типов, видимых из `.das`.
- Новый модуль: файл `Module_X.cpp`, вызов `tryengine_add_das_module()` в CMake,
  `modules/<имя>/.das_module` с `register_dynamic_module`, `DECLARE_MODULE`/`PULL_MODULE` в
  setup-файлах и имя каталога в `DAS_MODULES` (`tools/agent/env.sh`).
- `.shared_module` и `.das_module.manifest` генерируются и не хранятся в git. После
  свежего клона один раз запусти `tools/agent/build.sh modules`.

### Сборка с ASAN

Отдельный каталог `build-asan` (он в `.gitignore`) — для поиска порчи памяти; `build-debug` и
`build-release` не трогает:

```bash
cmake -S . -B build-asan -G Ninja -DCMAKE_BUILD_TYPE=Debug \
      -DCMAKE_EXPORT_COMPILE_COMMANDS=ON -DUSE_ASAN=ON \
      -DCMAKE_CXX_FLAGS="-fsanitize-recover=address" -DCMAKE_C_FLAGS="-fsanitize-recover=address"
cmake --build build-asan --target editor -j 8
```

`-fsanitize-recover=address` не даёт ASAN умереть на первом найденном чтении: он печатает
ошибку и идёт дальше, пока не дойдёт до той, из-за которой затеян поиск.

Драйвер NVIDIA под ASAN не создаёт устройство: ASAN резервирует диапазоны адресов, и
`vkCreateDevice` возвращает ошибку. Рабочий запуск — только такой:

```bash
setarch "$(uname -m)" -R env \
  ASAN_OPTIONS=detect_leaks=0:protect_shadow_gap=0:halt_on_error=0 \
  LD_LIBRARY_PATH=/tmp/fakengx ./build-asan/bin/editor > logs/asan.log 2>&1
```

- `setarch -R` — без рандомизации адресов, иначе устройство не создаётся;
- `protect_shadow_gap=0` — разрешает драйверу маппиться в «зазор» раскладки ASAN;
- `detect_leaks=0` — приложение течёт по построению, отчёты об утечках только мешают;
- `LD_LIBRARY_PATH` на каталог с пустышкой `libnvidia-ngx.so.1` выключает NGX, иначе в лог идёт
  шум из драйверной библиотеки.

Подавления в ASAN от GCC не помогут: поддерживаются только `interceptor_*`, `odr_violation` и
`alloc_dealloc_mismatch`, `global-buffer-overflow` подавить нельзя — ради этого и нужен
`-fsanitize-recover`.

## 4. Проверка изменений

Единая точка входа:

```bash
tools/agent/verify.sh            # формат + синтаксис + гейт .das + сюита + сборка затронутых таргетов
tools/agent/verify.sh --fast     # без сборки
tools/agent/verify.sh --tidy     # ещё и clang-tidy по изменённым translation unit
tools/agent/test.sh              # только headless-сюита поведения .das
```

### Гейт `.das`

```bash
daslang -dry-run \
  -project project.das_project \
  -load_module "$PWD/modules/tryRenderer" \
  -load_module "$PWD/modules/tryResources" \
  -load_module "$PWD/modules/tryInput" \
  -load_module "$PWD/modules/tryAsyncFile" \
  -load_module "$PWD/modules/tryeditor" \
  -load_module "$PWD/modules/tryPhysics" \
  -load_module "$PWD/modules/tryUi" \
  -load_module "$PWD/modules/tryLog" \
  -load_module "$PWD/modules/tryTerrainEditor" \
  -load_module /opt/daslang/modules/dasLLVM \
  -load_module /opt/daslang/modules/dasLiveHost \
  <файл.das>
```

Почему важен каждый флаг:

- `-project project.das_project` резолвит пути модулей `tryengine/`, `tryeditor/`,
  `game/`, `imgui/`, `llvm/`, `daslib/`; без него проект не компилируется вообще.
- `-load_module` всё равно нужен: нативные модули (`tryInput`, `tryRenderer`, ...)
  регистрируются дескрипторами `modules/<имя>/.das_module`, и без них `-project` даёт
  `error[20605] missing prerequisite 'tryInput'`. Список каталогов живёт в `DAS_MODULES`
  (`tools/agent/env.sh`) — добавляешь модуль, добавь его и туда.
- `/opt/daslang/modules/dasLLVM` нужен потому, что `engine_source/daslang/core/Engine.das`
  требует `daslib/just_in_time`; без модуля LLVM симуляция падает с
  `LLVM JIT: the emitter module llvm/daslib/llvm_macro did not load`.
- `/opt/daslang/modules/dasLiveHost` нужен, потому что сгенерированный `@live`-код зовёт
  `live_store_bytes`/`live_load_bytes`. С явными `-load_module` CLI не подхватывает
  SDK-модули сам, поэтому live-хост перечислен рядом с LLVM.
- `-dry-run` компилирует и симулирует (строже, чем `-compile-only`), но не выполняет код.
- Линт **не выключай**: редактор компилирует с ним, и `-no-lint` однажды скрыл
  `error[30264] type expression result is used` на `type<T>`; `type<T>` — no-storage тег,
  его можно передать, но нельзя читать.
- Проверяй и код возврата, **и** наличие `error[` в выводе: daslang умеет печатать ошибки
  и завершаться с кодом 0.
- Файлы с `//! expect: compile-error` — негативные тесты сюиты: гейт их пропускает, а
  `test.sh` проверяет, что компилятор действительно печатает `error[`.
- `daslang -tool lint <файл>` не видит нативные модули этого проекта (печатает
  `SKIP ... missing prerequisite`), а `-project` ломает сам инструмент lint. Линтуй через
  MCP-инструмент или пропускай линт.

### Сюита поведения `.das`

`tools/agent/test.sh` прогоняет `tools/tests/*.das` — headless-проверки слоя daslang (ECS,
transform pass, префабы, сцены, undo). Гейт компиляции проверяет, что исходники собираются;
сюита — что поведение верно, поэтому она запускает программу, а не `-dry-run`.

- Каждый тест — самостоятельный процесс: глобальное состояние ECS/Time/AssetCache не
  протекает между тестами, и файл можно запустить руками тем же гейтом.
- Тест печатает `FAIL: <что>` и возвращает из `main` 0 при успехе и ненулевой код при
  провале; окончательное решение принимает раннер по коду возврата и выводу.
- Нештатное ожидаемое поведение объявляется первой строкой
  `//! expect: panic|exception|compile-error` (по умолчанию `pass`).
- Запуск: `tools/agent/test.sh [имя ...]`, `--list`, `-j N`, `-v`; логи в
  `tools/agent/.tmp/tests/`. Нужны собранные `modules/`, как и гейту.
- Новый тест кладётся в `tools/tests/<тема>.das`; раннер находит его сам.
- Сюита не знает про игру: тестовые ассеты (мета-файлы, сцена, префаб) лежат в
  `tools/tests/fixtures/` и принадлежат тесту. Тест, которому нужен файл, читает фикстуру, а
  не `game/` — иначе `test.sh` перестаёт работать на чекауте без проекта игры. Тестов,
  требующих `require game/...`, в движке нет: игровая логика проверяется в проекте игры.

### `script_pak`

`game_client` не компилирует скрипты: он грузит `./script_pak`. Пак собирается в окне
`BuildSettings` редактора (`Build Scripts` / `Z`) в корень выбранной папки билда, рядом с
`bundles/`; тест-компиляция — `Test Compile Scripts` / `X`. Правка `.das` не попадёт в игру,
пока пак не пересобран в GUI. `tools/agent/editor-check.sh` запускает редактор с таймаутом и
ищет в консоли `error[`; он компилирует те же исходники, что и CLI-гейт, но требует дисплей.

## 5. Правила C++

- Точка входа: EditorApp/GameApp. Читай их, прежде чем что-то добавить/изменить.
- Движок пишется как надоб моделей. Editor и Game - потребители. Они конфигурируют модули.
- Модули не должны знать об Editor! Они должны просто давать место для расширения, куда
  editor можешь вписаться.
- Исключения и RTTI отключены (`-fno-rtti -fno-exceptions`). Не добавляй `throw`, `try`
  и `dynamic_cast`.
- Контейнеры и строки — из EASTL (`eastl::vector`, `eastl::string`, ...). `std`
  используется только там, где уже есть (`std::expected`, `std::unique_ptr`, `std::move`).
- Ошибки — значения: `tryengine::Result<T>` (`std::expected<T, core::Error>`), `LogError`,
  `LogInfo`, `TRY_ASSERT`, `TRY_INLINE`, `LogAndMakeError`. Не добавляй выходные параметры
  под коды ошибок.
- Системы: объяви класс, зарегистрируй через `engine.RegisterSystem<T>(args...)`, доставай
  через `engine.Get<T>()`. Поля — `snake_case_`, методы и типы — `PascalCase`, свободные
  функции — `PascalCase`.
- ECS в C++ нет: сущности и компоненты живут в daslang (`tryengine/ecs/Ecs`). `SlotMap` и `TypeRegistry` в
  `core` — утилиты, а не реестр сущностей.
- Заголовки лежат в `<lib>/include/engine/<lib>/*.hpp`, исходники — в `<lib>/src/*.cpp`,
  include пишется как `"engine/core/Engine.hpp"`.
- `engine_core` не должен зависеть от Vulkan, SDL и ImGui: headless-сервер линкует его.
- Файловая система — только через слой платформы: `engine/platform/Directory.hpp`
  (`ReadDirectory`, `Walk`, `CreateDirectories`) и `AsyncFileManager` для ввода-вывода.
  `std::filesystem` в новом коде не появляется. Ресурсы видят платформенные заголовки через
  interface-цель `engine::platform_api` (реализацию окна и ввода она не втягивает), поэтому
  ОС-примитивы заводятся в `engine_source/platform`, а не в `resources`. Оставшиеся
  исключения — `LogFileSink`, `ProfilerLog` (mtime файлов) и `ShaderCompilerSystem`
  (пути Slang) — технический долг, а не пример для подражания.
- Стиль принудительный: `.clang-format` (Google, 120 колонок, 4 пробела, указатель слева) и
  `.clang-tidy` (bugprone и performance, readability отключён).

## 6. Правила daslang

- Синтаксис gen2 (фигурные скобки). Новые файлы начинаются с `options gen2` и `options relaxed_assign = false`;
- Дженерики выводятся из **значений**: `def f(a : auto(T); b : T)` связывает типы, а
  тип без значения передаётся тегом `type<T>` (`has(e, type<Health>)`). В gen2 аргумент
  типа — обычный аргумент: `get(e, type<T>)`; запись `foo<T>(...)` — gen1-синтаксис,
  конвертер переписывает его в `foo(type<T>, ...)`, в новом коде так не писать.
  Пользовательские type-выражения (`Ref(type<Transform>)`) делаются через
  `[type_macro]`/`[typemacro_function]`/`[template_structure]` из
  `daslib/typemacro_boost`, не через `[type_function]`.
  Внутри generic-библиотеки вызовы пользовательских перегрузок (writer, clone, `==`,
  хук компонента) идут через `_::`: без префикса резолвится модуль определения, и
  перегрузка вызывающего модуля не находится (так уже сделаны `:=` и `delete`).
- **`var name : T` для value-типов — копия.** Запись в такой параметр не доходит до
  вызывающего и теряется тихо (строки, числа, `EntityId`); выходной параметр объявляется
  `var name : T&` (`var out_eid : EntityId&`). Структуры и массивы, наоборот, с голым `var`
  уже передаются по ссылке — одна и та же форма для разных типов ведёт себя по-разному,
  поэтому строковый «выход» без `&` — всегда ошибка. На этом сломался
  `AssetCache::TakeText`: документ читался, а его текст не доходил до разбора, и каждая
  сцена рапортовала пустой документ. Правило держит `tools/tests/value_param.das`.
- Язык `.das` — английский, включая комментарии и строки интерфейса (см. §7).
- Резолвинг модулей — `project.das_project` → `module_get`: `tryengine/...` указывает на
  `engine_source/daslang`, `tryeditor/...` — на `editor/daslang`, `game/...` — на
  `game/scripts`, плюс `imgui/`, `llvm/`, `daslib/`, `live/`. `DAS_PAK_ROOT` абсолютный.
  Модуль можно класть в подпапку любой глубины (`game/screens/ScreenHud`): имя модуля —
  последний сегмент пути, его же объявляет `module <имя>` в файле. Глубина не ограничена,
  но имена модулей общие на программу: два `Widgets.das` в разных папках — конфликт.
- Точки входа — `[export] def Name()`; C++ вызывает их через
  `ScriptSystem::InvokeFunctionFast<"Name">()`/`InvokeFunctionSafe<"Name">()`, поэтому
  переименование молча ломает C++ сторону. Имя — template-параметр, поиск функции в
  таблице кешируется до смены поколения контекста.
- Горячая перезагрузка компилирует новое поколение в отдельной `ModuleGroup` со свежим
  `FileAccess` и AST-кешем: иначе daScript переиспользует старые модули и правка не видна.
- Первая загрузка и горячая перезагрузка компилируются на `ThreadPool` через
  `ScriptSystemConfig::post_background`. Пока идёт компиляция, `ScriptSystem::IsReady()` ложно,
  и вызовы скриптов отклоняются: компилятор daScript не потокобезопасен. Экран
  загрузки/ошибки рисует C++ (ImGui в редакторе, fallback `UiPass` с точками в игре), а не
  скрипт. Оверлею `UiPass` нужен базовый материал UI: в игре его приносит boot-запрос
  бандла после компиляции, поэтому на время JIT окно пустое, а ошибка компиляции остаётся
  только в `logs/`. Первая неудачная загрузка запирает скрипты
  (`ScriptStatus::Failed`), но процесс
  не перезапускается: оверлей редактора и F5 зовут `RetryMainScriptAsync`, который читает
  файлы заново. Неудачная перезагрузка оставляет старое поколение рабочим, но
  `ScriptsHealthy()` запрещает Play до успешного F5. Длительности компиляции/симуляции и
  готовность приложения пишутся в лог категории `Script`.
- `daScriptEnvironment` — thread-local. Пул-воркер обязан привязать окружение, созданное
  на главном потоке (`getBound`/`exchangeBound`), и завести `ReuseCacheGuard` на время
  компиляции; без этого `compileDaScript` падает в `AstSerializer` ещё до разбора первого
  модуля. Новое окружение на воркере не создавай: модули проекта и генерация должны
  остаться в том же реестре, что и у главного потока.
- `@live` — аннотация upstream live-хоста (`live/live_vars`), своей реализации нет. Модуль,
  который её использует, требует **оба** модуля под guard'ом:
  `require ?live_host live_host` и `require ?live_host live/live_vars`. Guard — сам
  `live_host`: в редакторе/гейте/пробниках он есть, в игре нет, и там `@live` остаётся
  просто аргументом аннотации (infer-проход и хуки не появляются). Требуются оба, потому
  что сгенерированные хуки зовут `live_store_bytes`/`live_load_bytes`, а `require` не
  транзитивен. Хуки `__before_reload_live_vars`/`__after_reload_live_vars` ScriptSystem
  находит по префиксу; формат ключа и хеш выражения инициализатора — upstream: значение
  переживает перезагрузку, смена дефолта в коде отбрасывает старое. `@live` на `let` —
  ошибка компиляции.
- Live-хост — модуль SDK `liblibDasModuleLiveHost.a`: imported target `DAS::LiveHost`
  (`engine_source/core/CMakeLists.txt`). Его линкуют **только редактор** (editor_core) и
  пробники; `editor_core` регистрирует `Module_LiveHost` статически, игра — нет: в
  `GameScriptSetup.hpp` живого хоста нет, `game_client` его не линкует, а guarded require
  в скриптах игры просто пропускается. `ScriptSystem` запрещает динамическую копию из
  `<dasroot>/modules` (`disabled_modules`) в обоих хостах: в редакторе иначе было бы две
  копии с разными хранилищами и флагами.
- Пак игры всё равно собирается в процессе редактора, где live-хост есть, поэтому
  `live_vars` и его зависимости могут попасть в `script_pak`; игра их не компилирует
  (guard пропускает). Если это станет важно, для `BuildPak` заводится отдельный
  `project_*.das_project` без маппинга `live/`.
- Скриптовые флаги live-хоста ставит редактор через `engine/core/LiveHost.hpp`
  (`extern "C"` из SDK): `is_reload` — в начале перезагрузки (`ScriptReload`), счётчик
  поколений и `get_last_error` — по её завершении. Поэтому `is_reload()` под редактором
  ведёт себя как под `daslang-live`; хранилище — SDK (`live_store_bytes`/`live_load_bytes`).
- Что помечено `@live`: массив `clocks` и `root_clock` в `Time` и **каждый** тег клока
  (`editor_clock`, `game_clock`/`game_world_clock`/`game_ui_clock`, клок `Ui`, клок физики);
  игровые теги и `RegisterGameTime`/`IsGamePaused`/`ToggleGamePaused` живут там же, в
  `tryengine/core/Time`: `game_clock` сбрасывает и останавливает хост (Play), а
  `game_world_clock` читает игра — две копии тега были бы двумя слотами одного массива;
  `Scene::active_scene` и `scene_context`; снимок Play
  (`g_saved_world`/`g_saved_chunks`/`g_saved_scene`/`g_saved_selected_eid` в `PlayMode.das`); `is_playing`,
  `is_paused`, `selected_eid`. Игровое состояние — поля `[Script] PlayerScript` и
  компоненты `Health`/`BodyInput`/`CameraInput`: это ECS, его переносит `LiveEcs`, а не
  `@live`.
  Тег клока — индекс в массиве `clocks`, поэтому
  восстанавливать его без массива нельзя: слот укажет в чужой клок. `active_scene`
  специально НЕ перезахватывает ресурсы: держания прошлого поколения не освобождались, и
  `ApplyState` в reload-хуке больше не нужен.
- Мир ECS (архетипы, байты компонентов и side-table строк/массивов) — это глобал
  `Ecs::g_ecs` плюс таблицы объявляющих модулей, `@live` на них не поставить. Их сохраняет
  `tryengine/ecs/LiveEcs` (`engine_source/daslang/ecs/LiveEcs.das`, требуется из
  `editor/daslang/EntryPoint.das`; в игру не входит) в то же хранилище live-хоста:
  `[before_reload]` кладёт `ecs_snapshot()` и чанки side-table
  (`Ecs::SaveStateChunks`), `[after_reload]` делает `ecs_restore` + `LoadStateChunks` и
  `Model::ClearRefs`/`Model::ReapplyPointers` (сырые указатели после снимка невалидны).
  Игра об этом не знает. `PlayMode` использует те же чанки для Play/Stop.
- `editor/daslang/core/ReloadSession.das` — только координатор того, что сериализовать нельзя:
  стек экранов игры (`ScreenRef` = указатель на функцию; каталог имён живёт в C++ и
  reload переживает). До свапа он пишет в то же хранилище `is_playing` и `load_pending`
  (`Loader::IsActive()`), после свапа зовёт `GameStart`, если boot-загрузка
  не успела, иначе `Game::RestoreUi`. Тему не ставит: это политика игры, и она
  переустанавливается в `RestoreUi`. Мир, сцена, ECS-куча, выделение и режим Play через
  него не идут.
- Мир физики — C++ (Jolt), он переживает перезагрузку. Таймер и константы физики живут в
  `Physics.das`: `kFixedStep`, `FixedClock`, `BeginFixedFrame`/`NextFixedStep`/
  `EndFixedFrame`. Аккумулятор берёт дельту из физического клока, а не из
  `game_world_clock`; игра на каждом тике зовёт `Physics::Step()`, и
  `PhysicsWorld::Step(dt)` делает ровно один шаг. `Physics::ResetFixedClock()` сбрасывает
  аккумулятор и подцепляет клок к руту.
- ECS — `tryengine/ecs/Ecs` (`engine_source/daslang/ecs/Ecs.das`): типизированные архетипы, компонент
  адресуется **хэшем типа**, а не именем. Идентичность компонента — структура: `[Component]`
  делает структуру компонентом и генерирует всё, что нужно слоям выше (хелперы спавн-плана,
  текст, строка каталога для Inspector). Имена `%ecs`/`DecsSerializable`/`EntitySet` удалены
  вместе с DECS; `ecs4`-эксперимент влит в движок. Подробности дизайна — `engine_source/daslang/ECS.md`.
  - `[Component]` (`tryengine/ecs/EcsMacros`): флаги `hidden` (Inspector не рисует, «Add component»
    не предлагает) и `transient` (сцена/префаб не пишут и не читают), `on_instantiate`.
    GC-владеющий компонент (string/array/table) живёт не в архетипе, а в типизированной
    side-table модуля, который его объявил; `EcsHas/EcsGet/EcsSet/EcsAdd/EcsRemove/EcsEnsure`
    сами маршрутизируют по виду хранения.
  - `[Script]` — приватная логика на сущности: каждое поле данных становится отдельным
    компонентом `<Script>__field`, `self.field` не компилируется; `Attach/Detach/HasScript/
    Save/Load` и `MakeRef(eid, type<T>)` — сгенерированы. `[uses]`, `[on(Event)]`,
    `[on_pair]`, `[on_change]` — рядом.
  - `[Relationship]` — flecs-подобная пара `(Rel, target)`; встроенные `ChildOf` (иерархия:
    `ParentOf/ChildrenOf/AddChild/MoveChild/ChildIndexIn/DepthOf/ForEachDescendant`), `IsA`,
    `Prefab`. Иерархия — это связь, а не компонент `Relationship`.
  - Системы: `[system] def F(eid : EntityId; h : Health; g : Guard)` — аргументы и есть
    запрос (компоненты, скрипты по маркеру, один `Pair`). Макрос добавляет нуль-аргументную
    перегрузку с тем же именем, и её вызывают явно: `Body::ControlBody()`. Ни фаз, ни
    реестра, ни `after`/`before`: порядок — порядок строк вызывающего, каденция — цикл, в
    который вызов попал. `query()` — то же самое в теле функции;
    `return` внутри тела — «пропустить строку», не выход из функции. `REQUIRE_NOT(A, B)`
    в начале тела `query()`/автовыведенной системы исключает сущности с этими
    компонентами — это терм архетипа, а не проверка на каждую строку.
  - Текст сцен и префабов — только `tryengine/ecs/EcsIO`: `ReadTemplate(text)` ->
    `Ecs::EcsTemplate` (план спавна) -> `SpawnTemplate`; обратно `WriteTemplate(root, kind,
    name)`/`WriteTemplateRoots`/`WriteNode`. ConfigFormat — транспорт, сцена/префаб его не
    читают. Зависимости (меши/материалы) отдаёт тот же reader: `ReadTemplateDeps`.
    Невалидный файл не паникует: `TakeReadError()`.
  - Каталог компонентов для редактора — `g_ecs_catalog` (`EcsComponentInfo`: `name/hash/kind/
    addable/hidden/transient/add/remove/has/copy/read/write/schema`). Inspector рисует по
    `read`+`schema`, «Add component» — по `addable`. Схему полей даёт `tryengine/inspect/Inspect`
    (`InspectField`, `CollectInspectFields`).
  - Живой мир: `ecs_snapshot`/`ecs_restore` (самоописывающий: ключи, типы, страйды, байты) +
    чанки GC side-table (`Ecs::SaveStateChunks`/`LoadStateChunks`, `EcsStateChunk`).
    `tryengine/ecs/LiveEcs` использует их для hot reload, `PlayMode` — для Play/Stop.
    Сырые указатели (`MeshRef`/`MaterialRef`) после восстановления сбрасываются и резолвятся
    заново (`Model::ClearRefs` + `Model::ReapplyPointers`).
  - Компоненты движка — `engine_source/daslang/ecs/Types.das`: `Transform` (авторский),
    `WorldTransform` (**отдельный тип**, производный, hidden+transient), `Name`,
    `ModelRender`, `MeshScale`, `Camera`, `PointLight`, `EditorCameraTag`; физика — в
    `Physics.das` (`RigidBody`, коллайдеры, `CharacterController`, `ConstantForce`,
    runtime `PhysicsBody`/`CharacterBody`). Компоненты игры — `game/scripts/gameplay`:
    `Health` и transient `CameraInput` (`Player.das`), transient `BodyInput` (`Body.das`),
    поля `[Script] PlayerScript`.
  - Проход преобразований — `tryengine/ecs/TransformSystem` обходит `ChildOf` от корней
    (`ParentOf(eid) == ECS_NULL_ENTITY` или родитель без `Transform`), родитель всегда
    компонируется раньше ребёнка. `UpdateWorldTransformsFor(eid)` — то же для поддерева.
    Рядом с `WorldTransform` заводится `PrevWorldTransform` — поза предыдущего логического
    кадра, тоже hidden+transient.
  - Интерполяция рендера — `tryengine/ecs/Interpolation`, второй явный проход кадра
    (`UpdateRenderTransforms(alpha)`), парный к `UpdateWorldTransforms`. Концы интерполяции —
    две **логические** позы, шаг друг от друга: `PrevWorldTransform` снимается
    `SnapshotPrevWorldTransforms` внутри fixed-цикла, перед тиком (в этот момент
    `WorldTransform` ещё держит позу прошлого шага), а `WorldTransform` составляет
    `UpdateWorldTransforms` после тика. `alpha` — доля шага в аккумуляторе
    (`Physics::FixedAlpha()`).
    Порядок — контракт вызовающего:
    ```
    UpdateWorldTransforms()                    // кадр начинается с чистой позы
    while (Physics::NextFixedStep()) {
        SnapshotPrevWorldTransforms()          // prev = поза, которую тик собирается заменить
        <gameplay, Physics::Step()>
        UpdateWorldTransforms()                // world = новая поза
    }
    UpdateRenderTransforms(Physics::FixedAlpha())
    ```
    Блендинг идёт внутрь `WorldTransform`, поэтому Render, скиннинг, записинг и игровая
    камера читают один тип; следующий кадр перетирает блендинг через
    `UpdateWorldTransforms`, и поза снова чистая. `alpha = 1` рисует текущую позу (так
    делает редактор в Edit, где никто не симулирует).
    Снимать `prev` раз в кадр, из самого прохода, нельзя: на кадре без тика он становится
    равен текущей позе, блендинг вырождается в тождество, и объект стоит весь шаг, а потом
    прыгает на целый шаг — ровно та лестница, от которой интерполяция и заводилась. Держит
    `tools/tests/interpolation.das` (60 Гц тики против 400 Гц кадров).
    Камера, которую двигает геймплей, наследует сглаженную позу тела: свой `Transform` она
    получает раз в кадр, концы её блендинга совпадают, и лишнего запаздывания нет.
- Префабы: `tryengine/world/Prefab.das` — `Prefab::Spawn("props/sword.prefab", origin)`
  синхронный cache-hit и `EntityId`; читает префаб только `Loader::Load`. Префаб — это
  `Ecs::EcsTemplate`, сцена компилируется в ту же форму, отдельного формата нет.
  `Prefab::BuildPrefabTextFromEntity` обнуляет позицию корня (спавн ставит его в `origin`).
  Сцена и префаб могут инстанцировать другой префаб: поле узла `prefab: u64` — uid документа.
  Спавн разворачивает его, компоненты узла становятся оверрайдами корня, transient-компонент
  `PrefabInstance` помнит ссылку, а капчур пишет ссылку и не спускается в поддерево инстанса,
  поэтому сохранение сцены не дублирует содержимое префаба. Лоадер ставит такие документы в
  очередь по uid, вложенность рекурсивна. Импортируемый артефакт (дроп
  модели) и чанк пака спавнятся плоско: на непакованный документ сцена ссылаться не может.
- Сцены: `tryengine/world/Scene.das` — `Scene::Load(key)` (каталог) или `Scene::LoadPath(path)`
  (редактор) применяет готовый шаблон из `AssetCache`
  (не читает диск и не ждёт), `Scene::SaveSceneAsync` пишет `WriteTemplateRoots` всех
  корней, `UnloadActiveScene` делает `ecs_reset`. Активная сцена держит refcount'ы
  мешей/материалов, которые собрал reader. Загрузка заканчивается
  `Ecs::DispatchScripts()` внутри `LoadById`: скрипты сцены стартуют (`[on_attach]`) до
  возврата из `Load`, вызывающему диспатчить не нужно.

- Игровой UI: `tryengine/ui/Ui` (`engine_source/daslang/ui/Ui.das` + `UiTypes.das`) и нативный
  `tryUi` (`engine_source/graphics/src/Module_Ui.cpp`). Дерево retained: живёт между кадрами в
  daslang, но объявляется каждый кадр, узлы находятся по 64-битному id. Layout, состояния и
  анимации — в скриптах; геометрию строит C++ (`UiPass`), скрипт отдаёт только команды через
  `[export] get_ui_draw_cmds`. Звук наведения/нажатия — событие (`Ui::OnSound`), не
  воспроизведение: аудио-подсистемы в движке нет. Полный контракт — `engine_source/daslang/UI.md`.
- Слои UI: виджеты-примитивы (`tryengine/ui/Ui`, повторяются), составные виджеты игры
  (`game/scripts/ui/UiWidgets.das`: функция с id-параметром, без своего состояния и цветов),
  тема (`game/scripts/ui/UiTheme.das`: дефолтный `UiStyle` на вид + именованные стили, ставится
  явно `Ui::SetTheme` в `GameStart`, не из `[init]`) и экраны: **по файлу на экран**
  (`ScreenHud.das`, `ScreenPause.das`, `ScreenShop.das`), функция
  `def public Draw()`. Ни реестра, ни имён, ни `[init]`: движковый
  `Ui::ScreenStack` хранит `ScreenRef` (указатель на функцию), а
  `GameScreens.das` — политика поверх стека (`Show`/`Push`/`Pop`/`Has` по указателю).
  Состояние экранов — поля `PlayerScript` на сущности игрока: экран получает handle
  обычным `query() $(p : PlayerScript)` и читает/пишет через `p.entity`, своей копии не
  держит. Действия уходят событиями (`PlayerFire`/`PlayerDamage`/`PlayerBuyHealth`), их
  применяют `[on(...)]`-методы скрипта. У одинакового локального id в двух слоях разные
  узлы: `Screen` подмешивает в id номер слоя.
  Новые стили и цвета добавляются в тему, а не в разметку.
- Поток игры живёт в `Game.das`: `GameStart` регистрирует время, ставит тему и запускает
  один boot-запрос бандла `game`; callback применяет `Scene::Load("new_scene.scene")` и
  зовёт `ScreenHud::Show()`. Сцен не переключаем: меню и `RequestScene` удалены.
  `GameUpdate` начинается с `UpdateSession`: загрузчик, клавиша паузы и мышь живут в
  `Game.das`, выше цикла. Если `CanRun()`, кадр идёт так: `Player::ReadPlayerInput()` раз в
  кадр, fixed-цикл `Physics::BeginFixedFrame`/`NextFixedStep`/`EndFixedFrame` с
  `Body::ControlBody()` и `Physics::Step()` на каждом тике, затем
  `Player::UpdatePlayerCamera()`.
  Тик кончается `UpdateWorldTransforms` (см. «Интерполяция рендера»), затем
  `UpdateRenderTransforms(Physics::FixedAlpha())` и **последним** `GameUiFrame`: UI —
  представление, он читает уже готовый кадр. `Ecs::DispatchScripts()` в конце `GameUiFrame`
  доставит события экранов следующему fixed-тику.
  `UpdateSession` — временное место для контролов, пока у игры нет отдельной точки ввода.
- `EngineUpdate` — сервисный тик хоста, а не player loop: `TimeTick` и `tick_async_tasks`,
  без ECS, физики, UI и прохода поз. Он нужен и редактору в Edit, и экрану загрузки,
  поэтому игра его не заменяет. Player loop игры — `GameUpdate`, редактора —
  `EditorUpdate`; `UpdateWorldTransforms` вызывает тот цикл, который владеет миром
  (Edit — `EditorUpdate` раз в кадр, Play — `GameUpdate` ещё и после каждого тика).
- UI — часть `GameUpdate`, а не отдельная точка входа C++: `game_client` вызывает
  `EngineUpdate` → `GameUpdate`, редактор в Play зовёт `GameUpdate` каждый кадр, в том
  числе на своей `Pause` (UI живёт на своём клоке, fixed-цикл стоит). UI объявляется
  **последним**, после gameplay, физики, `present` и прохода поз. В Edit игра не
  запущена: панели **Screens** больше нет, редактор объявляет пустой UI-кадр
  (`Ui::Begin/End`), чтобы на вьюпорте не остался HUD от прошлого Play. Точки
  `GameUpdate`, `Ui::Frame`, `Ui::Begin/End`, `get_ui_draw_cmds` — контракт с C++:
  переименование ломает молча.
- Стек экранов — механизм в движке (`Ui::ScreenStack`: `Show`/`Push`/`Pop`/`Remove`/`Draw`
  по `ScreenRef`), политика — в игре (`GameScreens.das`). Экземпляр стека один и живёт в
  игре; порядок массива = порядок отрисовки, номер слоя входит в id узлов. Модальные окна
  рисуются через `Ui::Backdrop` — полноэкранный слой, который забирает указатель, иначе
  нижний слой кликается сквозь окно.
- Шрифт игрового UI — импортируемый ассет `.ttf` в `game/assets/fonts`; `FontImporter` печёт
  SDF-атлас в `FontBinary`. Шрифт объявляется в бандле `game` (`assets` с `path`), а стиль
  ссылается на него ключом: `UiStyle(font = "ui/body.ttf")`; без ключа в стиле шрифт не
  грузится. UI резолвит ключ через `tryengine/content/Catalog` (C++, один на процесс).
  Базовый материал UI — обычный ассет бандла `game` (`ui/ui.mat`); `UiConfig.material_key`
  — его ключ каталога, и загрузчик ставит материал в очередь вместе с остальными ассетами.
  См. `game/assets/fonts/README.md`.
- Текстуры игрового UI: экран называет виртуальный путь —
  `Ui::ImageTexture("##logo", Catalog::Texture("ui/logo.png"), size)`. Бандл
  (`game/bundles/game.bundle`) хранит `ключ -> path`; `TextureImporter`
  (`.png`/`.jpg`/`.jpeg`) печёт `TextureBinary` по настройкам из `.meta` (`format`,
  `generate_mips`, `max_size`, `filter`, `wrap`); сборка кладёт текстуру в пак этого бандла.
  Настройки импорта — **Import Settings**, **Reimport**; проверка —
  `tools/agent/texture-probe.sh`; см. `game/assets/ui/README.md`.
- Текст контента читается только через `tryengine/content/Assets.das`: в игре документ приезжает
  чанком пака и адресуется uid, в редакторе — loose-файлом и путём, который редактор сам
  переводит в uid (`Assets::IdOf`/`RegisterPath`). Игровой код путей не называет: бандл
  приносит документы, а имена даёт каталог. Прямой `daslib/fio`/`FileReader` в игровой
  логике запрещён.
- Общий слой документов: `tryengine/content/Content.das`. Здесь живут путь по виду документа
  (`DocumentKind.Scene/Prefab`), stem, `Find` через `Assets::Exists` и зависимость
  `Dependencies`. Бандлов в рантайме нет: `.bundle` разбирает сборщик, а имена живут в
  `tryengine/content/Catalog`. `Content` документы не кеширует: готовые значения живут в
  `tryengine/content/AssetCache.das`.
- `tryengine/content/AssetCache.das` — один кеш на все виды документов: общая ledger-таблица по
  uid (`state`, `deps`, запрос текста) плюс типизированная `table<uint64; T?>` в модуле вида.
  Вид сам объявляет публичные `Request`/`Advance`/`Cancel` и владеет своей таблицей;
  реестра видов и строкового диспетчера нет, загрузчик называет виды явно. Поэтому новый
  вид = таблица значений + compile-функция + три точки входа + явная ветка в Loader, и
  забытый вид — ошибка компиляции, а не молчаливый `kind is not registered`.
- Префабы: см. пункт «Префабы» в разделе ECS выше; отдельного формата у префаба нет.
- Бандлы: `game/bundles/<имя>.bundle` — **вход сборки**, не рантайм-документ
  (`version = 1`, `name`, `requires`, `documents: {key, path}[]`, `assets: {key, path}[]`).
  `BuildSystem` собирает ровно `<имя>.pak` в `<build>/bundles/`, оттуда его монтирует
  `PakManager`. `requires` — имена бандлов (DAG, специального корня нет). Адрес бандла — имя;
  каталог имён едет в паке. Резолв — `tryengine/content/Catalog` (`key` или `bundle::key`): внутри
  иерархии ребёнок перекрывает родителя, несвязанные бандлы с одним ключом — ошибка,
  требующая скоупа. Экран не носит карту: `Catalog::Texture("ui/logo.png")` и
  `UiStyle(font = "ui/body.ttf")` бьют в один каталог. У проекта один бандл —
  `game/bundles/game.bundle`; отдельные бандлы на экран/меню вводятся только тогда, когда
  загрузка реально долгая. Сборка поднимает общие ресурсы к ближайшему общему предку; если
  его нет — ошибка. Файлы пишет окно **Bundles** (`editor/daslang/panels/build/BundleWindow.das`):
  дроп ассета из Asset Browser даёт запись `key` (путь от корня домена, с расширением) и
  `path` (`game/...`). Имя бандла — это имя файла и имя пака, поэтому только буквы, цифры,
  `_`, `-`; `.uid` рядом с бандлом — ошибка (сборка падает, Play и окно пишут в лог).
- `Game.das` — игра, точка входа и player loop. `GameStart` ставит время и тему, затем
  одним `LoaderRequest` грузит единственный бандл `game`; `OnWorldLoaded` применяет сцену
  и показывает HUD. У игры нет ни флага готовности, ни запроса сцены: «загружаемся» — это
  `Loader::IsActive()`. `GameUpdate` сначала зовёт `UpdateSession`, затем при `CanRun`
  запускает `Player::ReadPlayerInput` (клавиатура/мышь -> `ActionState` -> `BodyInput`/
  `CameraInput`) раз в кадр, fixed-цикл с `Body::ControlBody` (`BodyInput` ->
  Jolt) и `Physics::Step()` на каждом тике, затем `Player::UpdatePlayerCamera` (
  тело и pitch -> камера, каждый кадр). Потом один
  `UpdateWorldTransforms` и последним `GameUiFrame`. Пауза и экран над HUD fixed-цикл не
  запускают, но UI объявляется всегда. Камера не держит dirty-флаг: запись того же значения
  не считается изменением, а лишний компонент и `[on_change]` только добавляли boilerplate.
  Ни загрузчик, ни `Scene::Load`/`Prefab::Spawn` не читают диск.
  После горячей перезагрузки координатор (`editor/daslang/core/ReloadSession.das`) зовёт
  `Game::RestoreUi`: игра перечитывает бандлы и заново показывает HUD, мир, сцена и поля
  `PlayerScript` уже восстановлены движком.
  `Game.das` требует `tryengine/core/Engine` (C++-хост зовёт `EngineStart`/`EngineUpdate`:
  `TimeInit`, `TimeTick`, async-задачи) и `tryengine/render/Render` (экспорты игрового
  рендера); ни то, ни другое не тянет live-хост.
- `tryengine/content/Loader.das` — `Loader::Load(request, callback)` это `[async]`-задача,
  которую запускают через `StartTask`. Пока она идёт, `GetProgress(LoadPhase.Prefabs)` /
  `GetProgress(LoadPhase.Scenes)` отдают `float2(done, total)` по каждой фазе отдельно
  (`10/26` и т.п.), `PhaseName(phase)` — имя, `CurrentItem()` — путь документа, который
  грузится сейчас: этого хватает экрану загрузки. Фаза — свойство работы в очереди, а не
  состояние машины: `NextPhase` не сканирует имена видов. Callback вызывается один раз на `Ready`;
  после его возврата загрузчик сам делает `Finish` и освобождает ссылки. При ошибке
  callback не вызывается, фаза остаётся `Failed`, доступны `IsFailed()`/`Error()`.
  `GameApp::Init` ничего не прогревает: только `bundles/` и `script_pak`. В редакторе Play
  тот же путь; `PlayMode.BeginPlay` зовёт `ReloadLooseBundles()` (C++ разбирает
  `game/bundles/*.bundle`), `EndPlay` делает `Loader::Abort`, а задача `Load` завершается
  по своему поколению. Запрос типизирован (`AddBundle(name)`; редакторская форма —
  `AddDocument(kind, id)`); отдельной формы `AddResource` нет: всё, что нужно игре,
  приходит из каталога бандла. Четыре ресурсных вида (mesh/material/texture/font)
  обслуживает одна таблица операций в Loader: «где запрашивается текстура» — одно место.
  Callback не получает таблицы: после `Ready` каталог уже виден, а документы лежат в
  `AssetCache`. `Content::Dependencies` несёт
  prefabs/meshes/materials/textures/fonts. Рантайм берёт ссылки только через `Hold*` (refcount без I/O):
  сцена, префаб и UI не могут начать чтение с диска — это делает только Loader.
- Камера — часть сцены: `test.scene` содержит свою `Camera`, игровой код её двигает, а не
  создаёт и не чинит отсутствующую. `Scene::Load(key)` не принимает callback: успех —
  это `bool`, а scene-specific setup идёт сразу после него. Применение сцены синхронно и
  ничего не парсит: `Scene::Load` создаёт мир из готового набора, а не из документа.
  Асинхронность есть только в `Loader::Load`; редакторские открытие сцены и drop префаба
  тоже идут через него (у загрузчика есть форма `Load(request)` без callback: caller
  дожидается задачи и читает кеш сам). `tryengine/startup`
  автоматически не загружается. Подробности — `engine_source/daslang/LOADER.md`.
- Журнал — один на C++ и скрипты: нативные `LogInfo`/`LogWarn`/`LogError`/`LogCritical`/
  `LogTrace` модуля `tryLog` (доступны через `tryengine/core/Log`) повторяют C++
  `LogInfo` и компанию; категория — второй, необязательный аргумент (`LogCategory.Physics`),
  по умолчанию `Script`. Запись идёт в консоль, в кольца `LogHistory` (окно **Log** в
  редакторе) и в `logs/engine-<дата>.log`; файл открыт до выхода, поэтому `tail -f` видит
  строки сразу. Консоль и файл пишут уровни от Info (`ILogSink::min_level`), Trace
  остаётся только в кольцах и в окне включается чекбоксом Trace; флаг `--log-trace`
  (editor, game_client, bench) включает Trace во все sink'и. `LogTrace` — для
  подробностей вроде записи каждого артефакта. Окно фильтрует по важности и категории
  масками в C++, кнопка Clear чистит только кольцо (файл — история запуска). Источник
  скриптовой строки — место вызова в скрипте, так что окно и файл для обоих языков
  адресуют одно и то же место.
- Колец два, по времени жизни: `Session` — весь запуск (старт движка, редактор и все Play
  подряд), `Play` — текущая игровая сессия. Sink пишет в оба, пока Play идёт, а `PlayMode`
  открывает и закрывает сессию (`Log::BeginPlaySession`/`EndPlaySession`, буферы чистятся на
  обоих концах), поэтому Play не вытесняет стартовые строки движка и не копится между
  запусками. Окно читает выбранный буфер (`Log::SetBuffer(LogBuffer.Session/Play)`) и само
  следует за границей Play; файл один на запуск и хранит метки начала/конца сессии.
- Строки в `.das` движка, редактора и игры пишутся только через `tryengine/core/Log`: `print`
  выводит в stdout daScript мимо кольца и файла, поэтому в этих слоях его нет. `print`
  остаётся в `tools/tests` и `tools/agent`, где stdout — интерфейс программы.
- Форматирование: `das-fmt --verify` (или `das-fmt` для перезаписи). Линт: MCP `lint`.

## 7. Стиль кода

- **Чем меньше кода, тем лучше.** Пиши элегантный код, решающий конкретную задачу. Не
  заводи инфраструктуру, абстракции и «запасные» ветки ради вторичной детали или на
  всякий случай.
- В C++ комментарии пишутся по-русски: подстраивайся под файл, который правишь, а не
  переключай его язык.
- В Daslang — только английский: комментарии, строки интерфейса, имена. Правило жёсткое:
  ни одного русского слова в `.das`.
- Не оставляй закомментированный код, отладочные принты и TODO-заглушки.
- Следуй уже существующему слою и паттерну; перед изобретением параллельного механизма
  поищи по репозиторию.
- Подробные соглашения: `.dsh/skills/tryengine-cpp/SKILL.md` и
  `.dsh/skills/tryengine-daslang/SKILL.md`.
- Неочевидные детали конкретного каталога — в его `AGENTS.md`
  (`engine_source/graphics/AGENTS.md`, `editor/AGENTS.md`). После задачи с подтверждением
  дописывай туда только долговечные выводы, а не пересказ диффа.

## 8. Границы

Никогда не изменяй и не коммить: `3rdparty/`, `build-*/`, `.idea/`,
`script_pak`, `content/`, `engine_content/artifacts`, `game/`,
`*.shared_module`, `*.das_module.manifest`, `.cache/`.

Никогда не запускай: `git push --force`, `git reset --hard` в общей ветке, `rm -rf` вне
генерируемых каталогов, `cmake -B` по существующему каталогу сборки, форматтер по всему
репозиторию как попутное изменение.

Git: работай в `agent/<задача>`, коммиты делай мелкими и включай только изменённые файлы.
Без попутных рефакторингов, массового переформатирования, обновлений зависимостей и
несвязанных чисток. Не коммить в `main`, если пользователь не попросил. Комиты пиши в
Conventional стиле на английском языке.

Остановись и спроси, если: эхо архитектурного решения для выходит за рамки задачи, 
задача требует новой зависимости, правки `CMakeLists.txt`, переименования 
публичного API или `[export]`-функции, либо результат нельзя проверить командами выше.

## 9. Определение готовности

1. `tools/agent/verify.sh` завершился с кодом 0, либо отчёт объясняет, какой шаг не
   применим. Сюита поведения входит в `verify.sh`; отдельно её гоняют
   `tools/agent/test.sh`.
2. `git status --short` показывает только те файлы, которые ты собирался изменить.
3. В отчёте указано, что изменено, какие команды запускались и что **не** проверено (GUI,
   вывод GPU, `script_pak`, всё, что требует дисплея).
4. Если правки `.das` должны попасть в game client, скажи, что `script_pak` нужно
   пересобрать в редакторе (`BuildSettings` → `Build Scripts` / `Z`) в папку билда.
5. Профилирование — **отдельный шаг, а не часть фичи**. Закончив заметную по стоимости
   работу (новый проход, панель, импортёр, система), скажи, какие зоны появились и что
   записывать; снимает и запускает `tools/prof-report.sh` человек, агент разбирает вывод.
   Для сравнительных прогонов («стало быстрее?») агент запускает `tools/bench.sh` через
   MCP-сервер `tryengine-bench` (§10): он живёт вне песочницы и видит GPU, а из
   bash-песочницы цифры не берут. GUI-редактор агент сам не запускает. Зону ставь там же,
   где делаешь работу: без неё цена новой фичи повиснет на корне кадра и её никто не
   увидит. Подробности — `.dsh/skills/tryengine-profile/SKILL.md`.

## 10. Инструменты

- `tools/agent/` — `doctor.sh` (проверка окружения), `build.sh`, `das-check.sh`,
  `editor-check.sh`, `fmt.sh`, `tidy.sh`, `verify.sh`, `test.sh` (headless-сюита поведения
  `.das`), `ui-smoke.sh` (headless-виджеты UI, тема, режим превью), `undo-probe.sh`
  (история undo/redo на мире DECS без GUI), `log-probe.sh`
  (файловый sink, кольца журнала, фильтр и Clear без GUI), `shader-probe.sh` (компиляция
  шейдеров и их модулей через настоящий `ShaderCompilerSystem`, без GUI), `gltf-probe.sh`
  (поворот корней модели в Z-up и `.meta` модели через кодек импортёра, без GUI),
  `mesh-probe.sh` (заголовок, границы, индексы и намотка committed примитивов
  `editor/assets/meshes` через `MeshBinary::Unpack`, без GUI),
  `deps-probe.sh` (что сборка видит в сцене/префабе: меш `ModelRender` и клип-артефакт
  `Skeleton`, тем же обходом, что и `BuildSystem`, без GUI),
  `raycast-probe.sh` (луч по настоящему `PhysicsWorld`: геометрия попадания, сенсоры,
  игнор-тело и привязка `RaycastHit`, без GUI),
  `script-reload-probe.sh` (настоящий `ScriptSystem`: `@live`, хуки, клоки и `is_reload()`
  после подмены поколения, без GUI), `live-probe.sh` (`@live` переживает перезагрузку под
  настоящим `daslang-live`: файловый вотчер `live/live_watch` + правка файла).
- `tools/tests/` — сама сюита: по файлу на тему, каждый тест — самостоятельная программа.
  Соглашения о `Check`, коде возврата и `//! expect:` — в §4.
- `tools/prof-report.sh [file.tryprof]` — отчёт по кадр-логу (по умолчанию самый свежий из
  `logs/`): длительность и перцентили кадра, таблица зон по суммарному и по **собственному**
  времени (без детей), самые медленные кадры с их содержимым. Собирает `tools/prof_report.cpp`
  по требованию в `tools/agent/.tmp` и читает файл **тем же** `Profiler::ImportLog`, что и
  редактор, поэтому отчёт — ещё и проверка файла. В сборку не входит.
- `.dsh/skills/` — `tryengine-build`, `tryengine-daslang`, `tryengine-cpp`,
  `tryengine-profile` (модель кадра, как поставить замер, как записать и прочитать кадр-лог),
  `daslang` (язык: копия апстримного `skills/daslang` из `GaijinEntertainment/daScript`).
- `tools/bench.sh` — бенчмарк кадра. Отдельное приложение
  `bench/` (цель `bench`, бинарник `<build>/bin/bench`) конфигурирует те же системы, что
  `game_client`, но читает `tools/bench/EntryPoint.das` прямо с диска (пак и `script_pak` не
  нужны); сцена собирается из примитивов `editor/assets`. По умолчанию прогон идёт
  **в реальном времени, как у игрока**: vsync выключен, кадры не ограничены, физика
  продвигается своим фиксированным клоком (до `kMaxFixedSteps` шагов на кадр), поза рендера
  интерполируется по `Physics::FixedAlpha()`, а окно меряется настенными секундами — поэтому
  `--seconds 20` значит 20 с прогона, а кадров получается столько, сколько успела машина.
  Печатает средний fps, 1% и 0.1% low, p95/p99/max, разбор кадра по фазам (дети корня плюс
  `outside the phases` складываются в 100%) и топ зон по собственному времени; `--save` кладёт
  базу для сравнения следующих прогонов. `--frames N` включает фиксированный режим: один шаг
  физики на кадр, окно в кадрах — работа на любой машине одинаковая (это для A/B, кадр-лога и
  `--video`), но экран идёт ускоренно, и fps оттуда — не игроцкий. Сцена — функция шагов
  симуляции (спавн, камера, форма кучи на шаге N), а не времени кадра, поэтому сравнимы оба
  режима.
  Сцена одна и не называется: земля, бассейн 8×8 м, кубик или шар каждый шаг симуляции до
  `--bodies`, кольцо `--lights` источников и солнце. Тела всегда падают в бассейн, а свет и
  тени — ручки, а не имена сцен (`--lights 10 --shadows false`); `--spawn 0` — пустой бассейн.
  Отчёт печатает строку `scene:` на каждый прогон (её печатает само приложение): у ручек есть
  дефолты, и по числу не догадаться, был ли в кадре свет. Пасса теней нет и не будет: тень —
  это `RayQuery` в `Standard.slang`, её цена сидит в `Opaque` вместе с записью TLAS
  (`RayTracingScene::RecordBuild` в начале `OpaquePass::Execute`). Изолировать —
  `--sweep shadows=false,true`, как и любой другой knob. Окно видно по умолчанию (`--hide`
  прячет, `--fullscreen` растягивает без рамок, `--size WxH` задаёт разрешение). Настройки —
  переменные `TRY_BENCH_*` (`--lights`, `--shadows`, `--bodies`, `--steps`, ...),
  `--sweep key=v1,v2` гоняет одну ручку по значениям. Окно презентует кадр, а презентация может
  ждать vblank: выбранный драйвером режим печатается рядом с настройками, и на `fifo` средний
  кадр равен 1/герцовке монитора (120 fps на 120 Гц — это монитор, а не GPU). `--offscreen`
  рисует в свою картинку без swapchain и меряет работу; `--video out.mp4` пишет кадры замера
  через fifo в ffmpeg. Прогон требует настоящий GPU: в bash-песочнице агента нет `/dev/dri`,
  Vulkan там llvmpipe, оттуда цифры не сравнивают — запускать прогон агент должен через
  MCP-сервер `tryengine-bench`, который живёт вне песочницы. Как пользоваться и как читать
  отчёт — `tools/bench/README.md`.
- MCP-сервер `tryengine-daslang` — `lint`, `cpp_compile_check`, `cpp_build_info`,
  `cpp_grep_usage`, `find_symbol`, `format_file`. `compile_check` и `list_*` падают на
  точках входа, которые тянут `daslib/just_in_time` (паника симуляции, см. раздел 4), а
  `eval_expression`, `run_script`, `list_module_api`, `describe_type` не работают, пока
  `/opt/daslang` недоступен на запись; для компиляции используй CLI-гейт.
- MCP-сервер `tryengine-bench` — инструмент `run`: запускает `tools/bench.sh` с
  переданными флагами (`args` — массив или строка, как в шелле) на **реальном устройстве**.
  Сервер — процесс хоста DSH, а не bash-песочницы, поэтому видит `/dev/dri` и рабочий стол;
  каждый ответ начинается строкой `machine:` с найденными узлами `/dev/dri` и именем GPU
  (в песочнице там честно написано `no /dev/dri`), плюс команда, код возврата и время.
  Живёт в бандле `tools/agent/dsh-mcp-tryengine` (`bench-mcp.py`, строка
  `tryengine-bench-mcp` в `cordis.patch.yml`); правка сервера применяется после
  перезапуска бандла (Plugins в GUI или `plugin_manager set_bundle` выкл/вкл), правка
  `bench.sh` — сразу. Экрана не требует: `--offscreen` меряет работу, окно открывается
  только если попросить.

## 11. Ревью, проверки и документация

### Коммиты и дизайн-ноут

- Юнит ревью — ветка целиком (`git diff main...agent/<задача>`), не отдельные коммиты.
  Мелкие коммиты — чекпоинты для отката, не повод останавливаться и спрашивать:
  остановки только по §8. Историю ветки не переписывай (rebase, squash, amend уже
  сделанного) — в `main` человек мержит squash'ем сам.
- Финальный коммит задачи несёт дизайн-ноут в теле, на английском (§8): подход в 1–3
  предложениях; отброшенные альтернативы и почему; инварианты, которые держит решение;
  известные ограничения и что не проверено. Отчёт в чате эфемерен, тело коммита
  долговечно — человек читает его вместо перечитывания всего диффа. Объяснение сдаётся
  вместе с кодом, отдельный запрос «объясни» не должен требоваться.

### Постоянные проверки

- Временные скрипты и тесты — только в `tools/agent/.tmp`, после задачи удаляются.
  Проверка, оставшаяся в `.tmp`, ничего не сторожит: она больше никогда не запустится.
- Поведение слоя daslang, которое понадобится снова, оформляется тестом в `tools/tests/`
  (§4): его гоняет `tools/agent/test.sh` и, через него, `verify.sh`.
- Проверка, которой нужен C++, GPU или собственный процесс, — постоянный
  `tools/agent/<имя>-probe.sh` по образцу `texture-probe.sh`: headless, проверяется код
  возврата **и** наличие `error[` в выводе. Новый probe регистрируется в §10.
- Перед сдачей прогони `tools/agent/test.sh` и постоянные probe затронутых подсистем:
  история/ECS → `undo-probe.sh`, импорт текстур → `texture-probe.sh`. В отчёте (§9) укажи,
  какие тесты и probe запускались.

### Документация

- AGENTS.md описывает долговечное: границы модулей, инварианты, контракты, конвенции,
  «где искать». Имена допустимы только для контрактов, где переименование ломает молча
  (`[export]`, точки входа, макросы, модули). Внутренние имена функций и пересказ кода
  не нужны: источник правды — код, агент читает его сам.
- Не дублируй между корневым и каталожными AGENTS.md: общее — в корне, в каталоге —
  только локальное, со ссылкой на корень.
- Устаревший AGENTS.md — подсказка, не спецификация. Рассинхрон правится пачкой по
  запросу («сверь AGENTS.md каталога X с кодом»), а не после каждой правки.
- Синк после переименования механический: `rg -l 'old_name' -g '*.md'` и замена
  вхождений. Не перечитывай файлы целиком ради замены имени.