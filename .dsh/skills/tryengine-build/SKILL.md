---
name: tryengine-build
description: 'Сборка и проверка tryengine: build-debug/build-release, Release для модулей daslang, гейт .das, локализованная сюита, script_pak, probe и типовые ошибки.'
---

# tryengine: сборка и проверка

Читай перед сборкой, правкой `.das`, изменением раннера тестов и когда сборка/компиляция
падает.

## Конфигурация

`tools/agent/config.sh` — данные и списки (пути, `DAS_MODULES`, `TEST_FULL_TRIGGERS`).
`tools/agent/env.sh` — функции поверх неё и `DAS_GATE`. Скрипты источят только `env.sh`.
Не копируй списки в команды и инструкции: меняешь набор модулей — правишь `DAS_MODULES`,
меняешь правило выбора тестов — `TEST_FULL_TRIGGERS`.

| Каталог | Конфигурация | Кто использует |
| --- | --- | --- |
| `build-debug` | Debug | агент по умолчанию |
| `build-release` | Release | модули-биндинги и релизные прогоны |

Третьего каталога нет; `-D` в существующий не передавай. Бинарники —
`<каталог>/bin/editor` и `<каталог>/bin/game_client`, запуск только из корня репозитория.
Агентские сборки используют workspace-local ccache (`.cache/ccache`), переопределяется
`TRY_CCACHE_DIR` и `TRY_JOBS`.

## Команды

```bash
tools/agent/build.sh editor                  # Debug, основной таргет
tools/agent/build.sh game_client --release
tools/agent/build.sh modules                 # все *_shared биндинги, ВСЕГДА Release
tools/agent/build.sh all                     # editor + game_client
cmake --build build-debug --target editor -j 8   # только одна цель, без -D
```

## Модули-биндинги

Один C++-модуль = один файл = одна `modules/<имя>/<имя>.shared_module`; файл живёт в том
слое, чьи типы отдаёт в скрипт. Цели заводит `tryengine_add_das_module()` в
`cmake/DasModule.cmake`, агрегат — `das_modules`.

- Оба профиля пишут один и тот же файл, поэтому модули собираются **только** из
  `build-release`; Debug-сборка затрёт Release-модуль.
- Дескриптор `modules/<имя>/.das_module` хранится в git; `.shared_module` и
  `.das_module.manifest` — генерируются.
- Пересобирай модули после правок `Module_*.cpp`, setup-файлов
  (`GameScriptSetup.hpp`/`EditorScriptSetup.hpp`), `addExtern` и регистрации типов.
- Новый модуль: файл `Module_X.cpp`, `tryengine_add_das_module()` в CMake, дескриптор
  `modules/<имя>/.das_module`, `DECLARE_MODULE`/`PULL_MODULE` в нужных setup-файлах и имя в
  `DAS_MODULES` (`tools/agent/config.sh`). Проверь, не тянет ли его игра (live-хоста там
  нет).

## Гейт `.das`

```bash
tools/agent/das-check.sh path/to/file.das
tools/agent/das-check.sh --all
```

Внутри — `-dry-run "${DAS_GATE[@]}" <файл>`: `-project` резолвит модули,
`-load_module` из `DAS_MODULES` регистрирует нативные биндинги, `dasLLVM` нужен для
`just_in_time`, `dasLiveHost` — для сгенерированных `@live`-хуков. `-dry-run`
компилирует и симулирует, но не выполняет код. Линт не отключай: редактор компилирует с
ним. Проверяй и код возврата, и `error[`: daslang умеет печатать ошибку с кодом 0.
`daslang -tool lint` для проекта бесполезен (не видит нативные модули), линт — MCP `lint`.
Файлы с `//! expect: compile-error` гейт пропускает: это негативные тесты сюиты.

## Сюита поведения `.das`

`tools/agent/test.sh` прогоняет `tools/tests/*.das`; каждый тест — отдельный процесс
(глобальное состояние ECS/Time/AssetCache не протекает между тестами). Тест печатает
`FAIL: ...`, возвращает ненулевой код; первая строка `//! expect: panic|exception|
compile-error` объявляет нештатный результат. Нужны собранные `modules/`.

```bash
tools/agent/test.sh                    # вся сюита
tools/agent/test.sh --changed          # только затронутые тесты
tools/agent/test.sh prefab -j 1 -v     # фильтр по имени, последовательно, с выводом
tools/agent/test.sh --list
```

`--changed` читает кэш зависимостей `tools/agent/.cache/tests/<тест>.d` (его пишет
компилятор через `-MD` при запуске теста) и оставляет тесты, у которых в зависимостях есть
изменённый путь. Тест без кэша запускается и обновляет его. Изменения C++/CMake/фикстур,
раннера или `game.example/` (правило `TEST_FULL_TRIGGERS`) запускают всю сюиту: такие
изменения не видны в depfile. `verify.sh` вызывает `test.sh --changed`; после правки самого
раннера или `env.sh` проверяй полный прогон.

Новый тест кладётся в `tools/tests/<тема>.das`; сюита не знает про игру, её фикстуры —
`tools/tests/fixtures/`.

## `script_pak` и редактор

`game_client` не компилирует скрипты: он грузит `./script_pak`, который собирается в
редакторе (`BuildSettings` → `Build Scripts` / `Z`; `X` — тест-компиляция). Правка `.das`
не попадёт в игру, пока пак не пересобран; CLI-агент этого не делает. `editor-check.sh`
запускает редактор с таймаутом и ищет `error[` — требует дисплей, для проверки самого
редактора, а не замены гейту.

## Диагностика

| Симптом | Причина / что делать |
| --- | --- |
| `missing prerequisite 'tryInput'` | нет `-load_module`; запускай через `das-check.sh`, проверь `DAS_MODULES` |
| `LLVM JIT: ... llvm_macro did not load` | нет `dasLLVM` в `DAS_GATE`; запускай через скрипт |
| `error[...]` при коде 0 | проверяй вывод, раннеры это уже делают |
| `ccache: Read-only file system` | сборка без `tools/agent/build.sh` / `CCACHE_DIR` |
| модуль не видит правок | модули собраны в Debug или не пересобраны: `build.sh modules` |
| `SKIP ... missing prerequisite` в lint | CLI-lint не видит нативные модули; MCP `lint` |
| нет `game/scripts/Game.das` | `cp -r game.example game` |
| нет дисплея | GUI-прогоны недоступны; остаётся CLI-гейт |

## Границы

Не трогай `3rdparty/`, `build-*/`, `.cache/`, `.idea/`, `script_pak`, `content/`,
`game/artifacts`. Не пересобирай весь проект без нужды; точечная цель дешевле. Без явной
задачи не меняй `CMakeLists.txt` и не заводи третью конфигурацию.
