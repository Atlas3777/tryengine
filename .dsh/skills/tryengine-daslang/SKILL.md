---
name: tryengine-daslang
description: 'Мост C++ и daslang в tryengine: модули, .das_module, project.das_project, точки входа, ECS на типизированных архетипах, контент и сцены, как добавить биндинг и проверить его.'
---

# tryengine: C++ ↔ daslang

Читай перед правкой любого `.das`, перед добавлением типа/функции в API движка и перед
изменением регистрации модулей.

## Мост

1. C++-модуль (`Module_*.cpp`) регистрирует handled-типы и функции для daScript.
2. Приложение-потребитель (редактор/игра) в `ScriptSystemConfig.register_modules` тянет
   статически слинкованные модули через `PULL_MODULE` из setup-файла
   (`GameScriptSetup.hpp`, `EditorScriptSetup.hpp`). `DECLARE_MODULE` и функции
   регистрации должны быть в глобальном namespace.
3. Внешний `daslang` (CLI-гейт, редактор скриптов) грузит те же модули из
   `modules/<имя>/<имя>.shared_module` по дескриптору `modules/<имя>/.das_module`.
4. `.das`-обёртки движка лежат в `engine_source/daslang` и подключаются как
   `require tryengine/...`; редакторские — в `editor/daslang` (`tryeditor/...`).

Список модулей — один: `DAS_MODULES` в `tools/agent/config.sh`. Не дублируй его в командах.
`modules/<имя>/.das_module` хранится в git; `.shared_module` и `.das_module.manifest`
генерируются. Собираются только в Release (`tools/agent/build.sh modules`).

## Точки входа и загрузка

- Редактор грузит `./editor/daslang/EntryPoint.das`; тот требует редакторские модули и
  `game/Game`, поэтому редактор компилирует и игру.
- Игра грузит `./game/scripts/Game.das` из `script_pak` (не с диска); пак собирается в
  редакторе.
- `bench` читает `tools/bench/EntryPoint.das` с диска.
- C++ вызывает `[export]`-функции по имени:
  `ScriptSystem::InvokeFunctionFast<"Name">()` / `InvokeFunctionSafe<"Name">()`.
  `EngineStart`, `GameStart`, `EngineUpdate`, `GameUpdate`, `EditorStart`, `EditorUpdate` —
  публичный контракт; переименование ломает C++ молча.
- Первая загрузка и reload компилируются на `ThreadPool`; до готовности
  `ScriptSystem::IsReady()` ложно, вызовы скриптов отклоняются. Экран загрузки/ошибки
  рисует C++, а не скрипт. Ошибка reload оставляет старое поколение, но Play запрещён до
  успешного F5.
- `daScriptEnvironment` thread-local: воркер привязывает окружение главного потока
  (`getBound`/`exchangeBound`) и держит `ReuseCacheGuard`; новое окружение на воркере не
  создаётся.
- `@live` — аннотация upstream live-хоста; модуль требует оба guarded-модуля
  (`live_host` и `live/live_vars`). Live-хост линкует только редактор/пробы, игра — нет.
  Что переживает reload, описано в `editor/daslang/core/ReloadSession.das`,
  `editor/daslang/core/PlayMode.das` и `engine_source/daslang/ecs/LiveEcs.das`;
  `[export]`-контракты и уровни не меняй.

## ECS

`tryengine/ecs/Ecs` — типизированные архетипы, компонент адресуется хэшем типа.
`EcsMacros` даёт `[Component]`, `[Script]`, `[Relationship]`, `[system]`, `query()`;
`EcsIO` — текст сцен и префабов. **DECS, `%ecs`, `DecsSerializable` и `EntitySet` удалены** —
не пиши их и не ищи старые примеры.

- `[Component]` — структура-компонент; флаги `hidden` (Inspector пропускает) и `transient`
  (не пишется в сцену/префаб). GC-владеющие поля (string/array/table) хранятся в
  типизированной side-table объявляющего модуля; `EcsHas/EcsGet/EcsSet/EcsAdd/EcsRemove` сами
  выбирают хранилище.
- `[Script]` — приватная логика на сущности: каждое поле становится отдельным компонентом
  `<Script>__field`, `self.field` не компилируется; `Attach/Detach/HasScript` и
  `MakeRef(eid, type<T>)` генерируются. Методы работают через handle `Ref(type<Script>)`.
- `[Relationship]` — пара `(Rel, target)`; встроенные `ChildOf`, `IsA`, `Prefab`.
- Системы: `[system] def F(eid : EntityId; h : Health)` — аргументы и есть запрос; макрос
  добавляет нуль-аргументную перегрузку того же имени, её зовут явно. Порядок — порядок
  вызовов, каденция — цикл. `query()` — то же в теле функции; `return` пропускает строку.
  `REQUIRE_NOT(A, B)` исключает сущности с компонентами на уровне архетипа.
- Сцена/префаб: только `EcsIO` (`ReadTemplate`, `WriteTemplate`, `SpawnTemplate`).
  `ConfigFormat` — транспорт, не API сцены. На невалидный файл — `TakeReadError()`, не паника.
- Каталог компонентов для редактора — `g_ecs_catalog`; Inspector рисует по `read`+`schema`
  из `tryengine/inspect/Inspect`, «Add component» — по `addable`.
- Живой мир: `ecs_snapshot`/`ecs_restore` + чанки side-table (`SaveStateChunks`/
  `LoadStateChunks`); `LiveEcs` — для reload, `PlayMode` — для Play/Stop. Сырые указатели
  (`MeshRef`/`MaterialRef`) после восстановления перерезолвливаются.

Полный контракт — `engine_source/daslang/ECS.md` (источник правды для деталей).

## Контент, сцена, физика

- Идентичность — `uint64` (uid/guid), имя — виртуальный путь каталога бандла. Игровой код
  путей не называет: `Catalog::Texture("ui/logo.png")`, `Catalog::Scene(...)`,
  `UiStyle(font = "ui/body.ttf")`. Рантайм читает только паки/кеш, диск — загрузчик.
- `Loader::Load(request, callback)` — `[async]`-задача; `request` собирается из имён
  бандлов (`AddBundle`) или редакторских документов (`AddDocument`). Прогресс по фазам,
  `CurrentItem()`, `IsActive()/IsFailed()/Error()`. Загрузчик не применяет сцену: это
  делает callback через `Scene::Load`/`Scene::LoadText`. Детали — `LOADER.md`.
- `Scene::Load(key)`/`Scene::LoadPath(path)` применяет готовый `Ecs::EcsTemplate` и
  синхронно создаёт мир; диск не читает. `Prefab::Spawn(key, origin)` — cache-hit.
- Физика: `tryengine/physics/Physics`; фиксированный шаг и аккумулятор — там же. Игра
  сама вызывает `Physics::Step()` на тике; `PhysicsWorld::Step(dt)` делает ровно один шаг.
- UI: retained-дерево, объявляется каждый кадр, геометрию строит C++. Виджеты — в
  `tryengine/ui/Ui`, экраны — по файлу `def public Draw()`, тема — `UiTheme`. Детали —
  `UI.md`.
- Журнал: `tryengine/core/Log`, категории; `print` в движке/редакторе/игре запрещён.

## Язык и стиль

- gen2 (фигурные скобки); новые файлы начинаются с `options gen2` и
  `options relaxed_assign = false`.
- Язык кода, комментариев и строк интерфейса — английский.
- `var name : T` для value-типов — копия; выходной параметр — `var name : T&`. Структуры и
  массивы с голым `var` уже ссылка — форма зависит от типа. Держит
  `tools/tests/value_param.das`.
- Дженерики выводятся из значений: `def f(a : auto(T); b : T)`; тип без значения — тег
  `type<T>` (`get(e, type<T>)`). Запись `foo<T>(...)` — gen1, в новом коде не пиши.
- `return` внутри `query()`/системы — «пропустить строку», не выход из функции.
- Имена: функции/типы `PascalCase`, переменные/поля `snake_case`, константы `UPPER_CASE`.
- `require` — в начале файла, без неиспользуемых; require не транзитивен.
- Формат — `das-fmt`; линт — MCP `lint`. Внутри generic-библиотек пользовательские
  перегрузки зовут через `_::`.

## Добавить биндинг

1. C++-тип/функция в нужной библиотеке; handled-типы — по образцу соседних `Module_*.cpp`.
2. `DECLARE_MODULE`/`PULL_MODULE` в глобальном namespace нужных setup-файлов.
3. Дескриптор `modules/<имя>/.das_module`, `tryengine_add_das_module()` в CMake, имя в
   `DAS_MODULES` (`tools/agent/config.sh`).
4. Собери модули: `tools/agent/build.sh modules` (Release).
5. Обёртка в `engine_source/daslang` или `editor/daslang`; новый префикс — в
   `project.das_project`.
6. Проверь `tools/agent/das-check.sh <файл>`; сюита — `tools/agent/test.sh --changed`.
7. Если тип нужен игре, помни: `script_pak` пересобирается только в редакторе.

## MCP

Сервер `tryengine-daslang` (бандл `tools/agent/dsh-mcp-tryengine/`) даёт `lint`,
`find_symbol`, `discover`, `outline`, `grep_usage`, `cpp_*`, `format_file`. На точках
входа, тянущих `just_in_time` (`EntryPoint.das`, `Game.das`), `compile_check`/`list_*`
падают на LLVM-эмиттере — для компиляции используй CLI-гейт
(`tools/agent/das-check.sh`). `eval_expression`/`run_script` требуют записи в
`/opt/daslang`; если недоступны — не трать на них время. Аргументы `project` и
`load_modules` бери из `project.das_project` и `DAS_MODULES`.

Языковой справочник daslang — скилл `daslang` (`.dsh/skills/daslang`), локальная версия
проекта — 0.6.5; при расхождении верь `/opt/daslang` и локальному компилятору.
