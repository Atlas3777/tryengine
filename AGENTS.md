# AGENTS.md

Правила для AI-агентов в этом репозитории. Файл читается автоматически. Подробности по
задачам — в `.dsh/skills/`, источник правды — код.

## 1. Что это

`tryengine` — 3D-движок на C++23: Vulkan 1.4 (volk, vk-bootstrap, VMA, dynamic rendering),
SDL3, ImGui. Игровая и редакторская логика — на daslang 0.6.5, ECS — типизированные
архетипы `tryengine/ecs/*`. C++ — низкоуровневая прослойка, daslang — логика, как C# в
Unity. Ассеты импортируются в бинарные артефакты. Платформа разработки — Fedora Linux;
сборка — CMake + Ninja, GCC 15, `ccache`, `mold`.

## 2. Слои и зоны ответственности

| Слой | Где | Отвечает за |
| --- | --- | --- |
| Ядро | `engine_source/core`, `async` | `Engine`, `Result`/`Error`, логи, `ScriptSystem`, `Task<T>` |
| Платформа | `engine_source/platform` | окно SDL3, события, ввод |
| Ресурсы | `engine_source/resources` | pak, `ResourceManager`, `AsyncFileManager`, загрузка артефактов |
| Графика | `engine_source/graphics` | Vulkan, RenderGraph, проходы, загрузчики, игровой UI |
| Физика | `engine_source/physics` | Jolt: тела, коллайдеры, контакты, рейкасты |
| API движка для скриптов | `engine_source/daslang` | `tryengine/...`: ECS, контент, сцена, мир, рендер, UI, физика |
| Редактор | `editor/src`, `editor/daslang` | приложение редактора, панели, импортёры, редакторские скрипты |
| Игровые приложения | `game_client`, `bench` | рантайм и бенчмарк; только конфигурируют системы |
| Игра | `game/` | отдельный репозиторий, движок его не отслеживает; шаблон — `game.example/` |
| Оркестрация агента | `tools/agent`, `tools/tests`, `.dsh/skills` | сборка, проверки, сюита, скиллы |

Правила:

- Зависимости идут только вниз. Модули движка не знают ни об `editor`, ни об игре; они дают
  места расширения, куда потребитель вписывается сам. `engine_core` не тянет Vulkan, SDL и
  ImGui.
- `EditorApp`, `GameApp`, `BenchApp`, `EditorStart`/`GameStart` — точки сборки приложения.
  Верхний уровень решает, какие модули, политики и скрипты включить, и передаёт это вниз.
  Низкий уровень выполняет шаг безусловно и не спрашивает, кто его вызвал.
- Проверки вида «а есть ли у нас игра / включён ли редактор» живут в слое конфигурации
  рядом с тем, чем они управляют, а не в цикле и не в оркестраторе приложения. Если
  вариант поведения нужен вызывающему — это параметр конфигурации, система или колбэк,
  выставленный наверху.
- Один механизм на одну задачу. Сначала поищи существующий в репозитории; не заводи
  параллельный реестр, копию списка или свой формат. Списки конфигурации — одно место
  (например, `DAS_MODULES` в `tools/agent/config.sh`), потребители берут их оттуда.
- **Чем меньше кода, тем лучше.** Абстракция нужна только при реальном повторении или
  нескольких реализациях. Не добавляй инфраструктуру «на всякий случай».
- Локальный велосипед допустим, только если он **локальный** (не расползается по слоям) и
  в десятки раз проще системного решения. Если сомневаешься — вынеси на обсуждение с
  человеком до реализации, а не после.
- Публичные контракты: `[export]`-функции, вызываемые из C++ по имени, `DECLARE_MODULE` /
  `PULL_MODULE`, `.das_module`-дескрипторы, `project.das_project`. Их переименование ломает
  молча.

## 3. Проверка

```bash
tools/agent/verify.sh                  # формат, синтаксис C++, гейт .das, сюита, сборка затронутого
tools/agent/verify.sh --fast           # без сборки
tools/agent/verify.sh --tidy           # плюс clang-tidy по изменённым .cpp
tools/agent/test.sh                    # вся сюита
tools/agent/test.sh --changed          # только тесты, затронутые изменениями
tools/agent/test.sh prefab -j 1 -v     # по имени, последовательно, с выводом
tools/agent/das-check.sh path/x.das    # гейт одного файла .das
```

`verify.sh` сам берёт изменённые файлы (ветка относительно `main` + рабочее дерево) и
запускает `test.sh --changed`: раннер хранит кэш зависимостей тестов и гоняет только тесты,
чей граф исходников пересекается с изменениями. Изменения C++/CMake/фикстур гоняют всю
сюиту. Полный прогон — `test.sh`; после правки самого раннера проверяй им же.

Сборка:

```bash
tools/agent/build.sh editor                  # Debug, основной таргет
tools/agent/build.sh game_client --release   # Release-клиент
tools/agent/build.sh modules                 # *_shared биндинги daslang, всегда Release
tools/agent/build.sh all                     # editor + game_client
```

- Только `build-debug` и `build-release`. Не создавай, не удаляй и не перенастраивай их
  без задачи про сборку; `-D` в существующий каталог не передавай.
- Никогда не редактируй `3rdparty/` и `build-*`. `.shared_module` и
  `.das_module.manifest` генерируются; дескрипторы `.das_module` лежат в git.
- Бинарники запускаются из корня репозитория. GUI-приложения требуют дисплей; агент их сам
  не запускает, если задача явно не про проверку GUI.
- Модули-биндинги собираются только в Release: обе конфигурации пишут один
  `modules/<имя>/<имя>.shared_module`. После правок `Module_*.cpp`, setup-файлов,
  `addExtern` и регистрации типов — `tools/agent/build.sh modules`.
- Полный гейт `.das` и его флаги — в `tools/agent/env.sh` (`DAS_GATE`), а список модулей —
  в `tools/agent/config.sh` (`DAS_MODULES`), а не в копипасте по инструкциям. `-dry-run`
  компилирует и симулирует; проверяй и код возврата, и `error[` в выводе. Линт не выключай.

Подробности — `.dsh/skills/tryengine-build/SKILL.md`.

## 4. Правила кода

### C++

- Исключения и RTTI отключены: без `throw`, `try`, `dynamic_cast`, `typeid`.
- Контейнеры и строки — EASTL; `std` — только там, где уже есть (`std::expected`,
  `std::unique_ptr`, `std::move`).
- Ошибки — значения: `tryengine::Result<T>` (`std::expected<T, core::Error>`), `LogError`,
  `TRY_ASSERT`; не заводи выходные параметры под коды ошибок.
- Системы: класс + `engine.RegisterSystem<T>(args...)`, доступ `engine.Get<T>()`.
  Композиция систем — в точке сборки приложения, не в потребителе.
- Заголовки — `<lib>/include/engine/<lib>/*.hpp`, исходники — `<lib>/src/*.cpp`, include от
  корня include-каталога.
- Файловая система — через `engine/platform/Directory.hpp` и `AsyncFileManager`; новый
  `std::filesystem` не появляется.
- Стиль: `.clang-format` (Google, 120 колонок, 4 пробела) и `.clang-tidy`. Комментарии — по
  языку файла, без закомментированного кода и отладочных принтов.
- Детали — `.dsh/skills/tryengine-cpp/SKILL.md`.

### daslang

- gen2 (фигурные скобки), новые файлы начинаются с `options gen2` и
  `options relaxed_assign = false`. Язык кода, комментариев и строк интерфейса — английский.
- ECS — `tryengine/ecs/Ecs` и `EcsMacros`: `[Component]`, `[Script]`, `[Relationship]`,
  `[system]`, `query()`. DECS/%ecs больше нет. Дизайн — `engine_source/daslang/ECS.md`.
- Владение: `var` — изменяемость, не способ передачи; без `var` параметр const, `let` — то же
  самое. Передача зависит от типа: scalar/string/pointer/vector — копия; struct/array/table/
  tuple/variant/fixed array — const-ссылка (`var` — mutable ref). `var x : T` для скаляра —
  копия, выходной параметр — `var x : T&`; struct/array уже ссылка, `&` не нужен. `let s : S` —
  не копия; копию делать явно (`:=`/`=`). `T&` — ссылка, `T?` — nullable-указатель:
  `var p : T?` пишет через `*p`, `var p : T?&` переприсваивает указатель вызывающего;
  `T const?` и `T? const` — две позиции const.
- Временное/заимствованное: `T#` (`array<T>#`, `string#`, `T?#`) нельзя копировать, хранить или
  возвращать; `v : array<T>#` принимает только view, `implicit` — и owned, и view. Большие
  table/array/struct не копировать: параметр без `var` уже const-ссылка; срез —
  `array_view(arr, off, len) $(var slice : array<T>#) { ... }` (`daslib/array_boost`, живёт
  только в блоке, блокирует источник). `temp_array` — низкоуровневый unsafe-хедер над чужой
  памятью, не сохранять/не `delete`; для fixed-массивов и C++-векторов. Приоритет —
  view/`#`/`implicit`.
- Move: `var y <- x` обнуляет `x`, а `f(<- x)` в вызове — только маркер, владение не
  переносит. Перенос делает callee: `var a : T` + `var owned <- a` внутри. Требовать move на
  call site — `[consume(a)]` из `daslib/consume` (`take(arr)` не компилируется, `take(<- arr)` —
  да; `@@`/`invoke` проверку обходят). `[expect_ref(a)]` — generic-контракт «аргумент —
  ссылка»; `explicit` — точный тип без upcast наследника.
- Текст сцен и префабов — только через `tryengine/ecs/EcsIO`; рантайм не читает диск.
  Контент — через `tryengine/content/*` (`Loader`, `AssetCache`, `Assets`, `Catalog`).
  Игровой код не называет файловые пути. Подробности — `LOADER.md`.
- Логи — только `tryengine/core/Log`; `print` остаётся в `tools/tests` и `tools/agent`.
- Точка входа — `[export] def Name()`; C++ зовёт её по имени через
  `ScriptSystem::InvokeFunctionFast<"Name">()`. Имена — контракт.
- Горячая перезагрузка и live-хост: `@live` требует оба guarded-модуля
  (`live_host`, `live/live_vars`); редактор линкует live-хост, игра — нет. Подробности —
  `.dsh/skills/tryengine-daslang/SKILL.md`.
- Форматирование — `das-fmt`, линт — MCP `lint` или гейт.

## 5. Границы и git

Не изменять и не коммитить: `3rdparty/`, `build-*/`, `.idea/`, `script_pak`, `content/`,
`engine_content/artifacts/`, `game/`, `*.shared_module`, `*.das_module.manifest`, `.cache/`.

Не запускать: `git push --force`, `git reset --hard` в общей ветке, `rm -rf` вне
генерируемых каталогов, `cmake -B` по существующему каталогу, форматтер по всему
репозиторию как попутную правку.

Работай в ветке `agent/<задача>`; коммиты мелкие, только изменённые файлы, Conventional
стиль на английском. Не коммить в `main`, если не просили. Без попутных рефакторингов и
массового переформатирования. Остановись и спроси, если: решение меняет архитектуру за
рамками задачи, нужна новая зависимость, правка `CMakeLists.txt`, переименование публичного
API или `[export]`, либо результат нельзя проверить командами из §3.

## 6. Готовность и отчёт

1. `tools/agent/verify.sh` завершился с кодом 0, либо отчёт объясняет, какой шаг не
   применим.
2. `git status --short` показывает только намеренно изменённые файлы.
3. В отчёте: что изменено, какие команды запускались, что не проверено (GUI, GPU,
   `script_pak`, всё, что требует дисплея).
4. Если правки `.das` должны попасть в `game_client`, скажи, что `script_pak` нужно
   пересобрать в редакторе (`BuildSettings` → `Build Scripts` / `Z`).
5. Профилирование — отдельный шаг, а не часть фичи: после заметной по стоимости работы
   скажи, где поставлены зоны и что записывать. Снимает и запускает `tools/prof-report.sh`
   или `tools/bench.sh` человек; агент разбирает вывод. Для сравнимых прогонов —
   `tryengine-bench` MCP. Детали — `.dsh/skills/tryengine-profile/SKILL.md`.

## 7. Где искать

- Скиллы: `tryengine-build`, `tryengine-cpp`, `tryengine-daslang`, `tryengine-profile`.
- Каталожные правила: `editor/AGENTS.md`, `engine_source/graphics/AGENTS.md`,
  `engine_source/resources/AGENTS.md` — только локальные инварианты.
- Дизайн: `engine_source/daslang/ECS.md`, `LOADER.md`, `UI.md`; бенчмарк —
  `tools/bench/README.md`.
- Проверки: `tools/agent/doctor.sh` (окружение), `tools/agent/*-probe.sh` (headless-пробы
  подсистем), `tools/tests/` (сюита). Новый постоянный probe регистрируется в
  `tools/agent/` и упоминается здесь; временные скрипты — только в `tools/agent/.tmp/` и
  удаляются после задачи.
- MCP `tryengine-daslang` — `lint`, `find_symbol`, `grep_usage`, `cpp_*`, `format_file`;
  `compile_check`/`run_script` на точках входа не работают — для них CLI-гейт.
  MCP `tryengine-bench` — `run` с флагами `tools/bench.sh` на реальном GPU.
