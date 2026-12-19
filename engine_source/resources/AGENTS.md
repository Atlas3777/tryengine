# resources — локальные правила

Дополнение к корневому `AGENTS.md`: здесь только контракт идентичности ресурсов и
границы слоя.

## Идентичность

- `uint64_t` — единственная идентичность в рантайме и паке. Два вида ресурсов:
  - импортируемый (`game/assets`, `engine_content/assets`, `game/shaders`,
    `engine_content/shaders`): `.meta` с guid, суб-ассеты `CombineID(main_guid, имя)`,
    артефакт `artifacts/<main>/<sub>`;
  - авторитетный (`game/content`, `game/data`): uid из sidecar `<файл>.uid` (десятичное
    число + `\n`), он хранится в git. Сканер считает `.uid` sidecar'ом и в деревьях не
    показывает; в пак он не едет.
- `.uid` пишет редактор при первом сканировании (`EnsureAssetUid`), дальше только читает.
  Переименование/перенос id сохраняют; копия с sidecar получает новый id (`AdoptUid`).
- Путей как идентичности нет. `core::PathId` остался только для сгенерированных
  editor-артефактов и ключей папок `UiTree`; авторитетный файл через него не адресуется.
- `AssetRegistry`: `id -> AssetLocation` и индекс `авторский путь -> id`; авторитетные файлы
  регистрирует `AssetPipeline`, артефакты импорта — `RegisterArtifactPaths`, контент пака —
  `PakManager`. `ResolvePath` — единственный способ получить id из авторского пути.
- Имя — виртуальный путь каталога бандла (`props/sword.prefab`, `ui/logo.png`), само по себе
  в id не переводится. Каталог хранит `AssetRegistry` (`AddBundle`/`MountBundle`/
  `ResolveCatalog`, скоуп `bundle::key`). `AssetRef` остался для редакторских ссылок; в
  документах и компонентах строк-ссылок нет.
- Пак — рантайм-форма бандла и единственный контейнер: имя, `requires` (имена бандлов),
  каталог `key -> (kind, uid)` и чанки. `uid -> авторский путь` едет метаданными;
  идентичность по-прежнему uid.

## Чтение и кеш

- Единая точка чтения байтов — `ReadAssetBytes`: `ResourceManager` выбирает loose-файл или
  чанк пака, поэтому сцена/префаб/Content/Assets не знают источник.
- Текст скриптам отдают `TextRequests` (`Assets::RequestText` возвращает handle, текст
  живёт до `TakeText`/`CancelText`). Кеша текста нет; синхронного чтения нет — опрашивают
  `TextIsReady`/`TextIsFailed`, делает это только `Loader`.
- Готовые документы кеширует `tryengine/content/AssetCache.das`: ledger по uid плюс
  типизированная таблица вида; ключ — uid, значение — скомпилированный
  `Ecs::EcsTemplate`. Бандлов в скриптовом кеше нет: каталог живёт в C++, `.bundle` —
  вход сборки. «Ресурс» в `ResourceManager` — то, что нужно кадру (Mesh/Material/Shader/
  Texture/Font); документы и префабы — в скриптовом кеше.
- Внешность сущности — компонент `ModelRender`: `mesh: uint64`, `material: uint64` (uid
  авторитетного `.mat`, ноль — дефолтный материал артефакта меша). Импортированный материал
  в поле не попадает: он адресуется только дефолтом меша. `model.material` — уже id.
- Меш-артефакт несёт материал по умолчанию (`MeshHeader.default_material`): переимпорт
  источника обновляет его без правки авторских файлов. `BuildSystem` добирает дефолты в
  пак, `Loader` — в очередь ресурсов.

## Текстура и шрифт

- `.png`/`.jpg` — импортируемый ассет: guid из `.meta`, один runtime-артефакт
  `runtime/<main_guid>/0` (`TextureBinary`), `sub_assets` пуст, runtime-id = main guid.
  `TextureProcessor` делает BC-сжатие/rdo_bc или несжатые 8-битные форматы по
  `TextureImportSettings` из `.meta`.
- `.ttf` — такой же импортируемый ассет с артефактом `FontBinary` (шапка + глифы +
  вложенный `TextureBinary`), runtime-id = main guid. `AssetPak.fonts`/`fonts_data` кладут
  его в пак, объявивший шрифт в `assets`; загрузчик ждёт его как ресурс фазы Resources,
  `UiSystem` шрифт не запрашивает. Базовый материал UI — обычный ассет бандла
  (`ui/ui.mat`).
- `BuildSystem` собирает по одному паку на `game/bundles/*.bundle` в `<build>/bundles/`;
  `PakManager` монтирует паки и регистрирует каталог. Имена видны только после
  `MountBundle`; UI-текстуры и шрифты приезжают из `assets` своего бандла. Документ бандла
  разбирает сборщик, отдельного `CollectBundleDependencies` нет.
