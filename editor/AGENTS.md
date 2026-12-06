# editor — заметки для агентов

Дополнение к корневому `AGENTS.md`. Здесь только неочевидные вещи этого каталога.

## Импорт glTF: матрицы и конвенции

- glTF хранит матрицы по столбцам для column-vector преобразований, а движок работает
  с row-vector матрицами. При разборе `node.matrix` столбцы glTF становятся строками
  матрицы вращения, трансляция — `matrix[12..14]`.
- Кватернион из матрицы вращения строится через `das::quat_from_float3x3`
  (`<daScript/simulate/aot_builtin_matrix.h>`); свой разбор или сторонняя math-библиотека
  не нужны.
- Кватернион glTF `[x, y, z, w]` совпадает с `das::float4`, поэтому в TRS-ветке он
  копируется как есть.
- UV пакуются в half через `das::das_float_to_float16` (`<daScript/misc/vectypes.h>`).
  Это округление RTNE; для UV разница с усечением несущественна, но не меняй округление
  без причины.
- Движок Z-up (гравитация `−Z`, камера смотрит вдоль `+Y` и держит `+Z` вверх), glTF —
  Y-up. `settings.up_axis` в `.meta` модели называет ось исходника, а импортёр композирует
  поворот на 90° в **корни сцены** (`GltfUpAxis.hpp`): `world = R * T`, ровно как
  `ComposeWorld` для повёрнутого родителя. Вершины и локальные трансформы детей остаются в
  системе файла, поэтому меш-артефакт, адресованный без ноды, сохраняет исходную ориентацию.
  У моделей, чей корень уже несёт обратный поворот экспортёра (`RotX(-90)` у Sketchfab/FBX),
  конверсия гасит его в identity — это нормально: значение имеет только итоговое `R * T`.
  Проверка без GUI — `tools/agent/gltf-probe.sh`.
- Ось — **нативный enum** `tryeditor::GltfUpAxis` (`Y`, `Z`, `X`), забинженный в
  `Module_TryEditor.cpp` через `DAS_BASE_BIND_ENUM`: daslang видит настоящий тип, поэтому в
  зеркале поле `up_axis : GltfUpAxis`, а форма рисует для него комбо из `each()` и имён
  значений — ни `@choices`, ни таблицы осей в скрипте нет. В `.meta` enum пишется **именем**
  (`up_axis: string = "Y"`), как это делает `string(enum)` в ConfigFormat; кодек C++ принимает
  и строчное имя (`y`), чтобы правка файла руками не ломала импорт. Имя вне списка — ошибка
  импорта, а не молчаливая исходная ориентация.

## Slang: компилятор и модули

- Компилятор — `ShaderCompilerSystem` (система `Engine`, только редактор). `IGlobalSession`
  в Slang не thread-safe, поэтому она создаётся по одной на контекст и защищена мьютексом;
  импортёр не должен создавать `IGlobalSession` на каждый `.slang`.
- Шейдер — ассет в `engine_content/shaders` или `game/shaders` (домены `EngineShaders` /
  `GameShaders`): `.slang.meta` с guid, runtime-артефакт `.tshd` (SPIR-V обеих стадий плюс
  рефлексия для материала) и editor-артефакт `.reflection.txt`. Импортёр требует **обе**
  точки входа; файл без них — ошибка, а не модуль.
- Общий код шейдеров — модули в `engine_content/shader_modules` и `game/shader_modules`.
  Это обычные исходники: **без `.meta`, guid и артефакта**, в Asset Browser их нет. Они
  подключаются через `SessionDesc::searchPaths` (`ShaderCompilerConfig::module_search_paths`)
  как `import engine.geometry;` / `import game.common;` — путь модуля задаёт папка
  (`engine_content/shader_modules/engine/geometry.slang`). Порядок импорта ассетов не важен.
- В модуле всё, что использует импортирующий шейдер, должно быть `public`, **включая поля
  структур**: по умолчанию члены модуля внутренние. Импорт не транзитивен: если шейдеру
  нужен тип из `engine.geometry`, он импортирует `engine.geometry` сам, даже когда другой
  импортированный модуль уже это сделал.
- Реально прочитанные модули и include-файлы попадают в `ImportResult::dependencies`;
  `AssetPipeline` пишет их в штамп, и правка модуля переимпортирует зависимые шейдеры.
- Проверка без GUI — `tools/agent/shader-probe.sh`: собирает настоящий
  `ShaderCompilerSystem.cpp` и требует SPIR-V обеих стадий для каждого шейдера, а также
  падает, если под `shader_modules` появились `.meta` или артефакты.


## Материалы: ConfigFormat и редактор

- Единственный формат материала — ConfigFormat: `name: string`, `shader: u64`,
  `params: Params = { ... }` (uniform-параметры UBO) и `textures: Textures = { ... }`
  (сэмплеры, значение — u64 id текстуры). Оба блока динамические: имена и типы задаёт
  рефлексия Slang, C++ конкретный набор полей не знает.
- Второй контракт шейдера с материалом — `MESH_ATTRIBUTES` в исходнике `.slang`
  (`public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL | ATTR_BIT_TEXCOORD0;`).
  Это маска `MeshAttributeFlags`, которую читает вершинная стадия; `0` — только позиции,
  `0xFFFFFFFEu` — «не материал для меша» (UI, debug-проходы). `ShaderCompilerSystem`
  разбирает объявление, `ShaderReflectionData::required_attributes` едет в `.tshd`, а
  `BuildMaterialSchemaConfig` кладёт маску в схему материала. Редактор сравнивает её с
  `Mesh::attribute_flags` и предлагает только совместимые `.mat` (`tryeditor/panels/assets/MaterialCompat`).
- JSON-варианта материала нет: `MaterialLoader` разбирает только `MaterialConfig`, а
  glTF-импортёр пишет суб-ассеты тем же `WriteMaterialConfig`. Меняется содержимое
  артефактов — поднимай `GltfImporter::GetVersion()`, иначе старые JSON-артефакты
  останутся на диске.
- Авторитетный материал лежит в `game/data/materials` (игровые) или
  `editor/assets/materials` (материалы инструментов редактора: `grid.mat`, `default.mat`) —
  файл без `.meta`/GUID. Его id — uid из sidecar-файла `<файл>.uid` рядом с файлом
  (десятичное число; пишет редактор, хранится в git). Все файлы авторитетных доменов
  регистрирует `AssetPipeline::BuildTreeFromDisk` (`AssetRegistry::RegisterAuthoritative`),
  поэтому `ResolvePath` находит материал без ручной регистрации, а
  `AssetRegistry::RegisterAuthoritative` заводит `.uid` файлу, у которого его нет.
  `RegisterMaterialFile` / `ReloadMaterialFile` резолвят путь (fallback — регистрация) и грузят `.mat`;
  `Invalidate` откладывает старый ресурс в retired: указатели, уже отданные в кадр, не
  повисают.
- `MaterialConfig` зарегистрирован и как ресурс (`MaterialConfigLoader`): `BuildSystem`
  берёт из него GUID'ы шейдера и текстур для пака, не разбирая файл повторно.
- Схему материала редактор получает строкой: `GetMaterialSchema(shader)` возвращает
  `char*` из кучи контекста daslang (`ctx->allocateString`), для скрипта это обычный
  `string`. Вернуть C++-объект `das::string` нельзя: его тип для скрипта — handled
  `das_string`, а `cast_res<das::string>` в ABI биндинга нет. Пока шейдер не загружен,
  функция отдаёт `null`.
- Панель — `editor/daslang/panels/assets/Material.das`. Стартует пустой: материал открывается выбором
  `.mat` в Asset Browser (`AssetSelection::serial` растёт на каждый клик, поэтому повторный
  выбор того же файла — тоже событие), кнопкой **New...** или галкой Follow selection.
  Follow selection следует за выделением: материал сущности — это оверрайд
  `model.material`, а если он ноль — дефолт из артефакта меша (`MeshDefaultMaterial`),
  дальше -> путь из `AssetRegistry` (`GetAssetFilePath`) -> файл. Follow selection
  реагирует не только на смену `selected_eid`, но и на смену эффективного материала у
  той же сущности.
- **New...** открывает модальный диалог: имя и шейдер. Список шейдеров собирается из
  `GameShaders` и `EngineShaders`, `GetShaderRequiredAttributes` отсекает шейдеры не для
  меша (`0xFFFFFFFE`), а подпись строки показывает требования к мешу. Материал пишется в
  `game/data/materials/<имя>.mat` со всеми полями схемы шейдера (значения по умолчанию),
  после чего `RefreshAssetTrees`/`SelectAssetPath` показывают его в браузере.
- `IsImportedAsset(id)` отличает артефакт импортёра от авторитетного файла:
  импортированный показывается read-only, не пишется и не назначается другой сущности
  (для переиспользования его сохраняют копией в `data/`).
- Параметры и текстуры рисуются двумя секциями (`separator_text`): у uniform-полей
  обычные виджеты, у текстур — превью (дескриптор из `ImGuiPass::GetAssetTexture`),
  авторский путь (`GetAssetSourcePath`) и `Choose...`; guid в поле не вводится. Значение
  в `.mat` по-прежнему guid: в паке нет таблицы путей. Список текстур — `OpenTexturePicker`,
  домены `game/assets` + `engine_content/assets`.
- `model.material` в Инспекторе фильтруется по мешу: `AssetPicker` получает `mesh_guid`
  и скрывает `.mat`, чей шейдер требует отсутствующих атрибутов (`MaterialCompat`).
  `Apply to selected` в панели материала тоже отказывает несовместимому материалу. Пока
  шейдер не загружен, совместимость считается неизвестной и материал показывается —
  иначе список был бы пуст на старте.
- Переимпорт (кнопки **Import Settings** / `RequestReimport`) сбрасывает ресурс и все
  загруженные материалы в `EditorApp`; `EditorUpdate` по `AssetReimportGeneration`
  перерезолвливает указатели (`Model::ReapplyPointers`), а панель материала перечитывает
  свой `.mat`. Старый ресурс остаётся в retired-кеше, поэтому кадр не повисает. Шрифт,
  перезапечённый в рантайме, подхватится только после перезапуска: `UiSystem` держит
  собственный `Font`-handle.
- Правка применяется сразу в живой `Material`: `ApplyMaterialConfigText` парсит тот же
  ConfigFormat, который записал бы Save, и пишет значения через `SetParamRaw` в замапленный
  UBO (`ApplyMaterialConfigLive` в `MaterialLoader.hpp`). UBO и текстуры не пересоздаются,
  файл пишется по Save. Live-смена текстуры заменяет только `VkDescriptorSet` (старый
  остаётся в `retired_descriptor_sets` материала), иначе обновление набора, который уже
  используется записанным command buffer, даёт
  `VUID-vkUpdateDescriptorSets-None-03047`. После Save перезагружать материал нельзя:
  указатель в компоненте сущности станет висячим. Apply пишет uid материала в
  `model.material` и сразу просит `Model::ApplyToEntity` поставить указатели; в кадре
  загрузки нет, поэтому материал должен быть готов на момент Apply.
- `CF(table)` забирает таблицу по move (`_object <- v`). В `WriteMaterial` поэтому
  `params` и `textures` сначала копируются в промежуточную таблицу (`copy := m.params`),
  и только она уходит в `CF`. Без копии `LiveApply`/`Save` опустошали глобальный
  `material.params`, и следующий кадр `EnsureParam` создавал поля заново с дефолтами —
  выглядело как сброс значений и серый материал.
- Авторитетные файлы не имеют `.meta`: при построении деревьев `AssetPipeline`
  регистрирует их в `AssetRegistry` под id = uid из `<файл>.uid` и передаёт ту же пару
  дереву, поэтому `UiFile.guid` у них больше не ноль. Отдельного
  `RegisterLooseDirectory` в `EditorApp` больше нет — регистрация следует за сканированием
  домена, а не за списком расширений.

## Инспектор: аннотации, asset picker, удаление компонентов

- Схема полей структуры приходит из `apply` (`CollectInspectFields` из
  `tryengine/Serializable`); её регистрирует `%ecs` (`tryengine/EcsMacro`) для каждого
  не-hidden структурного компонента, вместе с аннотациями полей. Инспектор понимает
  `@hide`, `@min`, `@max`, `@speed`, `@readonly` и `@asset = "kind:ext"`.
- Asset picker задаётся аннотацией самого поля, а не типом значения:
  `@asset = "data:mat"` над обычным `string`. `kind` — домен хранения
  (`engine`/`game`/`content`/`data`/`engine_shaders`/`game_shaders`/`editor`), а не подпапка;
  `ext` фильтрует всё дерево домена,
  поэтому сцены и префабы ищутся по всему `content`. Точка в `ext` необязательна:
  `data:mat` и `data:.mat` — одно и то же. Разбор аннотации — `tryengine/content/AssetKind`
  (`ParseAssetField` -> `AssetFieldInfo`), сам список — `tryeditor/panels/assets/AssetPicker`, который
  рисует input с кнопкой `...`. Отдельного реестра видов и привязки «имя компонента ->
  kind» нет; malformed-аннотация выводится текстом вместо виджета. Picker принимает
  несколько доменов (`domains`) и несколько расширений (`ext_keys`), поэтому текстуры
  ищутся сразу в game и engine; материальный пикер добавляет `editor` (там лежат материалы
  инструментов). `AssetPickerSelectionGuid` отдаёт guid импортируемого ассета.
- Обёрток-структур (`MaterialRef`, `SceneRef`, `PrefabRef`) больше нет: ссылка на ассет —
  это id. `model.material` (`tryengine/ecs/Types`) — `uint64`, uid авторитетного `.mat`,
  ноль означает материал по умолчанию из артефакта меша. Поле помечено `@asset = "data:mat"`,
  и инспектор рисует для `uint64`-поля picker с подписью пути (число руками не набирается).
- Обход дерева — `FileSystemUtils.ForEachFile(domain, ext_key)`, ключ расширения даёт
  `asset_ext_key(".scene")`; списком — `FindFiles`. Пример — `BuildManager`.
- Указатели модели ставит редактор, а не проход кадра: после отрисовки компонентов
  `Inspector` зовёт `Model::ApplyToEntity(selected_eid, false)`, поэтому пикер материала
  применяется сразу. `ApplyToEntity` помнит последнюю пару (eid, mesh, material) и на
  неизменной модели не пишет и не повторяет `RequestLoad*`.
- Удаление рисуется кнопкой в теле каждого компонента. Для зарегистрированных компонентов
  и шаблонов вызывается `EcsCompName.cmp_remover`; для динамических имён — прямой
  `decs::remove`. Удаление откладывается до конца обхода архетипа: `commit()` меняет
  архетип, и нельзя продолжать читать старый `arch_idx`.

## Undo/redo, удаление и копирование сущностей

- История — `editor/daslang/panels/scene/UndoRedo.das`, привязка к выделению и горячие клавиши —
  `editor/daslang/core/EditorCommands.das`. Операция одна из трёх: правка компонентов одной
  сущности, создание поддерева, удаление поддерева; `Undo`/`Redo` возвращают eid, на который
  команда переводит выделение (или `INVALID_ENTITY_ID`), потому что сама история про
  `selected_eid` ничего не знает и `Hierarchy` не требует.
- Снимок компонента — **текст ConfigFormat** (`transform: Transform = { ... }`), а не байты:
  сцена и префаб уже ходят через этот формат, и только текст держит `string` по значению —
  байтовая копия компонента хранила бы указатель в кучу скрипта и повисла бы после сборки
  мусора. Поэтому же формат снимка совпадает с save/load, включая точность float (~8 значащих
  цифр). Сохраняемые компоненты — те же, что у сцены (`EcsShouldSave`); `relationship`,
  `_world`, `physicsBody` и указатели `mesh`/`material` в снимок не входят, `_world` после
  восстановления пересобирается.
- Инспектор снимает снимок **один раз за кадр** вокруг тела панели
  (`BeginPanelEdit`/`EndPanelEdit`): виджеты пишут прямо в строку архетипа, поэтому другого
  способа заметить правку нет. Сравнение идёт по тексту, поэтому кадр без изменений не
  создаёт записи, а серия кадров с зажатым виджетом (`IsAnyItemActive`) склеивается в один
  шаг. Цена — пара снимков на кадр: ~14 µs на сущность с тремя компонентами, внутри зоны
  `DrawInspector`.
- Гизмо снимает снимок при захвате ручки (`BeginEdit` из `UpdateGizmoInteraction`) и
  закрывает его в `GizmoEndDrag`, поэтому весь драг — один шаг. Панель и жест держат разные
  слоты: панель перезаписывает свой каждую кадру и не должна затирать снимок драга.
  `ProcessGizmoHotkeys` не реагирует на клавиши с модификаторами, иначе Ctrl+V переключал бы
  `Scale With Distance`.
- **Eid при восстановлении удаления.** `Prefab::SpawnPrefabTemplateIds` (новый вход в
  `tryengine/world/Prefab`) отдаёт созданные id в порядке узлов текста; по нему старая пара
  «узел → eid» переписывается в `g_alias`, и все более ранние записи истории попадают уже в
  новую сущность через `ResolveEid`. Тот же приём возвращает корень под прежнего родителя и в
  прежнее место списка детей; позиция корня в тексте обнулена (так пишется префаб), поэтому
  локальный `transform` корня восстанавливается из операции отдельно.
- Удаляется **поддерево** целиком, вместе с детьми. Редакторскую камеру (архетип с
  `editorCameraTag`) удалить нельзя — иначе вьюпорт остаётся без камеры до перезагрузки сцены.
- Буфер обмена — это тот же текст префаба, поэтому копируется поддерево целиком, а вставка
  спавнит его с тем же смещением (каждая следующая вставка сдвинута на 0.5 юнита) и пишется
  как операция создания: один Ctrl+Z её убирает. Cut = copy + delete, и это тоже один шаг.
- Историю и буфер обмена сбрасывают загрузка/выгрузка сцены (`Editor.OnSceneLoaded/Unloaded`)
  и границы Play (`PlayMode.BeginPlay/EndPlay`), потому что они заменяют кучу DECS. Во время
  Play редактор держит историю выключенной (`SetSuspended(is_playing)` в `EditorUpdate`):
  правки игрового мира исчезают на Stop, а запись в историю от них только мусорила бы.
- Правки в панели **Material** (`model.material` и сам `.mat`) в историю не пишутся: они
  делаются вне Инспектора и меняют ассет, а не только сущность.
- Клавиша `Delete` была добавлена в перечисление `Key` (`engine_source/platform`): без неё
  удаление висело бы только на пункте меню. После её правки нужен
  `tools/agent/build.sh modules` (Release), иначе CLI-гейт не увидит `Key.Delete`.
- Проверка без GUI — `tools/agent/undo-probe.sh` (`tools/undo_probe.das`): прогоняет историю на
  мире DECS без моделей и проверяет снимки, добавление/удаление компонента, возврат
  поддерева с новыми eid, попадание старой записи в пересозданную сущность, копирование и
  склейку драга.

## Память скриптов: GC и локальные контейнеры

- Редактор работает на `persistent_heap` с `options gc` (`EntryPoint.das`), но сборщик
  нужно явно запускать: `EditorApp::Run` после `EditorUpdate` зовёт
  `EngineCollectGarbage` (`engine_source/daslang/core/Engine.das`). Он сам ставит
  `gc_dummy`-корни (`MarkGcRoots`), вызывает `heap_collect_if_needed` и снимает корни
  через `decs::after_gc`. Строки и массивы компонентов лежат в сырой памяти архетипов,
  и без этих корней GC их не видит. `MarkGcRoots` берёт **только те компоненты, которые
  реально владеют das-памятью**: `string`/`array`/`table`/`tuple`/`variant`/`lambda` и
  структуры с `firstGcField < count`.
  POD-компоненты (`Transform`, `PhysicsBody`, коллайдеры) и указатели
  (`mesh`/`material`) не rooting'ятся: первым это не нужно, вторые адресуют C++-ресурсы,
  и общий walker ушёл бы в чужую память (SIGSEGV в `BaseGcDataWalker::walk_struct`).
  `EngineCollectGarbage` помечен `[no_jit]`: LLVM JIT не пропускает функцию, достижимую
  из `heap_collect`, если в ней есть `Archetype&`.
- Локальный `var arr : array<T>` или `table` сам себя **не освобождает**: в коде, который
  выполняется каждый кадр, объявляй `var inscope ...`. Иначе даже с GC heap растёт до
  высокого water-mark, а без вызова GC — безгранично. Так утёк Inspector: он собирал
  схему полей каждого компонента каждый кадр, и каждый `InspectField` оставлял
  annotations-массив в heap.
- `game_client` не объявляет `options gc`; его программа не должна звать
  `EngineCollectGarbage` (для неё это не collectable heap).

## Деревья ресурсов (Asset Browser)

- Корень дерева — домен `tryeditor::StorageDomain`; каталоги собраны в одной таблице
  `kStorageRoots` (`editor/include/editor/AssetPipeline.hpp`). Ассеты: `game/assets` и
  `engine_content/assets`, а также шейдеры в `game/shaders` и `engine_content/shaders` —
  `.meta` с guid, артефакты импорта (у шейдеров и у остальных ассетов они лежат в общем
  `artifacts/` своего слоя). Авторитетные файлы: `game/content` (сцены, префабы),
  `game/data` (материалы и прочие атомы) и `editor/assets` (меши и прочее, что принадлежит
  инструментам редактора) — у них нет ни `.meta`, ни guid, ни артефактов, дерево строится
  одним `AssetScanner::ScanDirectory` без конвейера импорта.
  `shader_modules` — вообще не домен: модули не импортируются и в деревья не попадают.
- Файл в asset-домене без зарегистрированного по расширению импортёра (README, служебный
  файл) — не ассет: конвейер его пропускает, а не считает битым ассетом. `.meta` без
  ассета тоже игнорируется.
- Узел-файл хранит `UiFile::ext` — ключ расширения на 8 байт (`editor/include/editor/AssetExt.hpp`).
  Расширение строкой не хранится: поиск "все `.mat` в `data`" — одно сравнение `uint64` на
  файл. Ключ считает `ExtKey`, он же отдаётся скрипту как `asset_ext_key`.
- `UiTree::Version()` — ревизия дерева, растёт на любом изменении. Скрипты кешируют обход
  по ней: `FileSystemUtils.das` (`ForEachFile` -> `AssetFileRef`) помнит ревизию запроса и
  в кеше держит только индексы узлов, поэтому кеш не может пережить свои строки.
- Файлового вотчера ещё нет (`FileWatcher` — заглушка): новые файлы появляются в деревьях
  только после `rebuild_asset_trees()` (кнопка Refresh в Asset Browser, обёртка
  `RefreshAssetTrees()`), которая заново сканирует все семь доменов. `int(StorageDomain)`
  используется как индекс в скриптовых таблицах, поэтому новые домены добавляются только в
  конец перечисления.

## Панели ImGui (daslang)

- Панели рисует `DrawEditor` (`editor/daslang/core/EditorUI.das`): одна функция на панель, свой
  `window(WIN_ID, (text = "...", ...))` внутри. Новую панель добавляй вызовом из `DrawEditor`,
  а не вложенным окном в чужую панель: z-порядок и парность `Begin`/`End` держатся на стеке
  окон, и вложенное окно работает только по совпадению.
- Внутри блока `window(...) { }` (и любого контейнера) **не пиши `return`**: выход из блока
  пропускает `End()` контейнера и разваливает стек окон. Выход — через `if`/`else`.
- Идентификатор виджета — просто имя на месте вызова: `text(PROFILER_SUMMARY, (text = s))`
  заводит в модуле глобальное состояние `PROFILER_SUMMARY` само (макрос из
  `imgui/widgets/imgui_boost_v2`). Объявлять его вручную не нужно, а повторное объявление
  отключает регистрацию виджета. Ручные объявления нужны только формам-таблицам
  (`var ... : table<int; NarrativeState>` для строки на индекс) и когда на состояние окна
  ссылаются из функций *выше* первого вызова виджета.
- Строку-список с меню и подсветкой рисуй одним `InvisibleButton` + `GetWindowDrawList`, а
  не стопкой `text`/`same_line`/`small_button`: у строки появляется одна поверхность под
  курсором и одно место под правый клик (`OpenPopup` + `BeginPopup` рядом с ней).
- Один call site `text`/`tree_node_ex`/любого `[widget]` — одно состояние на кадр. Вызов
  внутри цикла по строкам паникует (`rendered twice`). Для повторяющихся строк объявляй
  `table<string; NarrativeState>` / `TreeNodeState` и передавай `[key]`; `with_id` даёт
  уникальный ImGui ID, но не отменяет проверку call site (пример — дерево компонентов в
  `PrefabInspector.das`).
- Это касается и «пустых» помощников раскладки: `same_line`/`separator`/`dummy` — такие же
  виджеты со своим глобальным состоянием на call site. `same_line()` в строке списка падает
  на второй строке, а паника внутри `child`/`window` оставляет открытым контейнер, и ImGui
  убивает редактор на `Missing EndChild()`. Поэтому у строки своё `table<string;
  EmptyMarkerState>` и вызов `same_line(ROW[key])`. Проверка — headless-рендер панели
  (`tools/tests/bundle_window.das`): компиляция такую ошибку не видит.
- **`var x : auto(T)` — параметр по значению.** Дженерик, который должен менять объект
  вызывающего, объявляется `var x : auto(T)&`; без `&` запись уходит в копию и теряется молча
  (форма Import Settings так «рисовала, но не сохраняла» ни одного поля). Это касается и
  промежуточного звена: дженерик, принимающий структуру целиком, тоже нужен с `&`. Сюита
  `tools/tests/generic_reference.das` держит это правило, включая enum-путь комбо.
- `Hierarchy` при смене `selected_eid` (viewport, спавн префаба, Inspector, `SetSelectedEntity`)
  один кадр принудительно раскрывает цепочку родителей и выбранный узел, а если узел вне
  видимой области — скроллит к нему (`SetNextItemOpen` + `SetScrollHereY`). Force снимается
  в конце кадра, поэтому выбранный узел можно свернуть обратно.
- `Relationship` для `Hierarchy` не обязателен: сущность без компонента (или с мёртвым
  `parent`) рисуется корнем, а всё, что не достижимо по цепочке `first_child`/`next`,
  добавляется отдельными корнями. `g_drawn` за кадр не даёт показать узел дважды.
- Загрузка сцены (`Scene::NotifySceneLoaded`) обнуляет `selected_eid`: `decs::restart()`
  заменяет lookup-таблицу, и id из прошлой сцены может быть за её границей. Любой
  `query(selected_eid)` в панели сначала проверяет `is_alive(selected_eid)` —
  `for_eid_archetype` индексирует `entityLookup` без проверки границ, и исключение в
  середине `window(...)`/`child(...)` оставляет стек ImGui открытым (`Missing EndChild()`).
  По той же причине в теле контейнера не должно быть `return` (см. выше): состояние
  рисуется через `if`/`else`, а не выходом из функции.

## Просмотр анимации (окно Animation)

- Панель — `editor/daslang/panels/scene/AnimationPreview.das`. Следует за выделением, как
  оверлей скелета: рига берётся `SkeletonDebug::SkeletonOf(selected_eid)`, поэтому выделять
  можно любую ноду модели, не только корень скелета. Проигрывание — **тот же путь, что в игре**:
  на корень рига ставятся `AnimSet`/`AnimPlayer` (оба `hidden, transient`), а позу пишет
  `Anim::AdvancePlayer`; отдельного «редакторского» сэмплера нет.
- Клипы лежат в артефакте модели (`AnimBinary`, id — `Skeleton.clips`), а читаются как файл по
  пути: `GetSubArtifactPath(GetAssetSourcePath(Skeleton.model), Skeleton.model, Skeleton.clips)`.
  Поэтому у рига есть `Skeleton.model` (guid модели, импортёр версии 20): кости ссылки на
  модель не хранят, а меши на нодах несут только uid меша.
- Сцена — это авторские данные, поэтому поза суставов снимается один раз при входе в превью и
  возвращается кнопкой **Stop preview** и при переходе на другой риг. Кнопка «остановлено»
  живёт в `g_stopped`: панель следует за выделением, и без этого флага следующий кадр снова
  занял бы тот же риг. Загрузка сцены стирает состояние (`Reset` из `OnSceneLoaded/Unloaded`),
  иначе снимок писался бы в сущности, которым достались переиспользованные eid.
- Артефакт читается асинхронно (`FileReader::GetFileSize/ReadFile` + `StartTask`), а
  декодируется в daslang — `tryengine/animation/AnimBinary` (`DecodeClips`). Формат проверяет
  `tools/tests/anim_decode.das`: он собирает артефакт побайтно с другой стороны и ловит
  расхождение раскладки, которое иначе видно только на живом импорте.

## Журнал (окно Log)

- Панель — `editor/daslang/panels/debug/LogWindow.das`; данные берёт `tryengine/core/Log` из
  `core::LogHistory` (два кольца на 4096 записей), куда пишут и C++, и скрипты. Отдельного
  списка строк в скрипте нет: скрипт читает готовое отфильтрованное представление.
- Колец два: `Session` — весь запуск, `Play` — текущая игровая сессия. Sink пишет в оба,
  пока Play идёт; `PlayMode` открывает и закрывает сессию (`Log::BeginPlaySession` /
  `EndPlaySession`), поэтому Play-кольцо чистится на Stop. Панель переключается вкладками
  `Session`/`Play`, сама следует за границей Play и при смене кольца заново применяет
  фильтр (он хранится в кольце).
- Фильтр применяется в C++ масками (`Log::SetFilter`), поэтому кадр стоит O(видимых
  строк), а не O(размера кольца). Кнопка Clear чистит выбранное кольцо, файл
  `logs/engine-<дата>.log` не трогает: файл — история запуска.
- Follow цепляется за `ViewNewestSequence()`, а не за `ViewCount()`: на полном кольце
  число записей уже не растёт, а новые строки приходят и вытесняют старые.
- Индекс строки может устареть между `ViewCount` и чтением (кольцо успело затёрть
  запись): `ViewMessage` вернёт пустую строку, и строка пропускается — это один кадр.
- Строка рисуется `PushStyleColor` + `TextUnformatted`, а не `TextColored`: сообщение —
  пользовательские данные и может содержать `%`.

## Текстура вьюпорта сцены (ImGuiPass)

- `SceneView`/`SceneGameView` рисуют `image(...)` по `VkDescriptorSet` из
  `GetEditorViewportTexture`/`GetGameViewportTexture`. Текстура вьюпорта лежит в
  `RGResourcePool` и получает новый `VkImageView` на каждую пересборку графа, то есть на
  каждый шаг ресайза панели. Поэтому набор кешируется по паре `(scope, tag)`, а не по view:
  старый набор уходит в `retired_sets_` и освобождается через `kMaxFramesInFlight` кадров.
  Кеш по view исчерпывал пул ImGui (64 набора) примерно за 64 шага ресайза, после чего
  бэкенд отдавал `VK_NULL_HANDLE` в `vkUpdateDescriptorSets` и приложение падало.
- `ImGui_ImplVulkan_InitInfo::CheckVkResultFn` выставляется в `ImGuiPass`: без него бэкенд
  молча глотает ошибки Vulkan, и первым симптомом становится SIGSEGV.
- Пока игра держит SDL relative mouse mode (`InputService::SetRelativeMouseMode`), `ImGuiPass`
  ставит `ImGuiConfigFlags_NoMouse`. Иначе ImGui получает относительное движение, и скрытый
  курсор наводится на панели и активирует чужие окна. При выходе из захвата пасс сам кладёт
  позицию курсора в очередь ImGui: после relative mode первого события движения ещё нет.

## Действия с контентом (EditorContent)

- Открытие сцены, дроп префаба и предпросмотр зависимостей билда — это одно и то же:
  «инвалидировать запись кеша → `LoaderRequest` → `await(Loader::Load(request))` →
  синхронное применение». Обёртка живёт в `editor/daslang/core/EditorContent.das`
  (`OpenScene`, `SpawnPrefab`, `ReleaseFailedLoad`), чтобы редактор не заводил второй
  читатель и не повторял разбор путей.
- Пути здесь редакторские: абсолютный из диалога, репозиторный `game/...` из дерева
  ассетов или авторский `content/...`. Загрузчик резолвит любой зарегистрированный путь,
  поэтому обёртка только регистрирует путь из диалога (`Assets::RegisterPath`) и снимает
  устаревшую запись (`Scene::InvalidatePath`, `Prefab::InvalidatePrefabById`); проверок домена на
  стороне загрузчика нет — они остались только у путей, которые называет сам документ.
- `SpawnPrefab` отдаёт `EntityId` через выходной параметр: корутина, возвращающая значение,
  не может `await` задачу загрузчика (ошибка «res only allowed for variants»), а void-корутина
  может.
- Провалившийся запрос оставляет загрузчик активным, пока не прочитан `Error()`.
  `ReleaseFailedLoad()` делает `Abort` перед каждым новым действием, иначе одно падение
  заблокировало бы все следующие.

## Prefabs и drag&drop моделей

- Импорт glTF пишет два editor-артефакта: `10` — `ModelAssetMap` (локальные трансформы,
  дети, `scene_roots`), `11` — плоскую pre-order композицию в формате `.prefab`
  (`EditorArtifactGuid::Prefab`). В артефакте `11` лежат локальные TRS; `CompilePrefab`
  компонует из них мировые `_world` в шаблоне, поэтому спавн не зависит от прохода.
- Оба артефакта — `target = Editor` и лежат в `artifacts/editor/<guid>/`: в пак они не
  попадают. Runtime спавнит `.prefab`, а не glb; glb можно дропнуть только в редакторе.
  Ссылки на них — пути: `sub` (10/11) означает вид артефакта и одинаков у всех моделей,
  поэтому `AssetPipeline` регистрирует их как `PathId(путь)` (`RegisterEditorArtifactPaths`)
  из `res.artifacts`/штампа импорта, в том числе на старте без реимпорта. Без этой
  регистрации `Assets::RequestText` не находит путь и префаб-артефакт не спавнится.
- `tryengine/world/Prefab.das` — единственный парсер/спавнер префаба. Формат — текст
  `EcsIO::ReadTemplate` (`version: u32 = 2`, `nodes: Node[]`), в узле нет `eid`,
  `relationship` и других runtime-компонентов: пишутся `parent: i32` (индекс узла в массиве,
  у корня поля нет) и `components: Component[]`, а `first_child`/`prev`/`next` выводятся из
  порядка массива. Проверяется, что родитель записан раньше ребёнка. `transform` в префабе
  локальный; мировые TRS компонуются при компиляции и едут в шаблоне готовыми компонентами
  (`_world`). `relationship` — одна структура `Relationship` на сущность, а не четыре
  `Relationship_*` компонента: спавн пишет её одним `set_direct_at`.
- Формат сцены хранит только авторские компоненты и `parentLocalId` — индекс сущности в
  массиве `entities`, как в префабе; корневая сущность поля не пишет, и его отсутствие
  означает корень. `eid` не пишется (DECS всё равно выдаёт новый при
  создании), а `relationship` собирается при загрузке. Сохранение определяется
  объявлением компонента, а не наличием writer'а у типа: scene save, prefab compile/save и
  загрузка спрашивают `EcsShouldSave(имя)`, то есть `%ecs(..., transient = false)`.
  `_world`, `Relationship`, `EditorCameraTag` объявлены `transient = true`, поэтому в файл
  не попадают; указатели `mesh`/`material` — компоненты-указатели, их отсекает
  `Type.tPointer`. `eid` — единственное структурное исключение. Видимость в Inspector —
  второй флаг `hidden` (`EcsShouldShow`); «Add component» — `!hidden` + `addable`.
- `SceneViewPort` принимает payload `Asset`: `.prefab` читается напрямую, glb/gltf — через
  `GetModelPrefabArtifactPath` (путь к `artifacts/editor/<guid>/11`, домена `content` у него
  нет — это репозиторный путь, который загрузчик резолвит как любой другой). Точка спавна — луч
  камеры редактора до плоскости `Z=0`; при взгляде выше горизонта — точка перед камерой.
- Кеш префабов живёт в `tryengine/content/AssetCache.das` (типизированная таблица `PrefabTemplate`
  в `tryengine/world/Prefab.das`), а не в C++ `ResourceManager`: префаб нужен DECS в daslang, у
  content-файлов нет guid в игре, а `spawn` синхронный. На диске файл остаётся
  ConfigFormat-текстом; в памяти лежит `PrefabTemplate` — узлы `PrefabNode` с parent/sibling
  индексами, авторской локальной позицией и готовым `ComponentMap`, поэтому повторный спавн
  не читает файл, не парсит и не разбирает имена полей. CF-дерево после компиляции
  выбрасывается; строки, запечённые в байты компонентов, держит
  `PrefabTemplate.strings` (`ComponentValue` их не считает). После сохранения префаба
  `AssetCache::Store` кладёт новое значение сразу, так что следующий `Prefab::Spawn` видит
  записанное; дроп из Asset Browser сначала делает `Prefab::InvalidatePrefabById`, чтобы
  загрузчик перечитал изменённый файл, а не отдал готовый кеш.
- Спавн идёт группами по набору компонентов (`PrefabTemplate.groups`, считается в
  `CompilePrefab`): на группу один `create_entities_from_cmp` вместо `create_entity` на
  сущность, компоненты копируются в архетип готовыми байтами, `relationship` пишется
  одним `set_direct_at`, позиция корня — тоже `set_direct_at`. `update_entity` в спавне не
  используется: он копирует всю строку сущности, чтобы поменять четыре ссылки. Порядок
  компонентов в архетипе позиционный, поэтому шаблон не должен опираться на порядок `set`
  в другом коде. `CompilePrefab` — публичная точка «разобранный документ →
  `PrefabTemplate`», через неё пробники гоняют реальный префаб из текста без файлов;
  сцена компилируется так же (`Scene::CompileScene` → тот же набор), создание сущностей
  общее — `EntitySet::CreateEntities`.
- Полного прогрева префабов больше нет: `Prefab::RefreshContent` и
  `Assets::ContentManifest` удалены. Читает префаб только `Loader::Load`
  (`LoaderRequest::AddDocument`/`AddBundle`), кладёт значение в `AssetCache` и добавляет
  меши/материалы в прогресс; `Prefab::Spawn("props/sword.prefab", origin)` после этого —
  hit кеша и `EntityId`. Путь пишется относительно `content/` или полным; расширение
  обязательно.
- Дроп префаба (`SceneViewPort::SpawnDroppedPrefab` → `EditorContent::SpawnPrefab`) идёт тем
  же путём, что игра: инвалидация записи кеша, `LoaderRequest` + `await(Loader::Load(request))`,
  затем синхронный `Prefab::SpawnById`, поэтому изменённый файл не спавнится старым.
  `Prefab::SavePrefabFromEntity` пишет текст
  через `FileReader::WriteFile` (файловый менеджер сам создаёт папки), сразу кладёт его в
  кеш и обновляет дерево ассетов.
- `editor/daslang/panels/scene/PrefabInspector.das` выключен: панель обходила CF-дерево префаба, а его
  больше нет (компилированный префаб хранит готовые компоненты), и её модель
  взаимодействия всё равно требует переделки. Файл оставлен заглушкой, панели нет в меню
  Window. Спавн идёт через drag&drop из Asset Browser (запрос в загрузчик + синхронный
  `Prefab::Spawn`).
- `PrefabAuthoring.SaveSelectionAsPrefab` (File → Save Selection as Prefab...) сериализует
  выделенную ветку в pre-order и выкидывает `eid` и всё, у чего нет writer'а
  (`relationship`, `_world`, указатели `mesh`/`material`, `editorCameraTag`); позиция корня
  обнуляется (rotation/scale сохраняются), дерево ассетов обновляется.
- Сборка идёт от `game/bundles/*.bundle`: один бандл — один `<имя>.pak` в
  `<build>/bundles/`. Документ перечисляет `documents` (key+path), `assets` (key+path) и
  `requires` (имена). `BuildSystem` сам выводит зависимости (меши/материалы из документов,
  шейдеры/текстуры из материалов, дефолтные материалы мешей), поднимает общие ресурсы к
  ближайшему общему предку и падает, если общего предка нет. Каталог `key -> (kind, uid)`
  едет в паке, `uid -> авторский путь` — метаданными. `PakManager` монтирует паки до
  запуска скриптов, `Loader` делает имена видимыми через `MountBundle`.
- `game_client` не прогревает контент: `GameApp::Init` только монтирует паки и грузит
  `script_pak`, а `GameStart` собирает `LoaderRequest` и запускает
  `StartTask(Loader::Load(request, @@OnLoaded))`. Задача читает документы бандлов
  через `tryengine/content/Assets`; когда всё готово, `OnLoaded` синхронно применяет сцену из
  `AssetCache` и спавнит префабы. В редакторе Play тот же путь: loose-файл читается тем
  же API. `PlayMode.BeginPlay` до `GameStart` снимает снимок (DECS-heap, `SceneState`,
  выделение), а `EndPlay` делает `Loader::Abort` и возвращает снимок, включая
  несохранённые правки.
- `mem_archive_save/load` (Play/Stop и hot reload) восстанавливает строки компонентов, но
  **обнуляет сырые указатели**: `mesh`/`material` остаются в архетипе со значением null.
  Поэтому после `mem_archive_load` и `EcsApplyRegistry` (он возвращает в свежую кучу
  объявленные типы компонентов, которые `decs::restart` стирает) `Model::ReapplyPointers()`
  зовут `PlayMode.EndPlay` и `tryengine/ecs/LiveEcs` (hot reload: он же делает `restart` и
  `EcsApplyRegistry`). `ReapplyPointers` заново
  резолвит авторский `model` каждой сущности в указатели (ресурсы к этому моменту
  резидентны) и сбрасывает кеш `ApplyToEntity`. Без этого все модели после Stop невидимы,
  пока их не выберешь в Инспекторе — тот же `ApplyToEntity` починит только выбранную.

## Окно Bundles

- Панель — `editor/daslang/panels/build/BundleWindow.das`, вызов из `DrawEditor` рядом с Build Manager,
  пункт меню Window → Bundles. Это **единственный писатель** `game/bundles/*.bundle`:
  сборка (`BuildSystem`) и Play только читают эти файлы, поэтому окно держит свой reader и
  writer (через `tryengine/content/ConfigFormat` + `from_CF`), а валидатор зависимостей остаётся в
  сборке. Версия формата — 1 с обеих сторон; меняешь её — меняешь обе.
- Источник данных — C++ (`BuildSystem::ListBundles`/`ReadBundleText`/`WriteBundleText`,
  экстерны `list_bundles`/`read_bundle_text`/`write_bundle_text`/`bundle_uid_conflicts`).
  Список приходит одной строкой через `\n`: в биндинге нет типа «массив строк», а окну
  хватает `split`. Имя бандла (оно же имя файла и имя пака) проверяет C++ перед записью:
  буквы, цифры, `_`, `-`, не больше 128 — иначе скрипт мог бы выйти из каталога.
- Дроп из Asset Browser — тот же payload `Asset`, что у вьюпорта: читается как `AssetItem`
  (`{guid, ext, name, path}`, раскладка `AssetDrag` из `AssetBrowser.das`). Вид ресурса
  выводится из расширения пути (`BundleKindOfPath` — зеркало `KindOfSource` в сборке:
  добавляешь вид, правь обе стороны), сцены/префабы идут в `documents`, остальное — в
  `assets`.
  Ключ по умолчанию — путь от корня домена с расширением (`game/assets/ui/logo.png` →
  `ui/logo.png`), и его можно переименовать в строке. Ключи уникальны в бандле.
- Удаление строки и снятие `requires` откладываются до конца обхода: `erase` под
  `for (at in range(length(...)))` сдвигает индексы, и следующая итерация читала бы за
  границей массива.
- `.uid` рядом с бандлом — ошибка, а не мусор: у бандла нет идентичности. Проверку делает
  один обход каталога (`ScanBundles`), поэтому её видят сборка (падает), Play
  (`RegisterLooseBundles` пишет в лог) и окно (красная строка).
- Кнопка **Build** берёт папку сборки из BuildSettings (`BuildManager.CurrentBuildDir`) и
  зовёт тот же `CreateBuild`, что и Create Build; сборка асинхронна, результат — в Log.
  Сначала надо сохранить: кнопка отказывает при несохранённых правках.
- `SelectBundle` и `AddDroppedAsset` публичные не для красоты: это то, что делают клик по
  списку и дроп, и то, чем `tools/tests/bundle_window.das` рисует панель без мыши. Панель —
  строки, а повторный call site виджета видно только при отрисовке (см. выше).

## Transform и editor camera

- `Transform` — один компонент `transform`: обычная структура `position/rotation/scale`
  с identity-дефолтами. Его правит Inspector и сохраняет сцена; `default<Transform>`
  больше не даёт нулевой scale. `_world` — производный компонент **того же типа**
  `Transform`, объявленный как `%ecs~("_world", type<Transform>, hidden = true,
  transient = true) %%`: `tryengine/ecs/TransformSystem` разворачивает Relationship-иерархию
  каждый кадр, его читает `Render.das`. Второй структуры под мировую позу нет — поля те же,
  поэтому и композиция одна. `_world` не сохраняется и не виден в Inspector, но остаётся
  зарегистрированным типом, который проверяет валидация архетипов.
- **Имя аргумента в `query` — это имя компонента** (для не-шаблонных компонентов). Поэтому
  `query() $(transform : Transform)` видит `transform`, а `$(t : Transform)` — компонент `t`
  и молча не находит ни одной сущности. Для шаблонов (`camera : Camera`) имя не важно: они
  разворачиваются по префиксу. Опечатка в имени запроса не диагностируется: валидация
  проверяет архетипы (создание компонента), а не текст `query`, — проверяй имена.
- `UpdateWorldTransforms` вызывает тот цикл, который владеет миром: `EditorUpdate` в Edit,
  `GameUpdate` в Play; `EngineUpdate` только тикает время и async-задачи. Проход идёт один
  раз за кадр, в конце цикла, до `Render`. Меняешь сцену из скрипта — правь `transform`,
  не `_world`.
- **Проход никогда не добавляет `_world`.** Добавление компонента переводит сущность в
  другой архетип и копирует всю строку; на первом проходе после создания это стоило
  ~6.6 µs/сущность — дороже всего остального прохода. Поэтому `transform` и `_world`
  применяются вместе в момент создания: `TransformSystem::ApplyEntityTransform(cmp, ...)`
  (editor-камера, `Hierarchy` → New Entity, `QuadTree`), `CompilePrefab` кладёт готовый
  `_world` в шаблон, `Scene::Load` — при разборе полей сущности. Сущность, созданная без
  `_world`, просто остаётся без мировой позы: проход её молча пропускает.
- `UpdateWorldTransforms` обходит лес **вниз**: корни — `relationship.parent == INVALID`
  или родитель без `transform` (сирота), дети — по `first_child`/`next`, поэтому родитель
  всегда скомпонован раньше потомка. Порядка «родитель раньше ребёнка» в итерации DECS нет,
  поэтому проход строит **рабочий список кадра**: один скан собирает `eid`, ссылки и
  локальный `transform` в `array<TransformNode>` (индекс — id сущности, `stamp` отличает
  запись этого прохода от остатка прошлого), обход компонует позы в этом списке, второй скан
  пишет `_world` прямо в архетип через `var _world : Transform&` в запросе. Список целиком
  пересобирается из DECS каждый кадр и авторитетных данных не хранит: между кадрами ничего
  не кешируется, поэтому нечего сбрасывать после `decs::restart` (нужен только
  `EcsApplyRegistry` для реестра типов). Композиция через запрос на сущность вместо списка
  замерена в 4 раза медленнее. `update_entity`/`commit` в проходе нет.
  Замер на 1020 сущностях одного леса (JIT, 200 проходов, три прогона): 0.050–0.055
  µs/сущность в статике, при сдвинутых корнях и на первом проходе после сборки сцены.
  Прежняя реализация в том же стенде: 0.067 / 0.103 / 0.070 — новый проход быстрее в 1.3
  раза на статике и в 2 раза при сдвинутых корнях, при вдвое меньшем файле (165 строк
  против 335).
- `CompilePrefab` компонует мировые TRS один раз (узлы pre-order, родитель раньше ребёнка) и
  хранит их и в `values` как `_world`, и в `PrefabNode.world`. Спавн копирует готовые байты
  и сдвигает `_world.position` каждого узла на `origin`, поэтому префаб стоит на месте сразу
  после спавна, без прохода. Сцена после `commit()` зовёт `UpdateWorldTransforms()` сама:
  к этому моменту цикл кадра ещё не дошёл до финального прохода, иначе дети один кадр
  показывались бы в локальных позах.
- Формат префаба — `EcsIO::TEMPLATE_VERSION` (`version: u32 = 2`), узел несёт
  `components: Component[]` с `Tag`, `Transform` и `ModelRender` (uid авторитетного материала,
  ноль — дефолт меша). Импортёр glTF (`GetVersion() == 14`) пишет префаб-артефакт в том же
  формате и печёт материал по умолчанию в шапку меш-артефакта, поэтому старые артефакты
  переимпортируются. `Prefab::BuildPrefabTextFromEntity` обнуляет `transform.position`
  корня, rotation/scale сохраняет.
- Профиль прохода на 10 000 сущностях (JIT): скан двумя `query` ~0.08 µs/сущность, обход с
  композицией и сравнением ~0.27. Прямой обход `decsState.allArchetypes[...]` пробовали — на
  скане он *медленнее* (0.21 µs/сущность: ручной `memcpy` и поэлементные копии дороже
  страйд-итератора `query`), а скан — только ~20% стоимости прохода, так что смысла в нём
  нет. Реальная цена — вызов обхода на сущность и `SameTransform`. Если сцена вырастет, надо
  оптимизировать обход (без рекурсии, векторное сравнение) или вводить dirty-метки от
  писателей `transform`, а не менять скан.
- `EditorStart` подписывается на `RegisterSceneLoadedListener` и вызывает `LoadEmptyScene`:
  начальная пустая сцена — такой же load-event, как файл. Event создаёт editor-камеру на
  любой загрузке сцены, включая Play: камера помечена `editorCameraTag`, поэтому game
  camera query и `GameUpdate` её игнорируют, а `Mover` и Scene viewport продолжают
  работать. `GameStart` сам editor-камеру не создаёт; в standalone-игре слушателя нет,
  поэтому её там нет.
- Editor-камера помечена `editorCameraTag`, поэтому `Mover` двигает только её. `Scene.das`
  не пишет такие сущности в файл, а `UnloadActiveScene` (restart DECS) их убивает; в сцене
  всегда одна editor-камера.

## Transform gizmo

- Отрисовка и ввод разделены намеренно. `GizmoPass` (`editor/src/render/GizmoPass.cpp`,
  шейдер `engine_content/shaders/Gizmo.slang`) строит треугольники стрелок,
  плоскостей и колец на CPU и рисует их поверх `SceneColor` без depth-теста; мышь он не
  читает. `editor/daslang/panels/scene/Gizmo.das` владеет режимом/пространством, экранно-постоянным
  размером, аналитическим picking'ом и драгом. Picking идёт по точным формам ручек в
  локальном пространстве гизмо: те же константы (`AXIS_HIT_RADIUS`, `RING_RADIUS`,
  `PLANE_HIT_LOW/HIGH`) продублированы в `GizmoPass.cpp`, поэтому меняешь форму — меняй
  обе стороны.
- Кольца rotate-гизмо делятся на переднюю и заднюю половины относительно камеры
  (`camera_dir` в локальных осях гизмо): задние дуги всех колец идут первыми с альфой
  `kRingBackAlpha` (у подсвеченной — 0.55), передние — последними, подсвеченное кольцо
  рисуется последним внутри прохода. Без depth-теста это единственный способ получить
  правильный порядок: иначе задняя половина одного кольца ложится поверх передней половины
  другого и гизмо читается как клубок. Тёмного outline-кольца нет — оно рисовалось до
  цвета и так же резало соседние кольца.
- Все осевые ручки «переворачиваются» каждый кадр: знак направления оси берётся из
  `dot(camera_dir, axis)` в локальных осях гизмо, поэтому стрелки и кубы масштаба растут
  в сторону камеры, а квадрат плоскости лежит в обращённой к ней четверти. Picking
  повторяет то же правило (`AxisSign` и `PlanePointInHandle`, `camera_dir =
  normalize(local.origin)`), иначе кликабельная область осталась бы с обратной стороны.
  Драг от знака не зависит: он работает с параметром полной прямой. Плоскости рисуются
  от дальнего к ближнему по расстоянию до камеры, чтобы ближний квадрат ложился поверх
  дальнего.
- Id ручек — общий контракт: `0..2` оси X/Y/Z, `3` центр (только uniform scale), `4`
  плоскость XY (нормаль Z), `5` YZ (нормаль X), `6` XZ (нормаль Y), `-1` — ничего.
  Раскладка Unity-подобная: у Translate нет центральной ручки (свободного перетаскивания по
  плоскости камеры), плоскости стоят впритык к центру (`kPlaneLow/kPlaneHigh` 0.02..0.42, внутренний угол у самого центра),
  у Scale нет плоскостей — только оси с кубами и центральный куб равномерного масштаба.
  Picking повторяет это: центр проверяется только в Scale, плоскости — только в Translate.
  `GizmoDrawState` в `Gizmo.das` помечен `[cpp_layout]` и зеркалится
  `tryeditor::GizmoDrawState` в `GizmoPass.hpp`; размер проверяется `static_assert` (48 байт).
- Один юнит меша гизмо равен одному юниту picking-пространства. По умолчанию размер
  экранно-постоянный: `2 * depth * tan(fov/2) * (90 / viewport_height)`, то есть ось
  примерно 90 px на любой дистанции (компактнее прежних 120 px). `Gizmo` → `Scale With Distance` (`V`) выключает это
  и даёт фиксированный мировой размер `GIZMO_WORLD_SIZE` (0.4 юнита); picking читает тот
  же `GizmoSizeFor`, поэтому попадание всегда совпадает с картинкой. Нижнего зажима у
  размера нет — при включённом масштабировании гизмо и его ручки уменьшаются вместе с
  глубиной.
- Состояние для отрисовки собирает `UpdateGizmoDrawState` из `EditorUpdate` (до рендера),
  а интеракция — `UpdateGizmoInteraction` из `DrawSceneViewPort` (после того, как ImGui
  знает реальную позицию мыши и hover). Из-за этого картинка отстаёт от курсора на один
  кадр; это осознанный компромисс, зато нет пересчёта координат окна и DPI.
- `PickingPass` спрашивает `IsGizmoDragging` и не выбирает объект, пока тянется ручка:
  иначе клик по стрелке выделял бы меш за ней. После правки `transform` гизмо зовёт
  `UpdateWorldTransforms` само — ждать следующего кадра нельзя, объект
  отрисовался бы на кадр позже ручки; лишний проход стоит ~0.05 µs/сущность.
- Scale-ручки редактируют `meshScale`, если он есть у выбранной сущности (коробки
  ProBuilder), иначе `Transform.scale`. `SelectedTarget` подставляет `meshScale.scale` в
  `GizmoTarget.scale`, поэтому `GizmoDelta.scale` — множитель от размера коробки, а
  `ApplyDeltaToSelection` пишет новый `meshScale` и не трогает transform; `_world` при этом
  не меняется, проход поз не нужен. Коллайдер подтягивает `SyncBoxColliders` в
  том же кадре после вьюпорта. Масштабировать именно transform у такой сущности можно
  только через Инспектор.
- Драг устроен как «полный дельта от старта», а не шаг за шагом: `GizmoTarget` хранит
  стартовые world position/rotation и локальный scale, `GizmoDelta` отдаёт world-смещение,
  world-поворот и множитель локального scale. Это же API рассчитано на будущий редактор
  коллайдеров: в `scale` можно передать экстенты бокса и применить `delta.scale`.
- Шейдер — такой же ассет, как `Grid.slang`: первый запуск редактора импортирует его и
  создаёт артефакты в `engine_content/artifacts/` (они генерируются и в git не коммитятся,
  см. корневой `AGENTS.md`). Без запущенного редактора папки с новым guid нет — это нормально.
  Исходник лежит в `engine_content/shaders`, общий код — в `engine_content/shader_modules`.
- Горячие клавиши: `W`/`E`/`R` — move/rotate/scale, `X` — world/local, `V` — scale with
  distance, `Ctrl` при драге — снап (0.5 юнита, 15°, 0.05 scale). Пока зажат RMB (полёт
  камеры), W/E/R не переключают режим. Те же действия есть в меню `Gizmo`. Читаются они
  напрямую в `ProcessGizmoHotkeys`, а не через `EditorHotkeys`: фреймворк регистрации не
  должен быть единственной точкой отказа для базового переключения режимов. `ProcessHotkeys` не срабатывает, пока клавиатуру захватил ImGui-виджет
  (`IsEditorTextInputActive` из `Module_TryEditor.cpp`).

## Экраны игрового UI

- Панели **Screens** и Edit-превью больше нет: `editor/daslang/UiScreens.das` удалён.
  Экраны — обычные функции `Draw()` из `game/scripts/Screen*.das`, их показывает
  `GameUpdate()` в Play последней фазой кадра (тот же вход, что у `game_client`).
- В Edit игра не запущена: `EditorUpdate` объявляет пустой UI-кадр (`Ui::Begin`+`Ui::End`),
  чтобы на `SceneGameView` не остался HUD от прошлого Play (список команд очищается только
  при открытии кадра). Игровые бандлы в Edit не грузятся, `GameStart` их не просит.
- `Pause` замораживает gameplay, но не UI: `EditorUpdate` всё равно зовёт `GameUpdate`,
  который через `CanRun` в `Game.das` видит остановленный `game_world_clock` и не запускает
  fixed-цикл, но всё равно объявляет UI последним. `StepPlay` (`PlayMode.das`) делает один
  `TimeStepOnce` и зовёт `GameUpdate`.
- Тему (`Ui::SetTheme`) ставит `GameStart` при входе в Play и `ApplyReloadState` после
  горячей перезагрузки; `[init]` в игре её больше не ставит.
- Клик по `SceneGameView` в Edit не конфликтует с редактором: гизмо и `PickingPass` читают
  мышь `SceneView` (редакторская камера), а UI живёт в game scope.

## Текстуры и настройки импорта

- `TextureImporter` (`.png`/`.jpg`/`.jpeg`) — обычный импортёр новой архитектуры: настройки в
  `.meta` (`format`, `generate_mips`, `max_size`, `filter`, `wrap`), один runtime-артефакт `.tex`
  под main guid. Запекание — `TextureBaker::BakeTexture` (sync, без IO), поэтому
  `tools/agent/texture-probe.sh` гоняет тот же код без редактора. Меняешь содержимое
  артефакта — поднимай `TextureImporter::GetVersion()`.
- `TextureProcessor` теперь умеет и сжатые (BC через rdo_bc), и несжатые 8-битные форматы
  (`r8`, `rg8`, `rgba8`, sRGB) и принимает `generate_mips`/`max_size`. Для UI спрайтов
  ставьте `rgba8_srgb`, `generate_mips = false`, `wrap = clamp`.
- `.meta` — документ ConfigFormat из двух блоков: `header` (`guid`, `importer_type`,
  `sub_assets`) и `settings` (настройки импорта). C++-сторона — `AssetMetaHeader.hpp`
  (`ParseAssetMeta`/`WriteAssetMeta`, `MetaSettingsCodec<T>` рядом с типом настроек в
  `editor/include/editor/import/*.hpp`); daslang-зеркало полей — `ImportSettings.das`.
  Имена полей, типы и значения по умолчанию обязаны совпадать: поле, добавленное в C++,
  появляется в форме только после правки зеркала, а сохранение из формы пишет только
  известные ей поля.
- Панель **Import Settings** (`editor/daslang/panels/assets/AssetSettings.das`) раскладывает
  `settings` на поля по структуре (`apply` + аннотации `@caption`, `@choices`,
  `@multiline`), а не показывает сырой текст. Идентичность (`guid`, `importer_type`,
  `sub_assets`) только читается: на guid ссылаются материалы, сцены и пак. Сохранение
  проверяет, что документ разбирается кодеком импортёра (`IAssetImporter::ValidateMeta`),
  кнопки **Reimport** / **Save & Reimport** ставят переимпорт в очередь
  (`AssetPipeline::RequestReimport`, фоновая задача). После записи артефактов main thread
  сбрасывает ресурс и зависимые материалы; скрипты узнают об этом по
  `AssetReimportGeneration`. Форма рисуется и проверяется без GUI тестом
  `tools/tests/import_settings.das` (headless ImGui).
- Перед формой панель рисует превью выбранного файла (`editor/daslang/panels/assets/AssetPreview.das`):
  картинку у текстуры и шрифта (у шрифта — SDF-атлас), начало исходника у шейдера,
  материала, сцены, префаба и бандла, подсказку про вьюпорт у модели. Превью — это
  **импортированный** ресурс, а не пере-запекание: при несохранённых настройках видно
  прошлый импорт, о чём панель пишет рядом с Save. Превью одно на кадр: дескрипторы
  выдаёт пул `ImGuiPass` (не больше 16), поэтому списка миниатюр в Asset Browser нет.
  Текст кешируется по паре путь + serial выбора, иначе панель читала бы диск каждый кадр.
  Размер картинки берётся у `TextureSampler.width/height` — это результат импорта, так что
  `max_size` виден в пропорциях превью. Проверка — `tools/tests/asset_preview.das`
  (headless ImGui; путь с загруженным дескриптором требует редактора).

## Шрифты игрового UI

- `FontImporter` (`.ttf`) — единственный импортёр шрифтов: `FontBaker` печёт SDF-атлас
  (`stbtt_GetGlyphSDF` + `stbrp`) в один runtime-артефакт `FontBinary`, без внешних
  инструментов и без растеризатора в рантайме. Реализации stb живут в `FontBaker.cpp`,
  поэтому `tools/font_probe.cpp` собирает тот же TU и проверяет запекание без GUI.
- Настройки запекания (`em_size`, `px_range`, `padding`, размер атласа, `ranges`) лежат в
  `.meta` ассета: перезапекание не требует правок кода. Меняешь содержимое артефакта —
  поднимай `FontImporter::GetVersion()`.
- Импортируемый `.ttf` объявляется в бандле `game/bundles/game.bundle`
  (`key = "ui/body.ttf"`, `path = "assets/fonts/..."`), а стили ссылаются на ключ
  (`UiStyle(font = "ui/body.ttf")`). Сборка кладёт шрифт в пак `ui`, остальные бандлы его
  `require`. В редакторе шрифт работает как loose-артефакт, в игре — из пака `ui`.
- Инструкция для человека — `game/assets/fonts/README.md`; проверка —
  `tools/agent/font-probe.sh game/assets/fonts/<Font>.ttf`.

## ProBuilder: расстановка примитивов

- Панель — `editor/daslang/panels/scene/ProBuilder.das`. Инструмент — режим вьюпорта: `B` включает/выключает,
  `Esc` снимает; в Play он принудительно выключается из `EditorUpdate`.
- **Размер коробки не в `Transform.scale`.** Unit-куб `editor/assets/meshes/unit_box.mesh`
  (MeshBinary v4, 24 вершины, 36 индексов, позиции в `[-0.5, 0.5]`) масштабируется
  компонентом `meshScale : MeshScale` (`scale : float3` в `Types.das`). `Render.das` умножает
  его на `_world.scale` при сборке матрицы отрисовки, поэтому `Transform` остаётся позой
  объекта: Scale-ручки гизмо меняют `meshScale`, а `transform.scale` — только Инспектор.
  `Render.das` делает это двумя `query` (`meshScale` / `REQUIRE_NOT(meshScale)`), а не
  `get_component` на каждую сущность кадра: обычный путь остаётся одним сканом.
- Размер в `meshScale` — метры, потому что меш unit-куба; `boxCollider.half_extents` —
  `abs(meshScale.scale * transform.scale) / 2`. `SyncBoxColliders` обновляет коллайдер и для
  новых коробок, и для старых без `meshScale` (у них размер был в `Transform.scale`). Маркер —
  тег `PB Box`, он сохраняется в сцене; переименовали тег — синхронизация выключена.
  Размер выбранной коробки правится в самой панели (`Selected box size`), в Инспекторе
  (`meshScale.scale`) и Scale-ручками гизмо (см. Transform gizmo); позиция и поворот — обычные
  Translate/Rotate. Коллайдер и отрисовка обновляются сразу.
- Место и поверхность — CPU-рейкаст в `ProBuilder.das` по локальному AABB каждого меша:
  `Mesh::bbox_min/bbox_max` заполняет `MeshLoader` из `MeshHeader`, в скрипт их отдают
  `GetMeshBoundsMin/Max` (`Module_Resources.cpp`). Луч переводится в локальное пространство
  сущности аналитически, поэтому `t` — общий мировой параметр для всех кандидатов; ближайший
  меш даёт точку контакта и нормаль. Для unit-куба это точно, для сложного импортированного
  меша — приближение по AABB (CPU-треугольников у меша нет). Плоскость `Z=0` — фолбэк, если
  мешей под лучом нет.
- Кадр расстановки строится в момент клика: локальный Z — нормаль поверхности, X/Y — оси в
  плоскости. На полу X/Y — мировые X/Y, на стене Y — проекция мировой Z, X — горизонталь.
  Галочка `Vertical walls` на горизонтальной поверхности подменяет нормаль на ближайшую
  горизонтальную ось к направлению на камеру: стена встаёт в точке контакта и смотрит на
  пользователя. Клик ставит `Default size` в клетку под точкой контакта, драг — прямоугольник
  по клеткам; X/Y задают размеры вдоль поверхности, Z — высоту на полу или толщину стены.
  `Snap to grid`/`Grid step` управляют сеткой; с выключенным снапом коробка начинается точно
  в точке контакта. Превью рисуется повёрнутым по кадру.
- Пока инструмент armed, `SceneViewPort` не зовёт `UpdateGizmoInteraction` (вместо этого
  `CancelGizmoInteraction`), а `UpdateProBuilderPlacement` вызывает
  `ConsumeSceneViewportClick` — он гасит `scene_viewport_mouse.pressed` до `PickingPass`, иначе
  один клик и ставил бы коробку, и выбирал/тянул объект за ней. Порядок в `DrawEditor` важен:
  `DrawProBuilder` → `DrawSceneViewPort` → `UpdateProBuilderPlacement`; `DrawEditor` идёт из
  `ImGuiPass::Collect`, а `PickingPass` собирается позже.
- Материал — `editor/assets/materials/grid.mat`, шейдер — `engine_content/shaders/
  GridMaterial.slang` (обязательный `.meta` с guid; шейдер импортируется на старте редактора).
  Вершинный путь и push constants он берёт из `engine.geometry` / `engine.opaque`, а не
  копирует из `Standard.slang`.
  Сетка рисуется в объектном пространстве с линиями на границах коробки: 1 м — одна клетка
  при любом размере. Плоскость грани выбирается по **локальной** нормали (`localNormal` из
  вершинного шейдера): по мировой нормали повёрнутая стена теряла одну ось сетки (были только
  вертикальные полосы). Граница грани рисуется отдельной линией, поэтому даже стена высотой
  1 м имеет видимые верхнюю/нижнюю линии, хотя промежуточной горизонтальной клетки у неё нет.
  Параметры `albedo_color`, `line_color`, `cell_size`, `line_width` редактируются панелью
  Material.
- Меш лежит в `editor/assets`, а не в `assets` и не в `game/data`: это авторитетный файл
  без импортёра, но принадлежит инструменту редактора. id — uid из sidecar
  (`editor/assets/meshes/unit_box.mesh.uid`). Все меши кита пересоздаёт
  `python3 tools/agent/make-primitives.py`; файлы коммитятся, потому что авторитетный домен
  не импортируется. Проверка без GUI — `tools/agent/mesh-probe.sh`. Меняешь `MeshVersion` —
  обнови скрипт и probe.
- Прогрев ассетов — `ProBuilderStart()` из `EditorStart`, не `[init]`: module init выполняется
  и под CLI-гейтом, где нативные биндинги `tryResources` не имеют `TryengineContext`.
- `MeshScale` — сохраняемый компонент, поэтому старые сцены без него читаются (коробки с
  `Transform.scale` продолжают работать), а новые сцены требуют пересборки `script_pak` для
  `game_client`: редактор грузит `Render.das` из исходников, игра — из пака.


## Меши и примитивы: политика

- Меш — это геометрия, а не композиция. Импортированная модель живёт в `game/assets`/`.glb`
  (`.meta` + артефакты), авторский меш — авторитетный файл без импортёра, id — uid из
  `<файл>.uid`. Авторский меш кладётся туда, кому он принадлежит: игровые меши — в
  `game/data/meshes`, меши инструментов редактора — в `editor/assets/meshes` (новый домен
  `StorageDomain.Editor`, тот же scan, что у `Content`/`Data`).
- `editor/assets` не является asset-доменом: у файлов нет `.meta`, импортёр их не трогает, а
  `RegisterAuthoritative` заводит `.uid` при первом сканировании. Сцены адресуют меш uid,
  поэтому перенос файла вместе с `.uid` id сохраняет; сборка пака находит его через
  `ReadAssetBytes` по uid, как любой авторитетный ресурс.
- Кит примитивов — `editor/daslang/panels/scene/Primitives.das`: куб, сфера, капсула,
  цилиндр, плоскость. Меши — unit-размера в `editor/assets/meshes` (куб 1 м, сфера диаметром
  1 м, капсула 1x2 м, цилиндр 1x1 м, плоскость 1x1 м), материал —
  `editor/assets/materials/default.mat`. Создание даёт обычную сущность `Tag` + `Transform` +
  `ModelRender` (+ коллайдер) и пишется в историю. Вход — верхнее меню **Create** (Cube,
  Sphere, Capsule, Cylinder, Plane, Point Light); отдельной панели у кита нет. Пункт меню
  ставит примитив в центре вьюпорта на полу, поднимая его на половину высоты.
- Пустой/новый сцен (`Scene::Create`) получает `Point Light` в `Editor.OnSceneLoaded`:
  пустая сцена иначе рендерится без света, пока автор не добавит его руками.
- Инспектор для `ModelRender` показывает производные данные меша: путь, маску атрибутов
  (`DescribeMeshAttributes(GetMeshAttributeFlags(...))`) и материал по умолчанию из шапки
  артефакта. Поле `mesh` остаётся uid: по маске видно, какой материал можно повесить
  (фильтрация пикера — `MaterialCompat`).
- Префаб-артефакт glTF (`artifacts/editor/<guid>/11`) — это текст `EcsIO::ReadTemplate`, а не
  старый формат `localId/tag/model`. Версия — `EcsIO::TEMPLATE_VERSION` (2), записывается
  `components[]` с `Tag`/`Transform`/`ModelRender`; C++-зеркало — `kPrefabTemplateVersion` в
  `GltfImporter.cpp`. Меняешь шаблон — поднимай обе константы и `GltfImporter::GetVersion()`
  (сейчас 14), иначе drag&drop модели в вьюпорт читает пустой план; `tools/tests/prefab_version.das`
  держит версию, `tools/agent/gltf-probe.sh` — импорт без GUI.
