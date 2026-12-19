# engine_source/graphics — правила для агентов

Дополнение к корневому `AGENTS.md`: общие правила слоёв, «меньше кода» и локального
велосипеда действуют как есть. Игровой UI — `engine_source/daslang/UI.md`.

## 1. Слои

| Слой | Кто | Отвечает за |
| --- | --- | --- |
| Устройство | `VulkanDevice`, `VulkanSwapchain`, `FrameSync`, `FrameConfig`, `DeferredGpuDelete` | Vulkan и возможности, презентация, кадры в полёте, отложенное освобождение GPU |
| Граф и проходы | `rg/RenderGraph`, `RGTag`, `IRenderPass`, `src/*Pass.cpp` | Collect/Setup/Execute, порядок, транзиентные ресурсы, барьеры, GPU-таймеры |
| Загрузка | `loaders/*`, `src/*Loader.cpp` | Разбор артефактов и загрузка в GPU; кадр ничего не грузит |
| Скрипты | `src/Module_*.cpp` | Один файл на нативный модуль (`tryRenderer`, `tryResources`, `tryUi`) в слое его типов |
| UI | `UiPass`, `UiSystem`, `Module_Ui.cpp` | Команды → вершины → ForwardColor; см. UI.md |

- Верхний уровень собирает scope'ы, системы и `RenderSettings`; графика выполняет шаг безусловно
  и не спрашивает, кто вызвал (проверок «редактор/игра» в пассах нет). Один механизм на задачу:
  без второго кэша/реестра/формата; локальный велосипед — только локальный и проще общего.

## 2. Координаты и математика

- Рендер-типы — родные `das::float3/float4/float4x4`; чужая math-библиотека сломает
  совпадение по памяти со скриптами. Матрицы row-vector: трансляция в `m[3]`, базис вида —
  столбцы `view`; `float4x4_mul(a, b)` — «сначала `b`, потом `a`»: `view_proj = mul(proj, view)`.
- `perspective_rh_0_to_1` с отрицательным `proj[1][1]` даёт Vulkan-NDC с `+Y` вниз.
  Полноэкранные шейдеры берут `ndc = uv * 2 - 1` без переворота; UV из клипа —
  `clip.xy * 0.5 + 0.5` (включая CSM).
- GPU-структуры помечай `alignas(16)` и держи `static_assert`; BDA-записи в natural-раскладке
  Slang (`PointLightGPU`, `DirectionalLightGPU`, `TraceMaterial`) не выравнивай — сдвинется
  stride. Зеркала `[cpp_layout]` проверяй по размеру.
- Цвет на границе — слово RGBA8: RGB в sRGB, alpha линейна; `[color]`/`[range]` приходят из
  рефлексии Slang, материал сам импортирует `engine.common`, иначе атрибуты не видны.

## 3. Кадр и время жизни GPU

- `VulkanSwapchain` владеет картинками, форматом, extent и семафорами `render_finished` на
  изображение; `FrameSync` — command buffer'ами, `image_available` и fence на слот. Индекс
  картинки ≠ индекс слота; `kMaxFramesInFlight` один на движок (`FrameConfig.hpp`). VSync
  по умолчанию выключен (желаемый `IMMEDIATE`), выбранный режим пишется в лог.
- `DeferredGpuDelete` — путь освобождения GPU-объектов, которые могли попасть в command
  buffer (наборы/буферы материалов, история TAA/облаков, текстуры): на `BeginFrame` того же
  слота после fence'а. Пул графа после `ReleaseAll` уничтожает ресурс только в `PurgeUnused`
  после `kMaxFramesInFlight` кадров; историю между кадрами пасс держит сам.
- Кадр: `FrameSync::BeginFrame` (fence → acquire) → `RenderGraph::BeginFrame(slot)` →
  `Collect` → `Compile` → `Execute` → `EndFrameAndPresent`. Данные между системами идут через
  CPU-blackboard; все `Collect` до `Setup`/`Execute`, пасс может читать более ранние collect'ы.
- `Setup` — только при пересборке графа и только из устойчивого состояния/настроек; покадровые
  данные в нём не читать. Ресурсы — теги своего scope; `Export`/`Read` дают producer-связи,
  `MarkSideEffect` нужен пассам, чей результат не виден графу (иначе culling). Смена формы
  графа — `Invalidate()`/`IsActive()` на переходе, а не пересборка каждый кадр.

## 4. Порядок сцены и контракты проходов

Порядок в scope:
`RT.Tlas → CSM → DepthPrepass → SSAO → SSAOBlur → SkyEnvironment → Opaque → Cloud → Sky → CloudComposite → TAA → BloomDown → Bloom → Tonemap → Upscale → UI`.
- `DepthPrepass` — владелец `SceneDepth`/`SceneNormal` (rgb — мировые нормали, alpha — линейная
  view-глубина): чистит оба и рисует `RasterDraws`/`TlasBuildRequest` от `OpaquePass::Collect`.
  Материалы идут тем же путём (`PBRVSOutput`), иначе `EQUAL` разойдётся. `Opaque` с prepass
  грузит глубину, тестирует `EQUAL`, не пишет; без него — `CLEAR`/`LESS`/запись. `PrepassActive`
  от `DepthPrepass::Collect`: флип инвалидирует граф один раз; деформация вершин требует своего
  depth-варианта.
- `SSAO` — compute: `SceneDepth` тапами, `SceneNormal` один раз, пишет `SsaoRaw` (occlusion +
  линейная глубина); `SSAOBlur` даёт `SceneAO`. Выключенный SSAO/без prepass заливает белым,
  материал читает AO=1. `Sky` не пишет depth и не эмитит `SV_Depth`: дальней плоскости,
  `LESS_OR_EQUAL`, глубина — `DepthStencilAttachmentRead`. То же для любого depth-test без записи.
- `SceneMotion` пишется только при `TemporalUpscaleActive(engine)`; без потребителя `Opaque`/`Sky`
  не биндят motion. Небо пишет свои векторы и берёт ту же jitter-проекцию, что и сцена.
- `RT.Tlas` — отдельный пасс; сборка вне render pass, до `BeginRendering`. Инстансы — только
  жёсткие меши (`joint_count == 0`), скиннинга в тенях нет; TLAS refit'ится парой структур на
  слот, без потребителя не перестраивается (старый хэндл валиден). `CSM` — опциональные карты:
  выключенный ничего не чистит и публикует `count == 0` («луч»). Без RT редактор и игра включают CSM.
- `Cloud → Sky → CloudComposite` — фон сцены; `CloudComposite` пишет `SceneColor` с учётом
  глубины. `Bloom` идёт до тонмаппинга и читает тот же HDR-таргет, что `Tonemap` (`TaaColor`
  после TAA). Оверлеи редактора идут после `Upscale` в `ForwardColor`; `RayTrace` перерисовывает
  кадр целиком и идёт после всех писателей `ForwardColor`, по той же очереди `OpaquePass`, что и
  TLAS (его история постоянная, не транзиент). `Picking`/`ImGui`/`Present` — конец кадра.
- `Opaque`/`DepthPrepass`/`CSM` рисуют instanced runs по точным указателям mesh+material, а не
  по `sorting_key`; indirect draw не используется; `RasterState.color_attachments` = числу таргетов.

## 5. Шейдеры, материалы, загрузка

- Общие модели: `engine/lighting.slang` (BRDF/свет), `engine/sky.slang` (небо) и `engine/color.slang`
  (цвета) используют растер и трассировщик; `SkyEnvironment` — пребилт окружения для ambient specular.
  Дублировать BRDF/небо нельзя.
- Descriptor sets: set 0 — pass scope (`PUSH_DESCRIPTOR`: TLAS/AO/shadow/env), set 1 — материал
  (UBO + сэмплеры), set 2 — per-object, если появится. Наборы строятся из рефлексии; push constants
  в рефлексию не входят. Compute-шейдер — одна compute-стадия и push-range только `COMPUTE`.
  Формат рефлексии меняешь — поднимай `kShaderBinaryVersion` и версию `SlangImporter`; у RT-шейдера
  должен быть no-RT вариант для `ShaderLoader`.
- Материал: `InitGpuResources` до `SetParamRaw`/`SetTexture` (иначе UBO молча теряет запись),
  `FinalizeDescriptors` после привязки. После финализации изменение набора аллоцирует новый set и
  отдаёт старый в `DeferredGpuDelete`; та же привязка — no-op; незаданный сэмплер — белая
  заглушка. Set 1 пока на один material UBO; `required_attributes` — маска материала к мешу.
- Меши грузятся одним путём (`CreateMeshOnGpu`/`CreateMeshStaged`), процедурный кэш — им же;
  владение `Touch`/`Purge` через `kMaxFramesInFlight + 1` кадров; UInt8 требует `indexTypeUint8`.
  Новый ключ = новый меш.
- `DrawCall`/`MeshDrawCall`: модель = TRS × `meshScale` (скелеты — identity), прошлая поза —
  `PrevRenderTransform`/`prev_palette`; TLAS и опаки собирают один список, picking его не сортирует.

## 6. Скриптовый контракт и камера

- C++ зовёт по имени `[export]`-функции: `get_render_obj`, `get_lights`, `get_directional_light`,
  `GetSceneSettings`, `GetSkySettings`, `GetEditorCamera`, `GetGameCamera`; переименование молча
  ломает кадр. C++-зеркала (`DaslangDrawCall`, `PointLightGPU`, `DirectionalLightGPU`,
  `SceneSettingsData`, `SkySettings`, `CameraData`) держат `static_assert` по размеру/смещениям.
- `get_render_obj` требует `ModelRender` и пропускает null `MeshRef`/`MaterialRef`: снятый `model`
  прекращает рисование. Ссылки пишет `tryengine/render/Model` (или редактор), кадр только читает;
  нерезидентная модель — ошибка загрузки/спавна, её ждёт `Loader::Load`/`Hold`, не пасс.
- `CameraC` (view, proj, position) — контракт скрипта; `CameraMotion` (view_proj, prev_view_proj,
  jittered_proj, jitter) принадлежит только `OpaquePass::Collect`. Jitter — только при
  `TemporalUpscaleActive`; векторы движения — по неjitter-проекциям.

## 7. RenderSettings, HDR и апскейлеры

- `RenderSettings` — рантайм-переключатели; `SceneSettings`/`Sky` приложение копирует в него каждый
  кадр (один писатель). `version` поднимается при смене режима/разрешения — по нему приложение
  инвалидирует граф. Пассы читают настройки через `engine.TryGet`, а не через поля вызывающего.
- Сцена — `R16G16B16A16_SFLOAT`; `Tonemap` — единственный переход в 8-битный `DisplayColor` (ACES,
  sRGB). Порядок: HDR → `Tonemap` → `Upscale` → оверлеи/UI; DLSS получает display-referred, TAA — HDR.
- `RenderExtent`: `Taa`/`Off`/`DLAA` — цель, остальные качества — чётная доля цели.
  `TemporalUpscaleActive` — единственный ответ про jitter/motion/историю. `UpscalePass` при
  совпадении размера алиасит `ForwardColor` на `DisplayColor`; при `Taa` не идёт в NGX, отказ NGX — блит.
- TAA: только нативное разрешение, `TaaPass` между `Sky` и `Tonemap` в обоих scope; история — пара
  HDR-таргетов пасса, результат копируется в `TaaColor`, `Tonemap` читает его по `TaaResolved`.
  Переключение/готовность шейдера инвалидируют граф; ресайз отдаёт старую историю в deferred delete.
- DLSS: только `Upscaler::Dlss`, доступность — `RenderFeatures::dlss`, а не настройка; `UpscalePass`
  читает `DisplayColor` + depth + motion. У каждого временного scope своя NGX-фича (слот задаётся при
  регистрации `UpscalePass`); пресет/качество пересоздают фичу.

## 8. UI

- `UiPass` разворачивает команды скрипта в вершины; батч = `(material, scissor)`; пасс — последний
  писатель `ForwardColor` своего scope (`LOAD`, premultiplied blend, без depth), после `Opaque`.
- `UiDrawCmd`/`UiVertex`/`UiFrameData` — `[cpp_layout]`-контракты со `static_assert`. Шейдер UI
  обязан использовать `SV_VulkanVertexID` (не `SV_VertexID`), иначе теряется `firstVertex`; SDF-
  параметры (`onedge_value`, `pixel_dist_scale`) одни на pass — все шрифты делят `FontBakeSettings`.
- `UiSystem` не запрашивает ресурсы: `ui/ui.mat`, шрифты и текстуры предзагружает `Loader`, UI лишь
  опрашивает их. Материал на текстуру/шрифт живёт в `UiSystem` и при перепекании отдаёт старый
  набор в `DeferredGpuDelete`. Биндинги `tryUi` работают через `UiSystem::ForScripts()` без приведения
  `das::Context`; глобальные — `accessGlobal`. Остальное — `UI.md`.

## 9. Профилирование

- `RenderGraph::Execute` сам оборачивает каждый пасс в GPU-таймер по `IRenderPass::Name()`; пассы
  не инструментировать. `SplitGpuPass`/`RenameGpuPass` — для сегментов внутри пасса (`Terrain`).
  Результаты приходят через `kMaxFramesInFlight` кадров; имена пассов — часть отчёта.
- Счётчики — `TRY_PROFILE_COUNTER` (складываются за кадр), не CPU-зоны; CPU-зону вокруг пасса не
  ставь. Тайминги и формат лога — в корневом `AGENTS.md` и `.dsh/skills/tryengine-profile`.
