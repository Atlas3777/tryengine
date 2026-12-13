# engine_source/graphics — заметки для агентов

Дополнение к корневому `AGENTS.md`. Здесь только неочевидные вещи этого каталога.

## Математика — типы и операции daScript

Рендер-структуры используют родные типы daScript: `das::float3`, `das::float4`,
`das::float4x4` (`<daScript/misc/vectypes.h>`, `<daScript/simulate/runtime_matrices.h>`).
Сторонние math-библиотеки в этот слой не добавляем: типы должны совпадать по памяти
с тем, что приходит из скриптов.

| тип | size | align |
| --- | --- | --- |
| `das::float3` | 12 | 4 |
| `das::float4` | 16 | 4 |
| `das::float4x4` | 64 | 4 |

Готовые операции берём из daScript, а не пишем свои:

- `das::float4x4_inverse`, `das::float4x4_transpose`, `das::float4x4_compose`,
  `das::quat_from_float3x3`, `das::quat_from_float4x4` — объявления в
  `<daScript/simulate/aot_builtin_matrix.h>`;
- линкуются через `engine::core` → `DAS::libDaScriptDyn`, отдельная зависимость не нужна;
- семантика совпадает со скриптовыми `inverse()`, `transpose()`, `compose()`.

Матрицы — row-vector: трансляция лежит в `m[3]`, `compose(pos, quat, scale)` кладёт её туда
же. Шейдеры ожидают тот же порядок, не переставляй строки и столбцы.

## Выравнивание — главная ловушка

У `das::float4x4` `alignof == 4`, а не 16. Поэтому:

- структуры, которые уходят в GPU, помечай `alignas(16)` явно (`GPUObjectData`,
  `CameraGPU`, `FragmentDataGPU`). Исключение — записи, которые shader читает через
  указатель в «natural» раскладке (`PointLightGPU`, `DirectionalLightGPU`, `TraceMaterial`):
  у них `alignas(16)` добавил бы хвостовой padding и сдвинул stride, поэтому размер и
  смещения держат `static_assert` (см. раздел «Свет»);
- зеркала daslang-структур с `[cpp_layout]` проверяй `static_assert` по размеру: без
  явного `_pad` размер может не совпасть из-за хвостового выравнивания
  (пример — `DaslangDrawCall` = 96 байт);
- размер на стороне скрипта можно проверить так: `var x : Type;` и
  `print("{typeinfo sizeof(x)}")`.

## Мост со скриптами

- `engine_source/daslang/render/Render.das` описывает `[cpp_layout] struct DrawCall` и
  `struct CameraC`. C++-зеркала: `DaslangDrawCall` в `OpaquePass.cpp` и `CameraData`
  в `RenderCommon.hpp` (`CameraC` = 140 байт). Меняешь поля в `.das` — обнови зеркало
  и `static_assert`.
- `get_render_obj` и `get_lights` возвращают `das::Array*`; элементы читаются приведением
  указателя, поэтому важна раскладка, а не имена полей.
- `GetEditorCamera`/`GetGameCamera` возвращают указатель на `CameraC` (view, proj, position);
  C++ копирует его в `CameraData`.
- `normalMatrix` считается в `OpaquePass` как `transpose(inverse(model))` от daScript-функций.
  Если переносишь расчёт в скрипт, формула должна остаться той же.

## Логи

Для `das::float3`/`das::float4`/`das::float4x4` нет `std::formatter`, поэтому
`LogInfo("{}", vec)` не соберётся. Разворачивай вектор в компоненты
(`v.x, v.y, v.z`) либо добавь форматтер осознанно.

## Модель и загрузка ресурсов

- Компонент `model` (`ModelRender` в `tryengine/ecs/Types`) — единственная авторская форма
  внешности: `mesh` (гид примитива) и `material` (`uint64` — uid авторитетного `.mat`, поле помечено
  `@asset = "data:mat"`).
  Пустой путь означает «материал по умолчанию из артефакта меша»; `guid:` в этом поле
  запрещён, производный материал достигается через дефолт.
- Указатели `mesh`/`material` — два runtime-компонента, их пишет `tryengine/render/Model` при
  создании сущности (`Prefab::Spawn`, `Scene::Load` вливают их в архетип сразу) или
  редактор (`Model::ApplyToEntity`). Render их только читает: в кадре ничего не грузится.
- Готовность — обязанность загрузчика: `Loader::Load` ждёт меши, затем добирает материалы
  по умолчанию из артефактов мешей и ждёт их. Ждать умеет только он: редакторские открытие
  сцены и drop префаба тоже идут через `Loader::Load`, а не через собственные корутины.
  Нерезидентная модель — ошибка спавна/загрузки, а не pop-in.
- `get_render_obj` требует компонент `model` и пропускает сущности с null
  `mesh`/`material`: снятый `model` прекращает рисование даже при старых указателях.
- `meshScale` (`MeshScale` в `tryengine/ecs/Types`) — авторский масштаб меша поверх
  `Transform.scale`. Матрица draw call'а = `_world` TRS, умноженный на `meshScale.scale`;
  `meshScale` виден и редактируется в Инспекторе и сохраняется в сцене. `get_render_obj`
  разложен на два `query`: с компонентом (`meshScale`) и `REQUIRE_NOT(meshScale)` для
  обычного пути, чтобы не делать `get_component` на каждую сущность кадра. Проходы
  picking'а и отрисовки читают один и тот же `DrawCall`, поэтому масштаб совпадает.
- `Mesh::bbox_min/bbox_max` — локальный AABB из шапки меш-артефакта (заполняет
  `MeshLoader`). Он нужен редактору для CPU-рейкаста при расстановке примитивов; в скрипт
  отдаётся `GetMeshBoundsMin/Max` из `Module_Resources.cpp`, для отрисовки не используется.
  Для сложного меша это AABB, а не точная поверхность.

## Материалы

- `Material` создаёт GPU-ресурсы отдельным вызовом `InitGpuResources` (uniform buffer
  мапится, descriptor set (set 1) аллоцируется). `SetParamRaw` пишет значение прямо в
  замапленную память, поэтому загрузчик обязан вызвать `InitGpuResources` **до** установки
  параметров — иначе они молча теряются (именно так материал однажды отрисовался с нулевым
  albedo).
- Раскладка UBO берётся из рефлексии Slang; в `.mat` поле `type` — тип хранения
  (`u64` у текстур), а `kind` — `uniform` или `texture`. C++-сторона — `MaterialConfig`,
  редакторская — `editor/daslang/panels/assets/Material.das`.
- **Цвет — это четыре байта, sRGB, в одном слове.** В UBO цвет объявлен как
  `[color] uint albedo_color`, в `.mat` — `u8x4 = [r g b a]`, в компонентах — `ubyte4`,
  в GPU-записях света — `uint32_t color`. `[color]` и `[range(min, max)]` объявлены в
  `engine/common.slang` (`colorAttribute`/`rangeAttribute`, имена в нижнем регистре) и
  попадают в рефлексию: `ShaderReflectedParam::is_color/has_range/range_min/range_max/range_curve`
  (Serializer v5), затем в схему материала как `color: u32`, `min`/`max: f32` и
  `curve: f32`. Редактор рисует `ColorEdit4` и ограниченный слайдер; `ClampParam` в
  `MaterialLoader.hpp` под `#ifndef NDEBUG` зажимает значение из файла и пишет warn.
  Slang ищет атрибут только в том модуле, который его объявил, и видит импорт на один
  уровень: материальный шейдер обязан `import engine.common;` сам (иначе `[color]` —
  «unknown attribute»).
- Третий аргумент `[range(min, max, curve)]` — кривая **слайдера**, не значения:
  позиция виджета равна нормированному значению в степени `curve`, а в `.mat` и шейдер
  едет линейное значение. `roughness` объявлен с `2.0`, потому что глаз видит
  `alpha = roughness²`: линейный ползунок тратил бы половину хода там, где картинка почти
  не меняется. Кривая приходит из рефлексии, поэтому UI и смысл параметра не могут
  разъехаться.
- Декод цвета — `engine/color.slang` (`UnpackColor`), кодирование на CPU —
  `PackedColor.hpp` (`PackColorSrgb`). Альфа не кодируется sRGB: это прозрачность.
  Текстура albedo импортируется в sRGB-формате, поэтому сэмплер уже отдаёт линейные
  значения и повторно декодировать её не нужно. Старые `.mat` с `f32x4` цветом
  загрузчик кодирует на месте (линейные значения -> sRGB), поэтому чужие материалы не
  ломаются.

## Свет

- Один PBR-модель на растер и трассировщик — `engine/lighting.slang`: `MakeSurface`,
  `MakeDirectTerms`/`EvaluateDirect`, `AmbientDiffuse`, `AmbientSpecular`. Небо (градиент,
  солнце, ambient) — `engine/sky.slang`; его же читает `Sky.slang`.
  Дублировать BRDF в шейдере материала нельзя: трассировщик однажды уже разошёлся с
  растером (не было спекуляра, освещённая поверхность выглядела матовой, а тень — зеркалом).
- **Луч считается в терминах пикселя, а не источника.** `MakeDirectTerms` один раз на
  фрагмент сворачивает `a2/(4π)`, Smith's `1/gv`, `albedo*(1-metal)(1-transmission)/π`, и
  `NdotV*NdotL` в формуле Кука-Торранса сокращается с `4*NdotV*NdotL` дословно. Остаётся
  один `rsqrt` на полувектор и один `rcp` на лепесток — вместо пяти делений и двух
  `normalize` на источник. На 24-ламповой сцене это разница в 0.7 → 0.45 мс: цикл света
  упирался не в арифметику, а в трансцендентные инструкции.
- `PointLight` — `1/d²` с окном до `radius` (`(1 - (d/r)^4)^2`), а не `1 - d/r`: яркость
  зависит от расстояния физически, но авторские `intensity` старых сцен нужно поднять.
  Ambient — среднее небо над нормалью, а не константа `ambientColor`; `ambientColor`
  остался только для `GridMaterial`.
- **Константы света считает CPU, шейдеру достаётся готовый блок.** `CollectLight` один раз
  за кадр переводит sRGB в линейное, умножает на `intensity` и заменяет радиус на `1/r²`
  (`PointLightGPU`: `float4 position_inv_radius2` + `float4 radiance`, 32 байта). Раньше
  шейдер звал `UnpackColorRgb` в цикле по источникам: три `pow(x, 2.4)` на источник на
  пиксель — ~300 млн трансцендентных операций за кадр, при том что CPU был свободен на 70%.
  Скриптовая структура (`ScriptPointLight`, 24 байта, `position_radius`) остаётся в
  авторском виде; раскладку держат `static_assert` в `LightPass.hpp`.
- **У `AmbientDiffuse` нет френеля.** Диффуз неба = `SkyAmbient(N) * albedo * (1-metal) *
  (1-transmission)`; угол зрения в него не входит. С `(1-F)` поверхность темнеет к краю
  кадра, и на плоской стене это концентрические изолинии вокруг оси взгляда, а на полу —
  диагональные полосы; в 8-битном таргете они ступенятся в явные кольца. Энергию, которую
  поверхность не рассеяла диффузно на скользящем угле, добавляет спекуляр (`AmbientSpecular`
  в растре, трассированный луч в трассировщике), так что сумма остаётся в норме.
- BDA-записи света лежат в массиве, поэтому их C++-раскладка обязана совпадать с
  «natural» раскладкой Slang: `PointLightGPU` = 24 байта (`float4, uint, float`),
  `DirectionalLightGPU` = 28 (`float4, uint, float, float`). `alignas(16)` на них ставит
  хвостовой padding и сдвигает stride/поля — статик-ассерты в `LightPass.hpp` и
  `RenderCommon.hpp` держат размеры и смещения. `FragmentDataGPU.sun` по-прежнему на
  смещении 64, блок вырос/сжался только в хвосте.
- `ShaderReflectionData::required_attributes` — маска `MeshAttributeFlags`, которую читает
  вершинная стадия (`MESH_ATTRIBUTES` в исходнике шейдера). Она едет в `.tshd` рядом с
  биндингами, `BuildMaterialSchemaConfig` кладёт её в схему материала как `attributes:
  u32`; редактор сравнивает с `Mesh::attribute_flags`, чтобы не предлагать материал,
  которому у меша не хватает атрибутов. `0` — только позиции, `0xFFFFFFFE` — не материал
  для меша (UI/editor pass). Меняешь сериализацию рефлексии — поднимай
  `kShaderBinaryVersion`, иначе старые `.tshd` не прочитаются.
- После загрузки загрузчик вызывает `Material::FinalizeDescriptors()`. До этого набор
  ещё не отдан в кадр, и `UpdateDescriptors()` пишет в него на месте. После — старый
  набор мог попасть в записанный command buffer: по
  `VUID-vkUpdateDescriptorSets-None-03047` его нельзя обновлять. Поэтому live-смена
  текстуры выделяет новый `VkDescriptorSet`, а старый отдаётся `DeferredGpuDelete` и
  освобождается после fence'а этого кадра. Повторная привязка того же
  `ResourceHandle` — no-op: без неё правка albedo каждый кадр вызывала
  `vkUpdateDescriptorSets` на наборе, который уже использовался GPU.
- **Материал умирает когда угодно, GPU — нет.** `TonemapPass` пересоздаёт свой материал на
  пересборке графа (ресайз), UI — после перепекания текстуры, кеш ресурсов выгружает его,
  когда спадают ссылки. Поэтому `Material::DestroyGpuResources` не освобождает
  `VkDescriptorSet` и буфер униформов, а кладёт их в `DeferredGpuDelete`
  (`DeferredGpuDelete.hpp`): объект живёт до следующего `BeginFrame` своего слота, то есть до
  `vkWaitForFences` этого слота. Точки, где fence слота дождались, — `FrameSync::BeginFrame` и
  кадр бенчмарка без swapchain (`OffscreenRender`). Иначе `vkFreeDescriptorSets` попадает в
  набор, который ещё привязан в command buffer'е
  (`VUID-vkFreeDescriptorSets-pDescriptorSets-00309`). При уничтожении устройства
  `DeferredGpuDelete::Abandon` освобождает буферы, а наборы бросает — их уже освободили пулы
  уничтоженных шейдеров.
- Один material UBO на сет 1 работает; несколько UBO в сете 1 пока разделяют один буфер
  (дескриптор у каждого смотрит в offset 0) — это стоит поправить до появления второго
  cbuffer'а в шейдере.
- У каждого сэмплера set 1 должен быть обновлён дескриптор, даже если материал не задал
  текстуру: `Standard.slang` статически читает `albedo_map`, и необновлённый дескриптор
  даёт `VUID-vkCmdDrawIndexedIndirect-None-08114` на каждом draw. Поэтому
  `Material::WriteDescriptors` подставляет 1x1 белую текстуру из
  `VulkanDevice::GetDefaultWhiteTexture()`; отдельный «шейдер без текстуры» для этого не
  нужен.

## Индексные буферы

- `MeshProcessor` выбирает `UInt8`-индексы для мешей с ≤255 вершинами. Это требует
  `VkPhysicalDeviceVulkan14Features::indexTypeUint8 = VK_TRUE` в `VulkanDevice`; без фичи
  `vkCmdBindIndexBuffer` даёт `VUID-vkCmdBindIndexBuffer-indexType-08787`. Не отключай
  фичу, не поменяв автоподбор формата в импортёре.

## Отрисовка: instanced draw по группам mesh+material, без indirect

- `OpaquePass` и `DepthPrepass` собирают очередь в непрерывные группы с одинаковыми
  указателями `material` и `mesh` и рисуют группу одним
  `vkCmdDrawIndexed(cmd, num_indices, instanceCount = N, ...)`. Слот объекта едет в
  `pc.objects` (адрес первого слота группы), а вершинная стадия берёт его как
  `pc.objects[SV_InstanceID]`. `PickingPass` группирует по мешу: его шейдер не читает
  материал.
- Группировка сравнивает **точные указатели**, а не `sorting_key`: в ключе младшие 16 бит
  каждого указателя, и коллизия не должна склеить два разных меша в один instanced draw.
  Сортировка по ключу по-прежнему только упорядочивает очередь, поэтому одинаковые группы
  лежат рядом.
- `prepass.draws` и `opaque.draws` теперь считают **draw calls (группы)**, а не объекты;
  `opaque.triangles` считает треугольники с учётом `instanceCount`. На бенч-сцене 600
  объектов с тремя мешами это 3 draw вместо 600.
- Indirect-батчинг (`vkCmdDrawIndexedIndirect`) остаётся выключенным: он был и работал на
  двух объектах, но **на трёх вешал GPU**: `NVRM: Xid 109, CTX SWITCH TIMEOUT`, драйвер
  NVIDIA 550.x, RTX 3050. Проверены обе формы — `drawCount = N, instanceCount = 1` (объект по
  `SV_DrawIndex`) и `drawCount = 1, instanceCount = N` (объект по `SV_InstanceID`); висели
  обе. Раскладка `ObjectData`/`PickingObjectData` сверена с `OpMemberDecorate` в SPIR-V и
  совпадает с C++, данные объектов были корректны, поэтому причина осталась в драйвере.
  Обычный (не-indirect) instanced draw — другая команда, и он работает; indirect возвращать
  только с замером и проверкой на живом драйвере.
- `Xid`-коды читаются из `journalctl -k`: `109` — таймаут переключения контекста (GPU завис), а
  не ошибка адреса; ошибки доступа приходят как 13/31/43. Валидация Vulkan такие зависания не
  ловит, в `logs/` их тоже нет — только ядро.
- Выбранный адаптер пишется в лог одной строкой (`Vulkan device: …`); она нужна первой при
  разборе любого «device lost».

## Depth prepass, нормали и SSAO

- Порядок сцены: `RT.Tlas` → `DepthPrepass` → `SSAO` → `SSAOBlur` → `Opaque` → `Sky`.
  `DepthPrepass` — владелец `SceneDepth`/`SceneNormal`: он чистит оба и рисует очередь
  `TlasBuildRequest`, которую публикует `OpaquePass::Collect` (все Collect идут до
  Execute, поэтому отдельный сбор очереди не нужен).
- `Opaque` с SSAO **грузит** глубину, тестирует `EQUAL` и не пишет её, поэтому в графе
  объявляет её `Read(..., DepthStencilAttachmentRead)`, а не `Write`: иначе он становится
  производителем `SceneDepth`, и читатель глубины планируется после шейдинга. Без prepass
  (SSAO выключен, шейдер не загрузился) он снова владелец буфера и объявляет `Write`.
  Смена роли — это `Invalidate()` один раз на флип (`setup_prepass_`), а не пересборка
  каждый кадр. Контракт жёсткий:
  материал обязан использовать тот же вершинный путь (`vsMainGeneric<PBRVSOutput>`), иначе
  SV_Position разойдётся и `EQUAL` выбросит геометрию. Материал, двигающий вершины, должен
  принести свой depth-вариант; `Depth.slang` переиспользует `PBRVSOutput` именно ради этого.
- Настройки живут в компоненте сцены `SceneSettings`: `ssao`, `ssao_radius` (метры),
  `ssao_intensity` (как `exposure`). Приложение копирует их в `RenderSettings` каждый кадр.
  Радиус — именно авторская ручка: он решает, достанет ли AO от висящего объекта до пола.
  С `ssao == false` prepass только чистит depth (геометрию не рисует), `Opaque` снова
  `CLEAR` + `LESS` + запись, `SSAO`/`SSAOBlur` заливают таргеты белым, а материал читает
  AO=1. Это честный forward-путь: prepass не оплачивается, когда у него нет потребителя.
  Пассы остаются в графе, но их доступы к G-buffer зависят от флага: `SsaoPass::Collect`
  сравнивает `enabled`/`PrepassActive` с тем, что записано в последней сборке, и на флипе
  зовёт `RenderGraph::Invalidate()`. Без этого SSAO читал бы глубину, которую пишет
  `Opaque`, и граф закрывал бы цикл `SSAO → blur → Opaque`.
- `DepthPrepass::Collect` публикует `PrepassActive` в CPU-борду, и `Opaque` выбирает
  стратегию глубины по нему, а не по одному флагу SSAO. Если шейдер prepass не загрузился
  (устаревший пак игры), кадр падает в forward-путь, а не рисуется пустым: `EQUAL` по
  очищенной глубине отбросил бы всё.
- `SceneNormal` — `R16G16B16A16_SFLOAT`: `rgb` мировых нормалей, `alpha` линейной
  view-глубины. Центр SSAO читает нормаль и глубину из одного тексела — они не могут
  разъехаться на силуэте. **Тапы читают `SceneDepth` (4 байта), а не `SceneNormal`
  (8 байт):** 16 тапов по G-buffer были 128 байтами на half-res пиксель, и это была
  главная цена прохода. `SsaoRaw` — half-res `R16G16_SFLOAT` (occlusion + линейная
  view-глубина), `SceneAO` — half-res `R8_UNORM`. Blur билатеральный по линейной глубине.
- **SSAO — compute, не fullscreen-треугольник.** Выход пишется `RWTexture2D<float2>`
  (set 0, binding 2), поэтому у прохода нет raster state и цветового аттачмента. 16 тапов
  стоили 0.264 мс на 3050 в 1080p, 8 тапов с 4-байтовой глубиной — 0.130 мс; blur и так
  убирает рисунок выборки, а проход упирался в полосу, а не в арифметику. `SsaoRaw` для
  этого создаётся с `VK_IMAGE_USAGE_STORAGE_BIT`, а в графе объявлен `StorageWrite`.
- **Range-check SSAO должен доходить до нуля на радиусе.** Формула
  `smoothstep(0, 1, radius / diff)` (частая в туториалах) на `2R` ещё даёт 0.5, на `4R` —
  0.25: висящий в метрах объект продолжал затемнять пол «фантомным» пятном. Здесь
  `1 - smoothstep(0, radius, abs(depth - sampleDepth))`, то есть за радиусом окклюдера нет.
- **TBN строится от фиксированной оси, не проекцией случайного вектора.** Проекция
  вырождается, когда нормаль параллельна этому вектору, `normalize` даёт NaN, и сэмплы
  улетают в произвольные экранные точки — одиночные тёмные крапины «в воздухе». Ось
  выбирается по `abs(viewNormal.z)`, поворот — углом из хеша вокруг нормали.
- **Sky не пишет depth и не эмитит `SV_Depth`.** Полноэкранный треугольник стоит в
  дальней плоскости (`z == w`), поэтому аппаратный тест `LESS_OR_EQUAL` отсекает небо на
  геометрии по early-Z. `SV_Depth = 1` даёт ту же картинку, но шейдер, пишущий глубину,
  теряет early-Z и считается на **всех** закрытых пикселях — на этом небо стоило
  полный экран вместо фона. `depth_write = false`, и в графе глубина объявлена
  `RGUsageHint::DepthStencilAttachmentRead` (attachment layout, доступ только на чтение),
  а не `Write`. Иначе небо становится «последним писателем» `SceneDepth`, и любой читатель
  глубины планируется **после** неба: пока SSAO читал `SceneDepth`, порядок стал
  `prepass → Sky → SSAO → Opaque`, небо рисовалось до opaque, а opaque очищал цвет —
  фон был цветом очистки (серым). Это же правило для любого пасса с depth-test без записи.
- **Motion-таргет существует только для temporal-потребителя.** Без DLSS/TAA `Opaque` и
  `Sky` биндят один цветовой аттачмент (`temporal_` из `TemporalUpscaleActive`), а `UpscalePass`
  при `upscaler == Off`/`Taa` алиасит тег `ForwardColor` на `DisplayColor` и не пишет ничего:
  копия кадра 1:1 — это запись+чтение 1080p впустую. Формат и usage `DisplayColor` те же,
  что нужны UI и `BlitPass`.
- AO приходит в материал **только** через push-дескриптор set 0, binding 1 (`ao_map`).
  TLAS и AO пушатся на смене шейдера, а не на каждый draw. `FragmentData.screenSize`
  (смещение 96) — разрешение рендера, по нему `SV_Position` переводится в UV для выборки AO.
  В `Standard.slang` AO умножает только ambient; прямой свет уже затенён.
- **Рефлексия не должна видеть push constants.** Slang отдаёт `[vk::push_constant]` как
  параметр программы, и он попадает в set 0, binding 0 — тот же слот, что у первого
  сэмплера. `ExtractReflection` пропускает категорию `PushConstantBuffer`; если это
  убрать, layout создастся под `UNIFORM_BUFFER`, а SPIR-V попросит
  `COMBINED_IMAGE_SAMPLER`, и `vkCreateShadersEXT` упадёт на валидации. Меняется
  содержимое рефлексии — поднимай `SlangImporter::GetVersion` (сейчас 10).

## Compute

- Стадия — часть шейдерного артефакта. `ShaderBinary` v7 несёт либо пару `vsMain`/`fsMain`,
  либо один `csMain` с `[numthreads]`; `ShaderLoader` создаёт один `VkShaderEXT` стадии
  compute, а `BindComputeShader` (`RenderCommon.hpp`) биндит его. Push-constant range у
  такого объекта — только `COMPUTE`: layout с `VERTEX|FRAGMENT` `vkCreateShadersEXT`
  отвергает.
- Дескрипторы compute-прохода — set 0, push-дескрипторы: сэмплеры и storage image
  пушатся `vkCmdPushDescriptorSet(..., VK_PIPELINE_BIND_POINT_COMPUTE, ...)` на каждый
  dispatch. Меняется состав — меняй и `VkWriteDescriptorSet[]`, и `descriptorCount`.
- Storage image требует `VK_IMAGE_USAGE_STORAGE_BIT` и `RGUsageHint::StorageWrite`;
  `MapTextureState` переводит его в `GENERAL`, а барьер ставится на `ALL_COMMANDS`, потому
  что стадия compute не выводится из имени прохода. Два dispatch'а с общей картинкой —
  это два узла графа (как `BloomDown`/`Bloom`), иначе промежуточный барьер придётся
  писать руками внутри `Execute`.
- `tools/agent/shader-probe.sh` понимает compute (`OK ... compute=N B`) и пишет тот же
  `.tshd`, а версия `SlangImporter` поднята до 10, чтобы старые артефакты переимпортировались.

## Bloom: два compute-прохода

- `BloomDownsamplePass` (`BloomDown`) читает HDR (или `TaaColor`), применяет порог и
  сжимает кадр в 1/4 четырьмя билинейными тапами; `BloomPass` (`Bloom`) размывает уже
  четверть 3×3 трапецией и пишет `BloomTexture`. Оба используют один `Bloom.slang`, а
  `BloomPushConstants::stage` выбирает ядро.
- Замер на 3050 в 1080p: один пасс стоил 0.147 мс (девять full-res тапов на каждый
  quarter-пиксель), два — 0.042 + 0.017 = 0.059 мс. Выключенный bloom теперь стоит один
  clear `BloomQuarter` (0.001), а не dispatch.
- `BloomQuarter` — транзиент графа (`StorageWrite`/`ShaderRead`), поэтому барьер между
  стадиями даёт `RenderGraph`, а не `Execute`.

## Тени: CSM (`CsmPass`)

- **Порядок графа: `RT.Tlas` → `CSM` → `DepthPrepass` → `SSAO` → …** `CsmPass` пишет
  `CsmShadows` (массив `D32_SFLOAT`, 4 слоя по 2048²), `Opaque` читает его тегом
  `CsmShadows` (`builder.Read`), а очередь объектов берёт из `TlasBuildRequest`, который
  публикует `OpaquePass::Collect`: все Collect идут до Execute, поэтому CsmPass
  регистрируется раньше Opaque и рисует ровно то, что Opaque закрасит.
- **Массив заполняется слоем за слоем через per-layer view.** Vulkan не выбирает
  срез-аттачмент из униформы, а `SV_RenderTargetArrayIndex` без геометрической стадии не
  написать. Поэтому `RGResourcePool` держит `layer_views` (создаёт и уничтожает вместе с
  `view`), `RGExecuteContext::GetLayerImageView(h, layer)` отдаёт срез, а
  `RGDepthStencilAttachment::view` позволяет подменить аттачмент, не меняя layout-барьер
  (он всё равно на весь образ, `subresourceRange.layerCount = desc.layers`).
- **UV карты — `clip.xy * 0.5 + 0.5`, без переворотов.** Кадровый буфер Vulkan растёт вниз,
  поэтому NDC `+Y` попадает в его нижнюю строку, а текстура читается по той же нумерации:
  ни одну ось инвертировать не нужно. Переворот V (`0.5 - clip.y * 0.5`) **не** исчезает в
  артефактах: карта зеркалится относительно выборки, и на земле (её глубина сильно меняется
  по карте) это даёт ровные полосы через полэкрана — их легко принять за тени, — а сами тени
  уезжают от объектов.
- **Каскад — тугой AABB среза в базисе света, а не сфера вокруг углов.** Берутся восемь
  углов среза, `min/max` по осям света; половина берётся максимумом по `x`/`y` (квадратный
  тексель), округляется вверх до целого текселя, центр привязывается к сетке
  (`floor(c/texel)*texel`), иначе карта «плывёт». Сфера вокруг тех же углов при широком FOV
  в разы больше среза: на дальнем каскаде она давала радиус ~118 м на куче в 8 м, тексель
  11.5 см, и смещение по нормали в 2 текселя (23 см) съедало тени совсем.
  Depth световой камеры: 0 у плоскости, обращённой к солнцу, 1 на дальней;
  `near_depth = max_z + pad`, `far_depth = min_z - pad`, `depth_range = near_depth - far_depth`
  (именно в этом порядке — обратная разность даёт отрицательный масштаб и отсекает всю
  геометрию), `P[2][2] = -1/depth_range`, `w = 1`.
- **Запас по глубине обязан масштабироваться с боксом: `pad = 6 * half + 30`.** Запас нужен не
  только ради кастеров: *получатель* тоже должен попасть в диапазон, иначе он читает
  `1.0` (пустой тексель) и считается освещённым. Поверхность, пересекающая бокс, уходит по
  глубине на `2 * half / dot(to_light, нормаль)`, то есть при солнце в 20° — почти на шесть
  ширин бокса. С фиксированными 30 м тени пропадали, как только камера поворачивалась, и
  возвращались обратно. На 32-bit float глубине большой диапазон бесплатен, а `bias` в шейдере
  считается в метрах и делится на `params.y`, поэтому он не вырождается вместе с ростом
  диапазона (раньше это делал нормализованный пол `0.0004`: при диапазоне в сотни метров он
  превращался в десятки сантиметров и съедал контактные тени).
- **`float4x4_mul(a, b)` — это «сначала b, потом a» для row-vector точки.** Не учебный
  порядок: `view_proj` для «сначала view, потом проекция» — `float4x4_mul(proj, view)`.
  Проверять сборкой, а не глазами: перепутанный порядок даёт правдоподобную картинку и
  неверные depth/uv. По этой же причине CsmPass рисует с `camera.view = identity` и
  `camera.proj = view_proj`: вершинная стадия считает `mul(worldPos, viewProj)` — ровно то
  же выражение, что и сравнение в материале.
- **Базис камеры — это СТОЛБЦЫ `view`, а не строки.** `look_at_rh` пишет
  `m[0] = (xaxis.x, yaxis.x, zaxis.x, 0)`, translation — в `m[3]`. Если читать строки как
  оси, сфера каскада садится вокруг области, куда камера не смотрит.
- **По умолчанию — луч, карты включаются явно.** `SceneSettings.csm`/`RenderSettings.csm`
  по умолчанию выключены: на 3050 карта на 3 каскада стоит ~0.59 мс, луч по TLAS —
  ~0.05 мс, и картинка одинаковая. `--csm true` в бенчмарке по-прежнему меряет путь карт.
  `CsmPass::Collect` публикует
  `ShadowData` в CPU-blackboard (тег `ShadowData`), `OpaquePass::Collect` копирует блок в
  `FragmentDataGPU::shadow` (хвост после `screen_size`, `offsetof == 112`; в Slang перед
  блоком стоит `_tail` — паддинг, без которого 16-байтовое выравнивание C++ сдвинуло бы
  поле). `count == 0` — не «нет теней», а «иди лучом»: так `--csm false` на RT-машине
  сравнивает пути.
- **Выключение ничего не чистит.** При `csm == false`, `!sun.cast_shadows` или отсутствии
  шейдера пасс не делает ни одного `BeginRendering`: 64 МБ очистки в кадр — ровно та цена,
  которую выключенная фича платить не должна. Текстура остаётся от прошлого кадра, и её
  никто не семплит (`count == 0`).
- **PCF — 3×3 ручным сравнением с point-сэмплером.** Hardware comparison sampler потребовал
  бы `VK_DESCRIPTOR_TYPE_SAMPLER` в layout, которого в рефлексии нет; девять point-тапов
  дешевле луча. Normal offset (2 текселя вдоль нормали) убирает acne, `bias` в нормированной
  глубине добивает скользящие углы; `bias` делится на `params.y` (мировая глубина каскада) —
  поэтому он не зависит от дальности теней.
- **TLAS refit'ится, а не строится заново.** `RayTracingScene` держит **две** структуры на
  слот кадра: полный build — только когда изменился список инстансов (FNV по адресам BLAS
  и числу), а подвинутые трансформы идут `MODE_UPDATE` из предыдущей структуры в другую.
  In-place update запрещён, поэтому и пара. На 600 телах это 0.16 → 0.046 мс; без
  `ALLOW_UPDATE` в `build_info.flags` refit невозможен, а `updateScratchSize` может быть
  больше build-скретча, поэтому скретч — максимум из двух.
- **Счётчики:** `csm.cascades`, `csm.draws`. Зона GPU-профайлера — `CSM`. Замер на 3050
  (1280×720, 600 тел, 24 лампы, offscreen): `CSM` 0.35 ms за 4 каскада, 0.09 ms за один;
  `forward+rt-shadows` 1.70 ms против `forward+csm` 1.98 ms — на машине с RT карты пока
  дороже луча, потому что платят четыре отрисовки очереди.
- **Ручки:** `SceneSettings.csm` / `SceneSettings.shadow_distance` (авторские, едут в сцену),
  `RenderSettings.csm_cascades` (1..4, зеркало массива в шейдере) — в бенчмарке
  `--csm`, `--csm-cascades`, `--csm-distance`. По умолчанию 3 каскада: четвёртый даёт
  `CSM` ~1.06 ms против ~0.86 ms и на этой сцене разницы в картинке почти не видно.

## Биндинги daslang

- По файлу на нативный модуль, и файл лежит в слое, чьи типы он отдаёт в скрипт: здесь
  `src/Module_Renderer.cpp` (`tryRenderer`) и `src/Module_Resources.cpp` (`tryResources`,
  ему нужны `Mesh`/`Material`/`Shader`). `tryInput` живёт в `engine_source/platform`,
  `tryAsyncFile` — в `engine_source/resources`: их биндинги не должны переезжать сюда
  только потому, что тут когда-то лежал общий файл.
- Общий файл на несколько модулей не собирай: каждый модуль — своя shared-библиотека
  `modules/<имя>/` (см. `tryengine_add_das_module()` в `cmake/DasModule.cmake`).
- Эти же `.cpp` попадают в статическую `engine_graphics` (glob `src/*.cpp`), поэтому
  редактор и игра получают модули через `PULL_MODULE`, без загрузки dll.
- `REGISTER_MODULE`/`REGISTER_DYN_MODULE` и `MAKE_TYPE_FACTORY` живут вместе с модулем;
  `DAS_BASE_BIND_ENUM` по-прежнему обязан идти до `using namespace das`.

## Кадр: VulkanSwapchain, FrameSync и kMaxFramesInFlight

Две сущности существуют не по недосмотру: у них разное время жизни и разный счётчик.

- `VulkanSwapchain` владеет ресурсами **презентации**: `VkSwapchainKHR`, изображения и их
  view, формат, extent, режим презентации и по семафору `render_finished` **на каждое
  изображение**. Всё это привязано к surface и умирает при resize / `VK_ERROR_OUT_OF_DATE_KHR`.
- `FrameSync` владеет ресурсами **кадра в полёте**: command pool и command buffer,
  `image_available`, `in_flight_fence`, `current_frame_`. Пересоздание swapchain его не
  касается — command buffer'ы и fence переживают любой resize.
- Картинок в swapchain может быть 3, а кадров в полёте 2. `vkAcquireNextImageKHR` отдаёт
  индекс **изображения**, а рендер-графу нужен индекс **слота кадра**. Это разные числа, и
  подменять одно другим нельзя.
- Семафоры тоже разные по природе: `image_available` — на кадр в полёте (его сигналит
  acquire, ждёт submit), `render_finished` — на изображение (его сигналит submit, ждёт
  present). «Занято» — свойство конкретной картинки, а не слота.
- `FrameSync::BeginFrame`/`EndFrameAndPresent` — это шов, где acquire и present встречаются
  с синхронизацией, то есть по сути «frame loop». Логику рендера сюда не добавляем: пассы
  живут в `RenderGraph`.
- Инвариант: `rg_.BeginFrame(frame_sync_.GetCurrentFrameIndex())`. По этому индексу
  `RenderGraph` выбирает слот транзиентного аллокатора, а `GpuProfiler` — слот запросов.
  Разъедутся — CPU начнёт писать в буфер/запросы, которые ещё читает GPU.
- `kMaxFramesInFlight` — один на движок, `engine/graphics/FrameConfig.hpp`. От него зависят
  `FrameSync`, `RenderGraph` (транзиентные аллокаторы), `PickingPass` (слоты readback) и
  `GpuProfiler` (слоты запросов). Второй константы в коде быть не должно.
- `RGResourcePool` при пересборке графа только помечает ресурсы свободными
  (`ReleaseAll`, запоминает `idle_since_frame`), а уничтожает их в `PurgeUnused` из
  `BeginFrame`, когда простой перевалил за `kMaxFramesInFlight`. Уничтожать раньше нельзя:
  command buffer прошлых кадров ещё ссылается на эти image/view, а `ReleaseAll` без
  уничтожения — это утечка целой текстуры на каждый шаг ресайза вьюпорта. Кто держит
  `VkImageView`/`VkImage` из пула дольше одного кадра (ImGui-панель), обязан освобождать
  свои дескрипторы по тому же счётчику кадров.
- VSync: `FIFO` ждёт vblank, `MAILBOX` тоже привязан к vblank (просто не копит очередь),
  поэтому «выключить» — это `IMMEDIATE` (`ChoosePresentMode` в `VulkanSwapchain.cpp`).
  У `VulkanSwapchain` `vsync = false` по умолчанию: иначе fps упирается в монитор и
  профайлер показывает не работу движка. FIFO просит только редактор, и просит явно.
- **Выбранный режим пишется в лог** (`Vulkan present mode: ...`, рядом со списком того, что
  предлагает поверхность). Это первое, что надо смотреть на «кадр стоит ровно 1/120 с»:
  `IMMEDIATE` есть не везде (Wayland/NVIDIA часто отдаёт только `MAILBOX` и `FIFO`), и
  тогда fps — это композитор, а не GPU. Подменить режим для проверки можно
  `TRY_PRESENT_MODE=immediate|mailbox|fifo`; недоступный режим отвергается с предупреждением,
  а `fifo` в ответ на `vsync = false` пишет warn, потому что это ровно vblank-лок.
- Презентация живёт в `FrameSync::BeginFrame`/`EndFrameAndPresent`, и убрать её из кадра
  можно только вместе с acquire — не флагом. Так делает `bench --offscreen`: свой
  `OffscreenRender` (`bench/src/`) импортирует свою картинку тегом `Swapchain`, `BlitPass`
  пишет в неё как обычно, а `PresentPass` в граф не добавляется (его барьер перевёл бы
  образ в `PRESENT_SRC_KHR`). Кадр при этом ждёт только свою fence, поэтому p50 — работа,
  а не композитор.

## Профилирование

- C++: `engine/core/Profiler.hpp`. Макросы `TRY_PROFILE_BEGIN_FRAME(name)` /
  `TRY_PROFILE_END_FRAME()` (границы кадра), `TRY_PROFILE_SCOPE(name)`,
  `TRY_PROFILE_FUNCTION()`. Зона считается по `std::chrono::steady_clock`, вложенность —
  стек на поток, наружу отдаётся токен `uint64` (не указатель).
- Границы кадра ставит сам профайлер: `BEGIN_FRAME` открывает корневую зону (`EditorApp::Run`,
  `GameApp::Run`), `END_FRAME` её закрывает и пишет `delta_ms`, равный **длительности корня**.
  Поэтому время кадра и полоса корня не могут разойтись: корень всегда тянется от начала
  колонки кадра до её конца. Приложение не оборачивает тело кадра в `TRY_PROFILE_SCOPE("Frame")`
  — всё, что делается между итерациями цикла, всё равно попадает внутрь корня.
- Переключатель — `TRY_PROFILE_ENABLED` в самом заголовке, **не `NDEBUG`**: профилировать
  нужно релиз. При `0` макросы разворачиваются в `((void)0)`, класс `Profiler` не
  компилируется, тело зоны остаётся нетронутым, но кода замера в бинарнике нет (пустая
  функция `Foo()` была 21 байт, стала 1).
- Модель данных: закрытый кадр — это `float delta_ms` + `vector<ProfileEvent>`, где событие
  хранит `scope`, `start_ms` (от начала кадра), `duration_ms`, `depth`, `parent` и `kind`.
  `parent` — индекс объемлющего вызова в том же кадре (`-1` у корня), из него панель строит
  дерево. Агрегаты по кадрам лежат в `ProfileScopeEntry::totals`
  (индекс = `frame - first_frame`). История **не обрезается**: чистит только `Reset()`,
  а `ExportToLogs()` выгружает её в кадр-лог, поэтому таймлайн и сравнение прогонов работают
  по всему захваченному диапазону.
- События лежат в порядке **открытия**: `BeginScope` сразу бронирует слот в
  `current_events_`, поэтому родитель идёт до своих детей, а `EndScope` только дописывает
  длительность; `parent` берётся из брони родителя. Порядок задаёт и разметку события в
  кадр-логе (`parent` кодируется расстоянием `index - parent`, у ребёнка это 1). Если `END_FRAME` вызвать, пока зона
  открыта, бронь уедет в историю — от этого страхует `serial_` (инкрементится при каждой
  передаче кадра в историю): зона с устаревшей бронью пишется новым событием, а не портит
  чужой кадр.
- `END_FRAME` ставится последним в теле кадра (после `Render`). `BEGIN_FRAME` без
  `END_FRAME` закроет предыдущий кадр вместо того, чтобы растить его; зона, открытая до
  цикла (стартовый код), тоже закрывается при первом `BEGIN_FRAME`. `start_ms` у корня
  строго 0, `duration_ms` строго равна `delta_ms` — на этом инварианте держится вид
  таймлайна, его проверяет `tools/agent/.tmp/prof_test.cpp` при отладке профайлера.
- GPU-пассы подвешиваются к корневой зоне кадра (`parent` = последнее событие с `depth 0`),
  поэтому в дереве они — дети `Frame`, а не отдельные корни. Шкала времени у них своя (от
  первого таймстемпа кадра), поэтому колонка `start` у GPU-строк с CPU-строками не
  сравнивается.
- GPU: `GpuProfiler` (`src/GpuProfiler.cpp`) на `VkQueryPool` + `vkCmdWriteTimestamp2`.
  `RenderGraph::Execute` сам оборачивает **каждый пасс** — имена берутся из
  `IRenderPass::Name()`, инструментировать пассы не нужно и не надо. Запросы слота
  сбрасывает `BeginCommands` командой `vkCmdResetQueryPool` (host-вариант требует фичи
  `hostQueryReset`, поэтому не используется). Результаты читаются через
  `kMaxFramesInFlight` кадров; номер кадра запоминается в `slot_frame_` при `EndFrame`,
  иначе события уедут в чужой кадр.
- `BeginFrame` и `EndFrame` у `GpuProfiler`/`RenderGraph` обязаны идти парой в одном кадре:
  `BeginFrame` читает прошлое и ставит `pending_reset_`, `Execute` сбрасывает запросы.
- CPU-зону вокруг пасса не ставь: GPU-строка уже есть, а CPU-время пасса — это в основном
  запись команд, а не полезная работа. Исключение — те зоны, что уже стоят: `Render.Collect`/
  `Render.Compile`/`Render.Execute` внутри `Render.Graph` (их ставит сам `RenderGraph`) и
  `Opaque.Collect` (с детьми `Opaque.SceneRead` — чтение сцены из скрипта, и `Opaque.Sort` —
  сортировка ключей) плюс `Opaque.Draws`. Они разделяют `Render.Graph`, который иначе одним
  числом прятал и чтение сцены, и запись команд.
- **Счётчики кадра — не время, а количество работы.** `Profiler::AddCounter(name, value)`
  (`TRY_PROFILE_COUNTER` в C++, no-op при `TRY_PROFILE_ENABLED=0`) складывает значение внутри
  кадра и едет в кадр-лог тегами `Counter`/`Values`; `tools/prof-report.sh` печатает их
  блоком `== frame work ==`, `bench.sh` — строкой `work per frame`. Сейчас считаются
  `opaque.draws`, `opaque.triangles`, `opaque.descriptors` (сюда входят и
  `vkCmdBindDescriptorSets` материала, и пуш дескрипторов TLAS/AO), `prepass.draws`.
  `draws` считает **draw calls**, а не объекты: после instancing группа mesh+material — один
  вызов. Счётчики складываются, а не перезаписываются: редактор рисует мир дважды, и это
  работа кадра.
- Пасс `TlasPass` называется `RT.Tlas`, поэтому сборка TLAS — своя строка в GPU-таблице
  отчёта, а не часть `Opaque`. CPU-цена сборки размечена в `RayTracingScene::RecordBuild`:
  `RT.TlasBuild` (вся сборка) с детьми `RT.TlasFill` (заполнение списка инстансов),
  `RT.TlasRecord` (вызов `vkCmdBuildAccelerationStructuresKHR` + барьер) и `RT.TlasResize`
  (пересоздание структуры). Без этих зон те же миллисекунды читались как `Render.Execute`,
  то есть как накладные расходы графа.
- В скрипты профайлер отдаётся биндингами `tryRenderer`: зоны (`ProfileScopeCount`,
  `ProfileScopeName`, `ProfileScopeKind/Depth/Calls`, `ProfileScopeHistoryAt`), история зоны
  за весь захват (`ProfileScopeTotalCalls/TotalMs/MinMs/MaxMs` — считаются в `BeginScope`/
  `EndScope`, у GPU-пассов — в `AppendGpuEvent`), кадры (`ProfileFrameCount/Ms`,
  `ProfileFrameEventCount`), события (`ProfileEventScope/Start/Duration/Depth/Kind/Parent`),
  управление (`ProfileBegin/End`, `ProfileIsRecording/SetRecording`, `ProfileReset`,
  `ProfileExportToLogs`). Индексы кадров абсолютные: 0 — самый старый из сохранённых.
- Каптион на диск (`ProfilerLog.hpp/.cpp`) — то, что работает **без UI**: `game_client`
  профилируется так же, как редактор. `StartCapture()` открывает два файла с общим
  таймстемпом: `logs/profiler-<ts>.tryprof` (компактный бинарный поток кадров) и
  `logs/profiler-<ts>.txt` (строка раз в секунду — `tail -f`). `game_client` стартует каптион
  сам в `Init` (`TRY_PROFILE_CAPTURE=0` выключает), `StopCapture` — в `Shutdown`.
- Формат: заголовок `TRYPFL01` + записи `Scope` (id, kind, depth, имя), `Frame` (dt в µs,
  число событий, события) и `Repeat` (dt + только тайминги, если структура кадра совпала с
  предыдущей). Всё — LEB128 varint, поэтому у стабильного цикла событие стоит 2 байта, а не
  пять. Замер на тесте: 7.7k кадров по 4 вызова = 127 KB (~17 байт на кадр); в реальном
  кадре из 14 вызовов это ~50 байт, то есть 50 KB/s при 1000 fps. CSV на том же прогоне —
  ~1 KB на кадр, в 20 раз больше (это и было «200 МБ за пару минут»). Разрешение — микросекунды: поле `ns` удвоило бы файл, а
  вызов короче микросекунды всё равно надо смотреть агрегатами, а не одиночной полосой.
- GPU-пассы доезжают на `kMaxFramesInFlight` кадров позже, поэтому кадр уходит в поток с
  задержкой `kProfilerCaptureDelayFrames` (4): иначе в логе не было бы GPU-дорожки. Хвост
  дописывается в `StopCapture`. Поток ограничен `max_bytes` (64 MB по умолчанию) и
  останавливается на границе кадра — файл остаётся читаемым; статус при этом продолжает
  писаться.
- `ExportToLogs()` пишет **тот же формат** из памяти, `ImportLog()`/`ProfileImportLatestLog`
  читают его обратно в историю (импорт останавливает каптион: id зон после подмены таблицы
  разъехались бы). `Reset()` тоже останавливает каптион — по той же причине.
- Ожидания внутри кадра названы (`FrameContext.cpp`): `Render.WaitFence` (`vkWaitForFences`),
  `Render.Acquire` (`vkAcquireNextImageKHR`), `Render.Submit` (`vkQueueSubmit2`),
  `Render.Present` (`vkQueuePresentKHR`), плюс `Render.Graph` вокруг
  `Collect/Compile/Execute` (`EditorRender`/`GameRender`). Без них собственное время `Render`
  было чёрным ящиком, в котором на 1000 fps лежало ~76% кадра. Замер на llvmpipe: `Present`
  78.8%, `Graph` 16.4%, `Submit` 0.9%, `WaitFence` 0.8%, `Acquire` 0.2% — то есть кадр
  упирается в презентацию (очередь/композитор), а не в запись команд и не в ожидание fence.
  Внутри `Render.Graph` вызывается скрипт, который строит интерфейс, поэтому `DrawEditor` и
  панели висят под ним, а не под `EditorUpdate`.
- Запись **выключена по умолчанию** (`recording_{false}`) и переключается на ходу:
  `SetRecording` — одна атомарная загрузка в горячем пути, при выключенной записи зона не
  берёт таймстемпов и не пишет событий. Время кадра при этом всё равно считается
  (`LastFrameMs`): корень меряется всегда. GPU-теймеры тоже молчат, пока запись выключена.
- Кнопки панели и что они делают: `Record` — держать кадры в памяти для панели; `Save to
  logs` — выгрузить то, что уже в памяти, прямо сейчас; `Capture to file` — писать
  `logs/profiler-<ts>.tryprof` + `.txt` на ходу (сам включает `Record`); `Open latest` —
  загрузить свежий файл в панель. `Reset` чистит историю и глушит каптион.
- `VSync` в панели переключает режим презентации без перезапуска: панель только просит
  (`EditorRender::RequestVSync`), а swapchain пересоздаётся в начале следующего кадра — из
  панели нельзя, в этот момент command buffer уже пишется по старым образам.
- Каптион в редакторе включается и без клика: `TRY_PROFILE_CAPTURE=1 ./editor` (в игре он
  включён всегда, `=0` выключает).
- Читать кадр-лог: в редакторе — `Profiler` → `Load latest`, без GUI — `tools/prof-report.sh`
  (`tools/prof_report.cpp`, собирается по требованию). Отчёт печатает перцентили кадра,
  таблицу зон по суммарному и по собственному времени (self = своё минус дети) и самые
  медленные кадры с их вызовами. Собственное время корня `Render` — это `vkWaitForFences`/
  `vkAcquireNextImageKHR`/`vkQueuePresentKHR` внутри `EditorRender::Render`, то есть ожидание
  презентации, а не работа CPU: на 1000 fps кадр обычно упирается именно в него.
- Строка статуса: `frames=2972 fps=2971.3 dt=0.337 dt_max=0.445 ev=4.0 wall=1000ms
  top=Phase.A:598.0,...`. Корень кадра в `top` не попадает (он всегда занимает всё окно),
  прирост считается по `total_ms` зон за окно, имена без пробелов и запятых — строка
  остаётся разборчивой скриптом.
- Панель — `editor/daslang/panels/debug/ProfilerWindow.das`: слайдер всего захвата в самом верху, общий
  таймлайн (полоса на вызов, длина = длительность, дорожки по `depth`, зум по `Ctrl`+колесо и
  кнопками, панорамирование перетаскиванием), дерево вызовов закреплённого кадра и блок
  выделенного вызова. Обзорные вещи живут в отдельных окнах, которые рисует тот же
  `DrawEditor` рядом с панелью: `Plot` (мультиграфик) и `Scopes` (все зоны, отсортированные
  по стоимости). `Capture` включает запись в файл, `Load latest` подхватывает самый свежий
  `*.tryprof` из `logs/` (своя панель для игры не нужна). Числа печатаются с фиксированной
  точностью: иначе строка дрожит на каждом кадре.
- График `DrawPlotWindow` держит **свою** камеру (`plot_first`/`plot_count`/`plot_follow`), а не
  камеру таймлайна: иначе зум на вызове оставлял в графике две точки и рисовать было нечего.
  Камера целыми кадрами — кривая читается с точностью до пикселя, а не вызова, — и двигается
  своей рейкой `DrawPlotSlider` (та же `DrawRail`, что у слайдера панели), перетаскиванием
  внутри графика, `Ctrl`+колесом и кнопками `+`/`-`; двойной клик — весь захват. Открытое окно
  начинает на живом крае с окном `DEFAULT_PLOT_FRAMES` (=2000) кадров (на 1000 fps это пара
  секунд), `Reset` и `Open latest` возвращают его к этому виду. Y-шкала: `Auto scale` (по
  видимому окну, вместе с временем кадра) или ручной `Y max`.
- Окно `Scopes` (`DrawScopesWindow`) — живая версия таблицы из `tools/prof-report.sh`: все
  зарегистрированные зоны, отсортированные по `total_ms` за весь захват (сумма с детьми,
  плюс `avg` = `total/total_calls`, худший `max_ms` и число вызовов). Это единственное место,
  где видна зона, которой нет в закреплённом кадре. Сортировка пересобирается не чаще
  `RANK_REFRESH_SEC` (0.5 s): суммы только растут, порядок почти не меняется, а список,
  прыгающий каждый кадр, читать нельзя. Цветной квадратик в строке означает ровно одно —
  зона добавлена в график, и это её цвет; у остальных ничего не рисуется.
- Слайдер `DrawTimelineSlider` — та же камера, что у таймлайна: тронул ползунок -> `follow`
  снят, довёл до правого края -> снова живой край (`follow` включается, галочка обновляется).
  Ползунок держит точку захвата (`slider_grab`), поэтому не прыгает под курсор, а нажатие на
  пустую рейку сначала центрирует его — клик и перетаскивание одно движение. Когда захват
  влезает целиком, ползунок занимает всю рейку и камера не двигается.
- Меню вызова одно на все места (`DrawScopeMenuBody`): правый клик по полосе таймлайна, по
  строке дерева или по строке списка зон открывает Add/Remove from plot, Zoom to this call,
  Pin this frame и Reset all history. Меню живёт дольше наведения, поэтому вызов, на который
  его открыли, хранится в `menu_scope`/`menu_frame`/`menu_event`; в попапе кнопки `...` в
  строках нет, строка списка зон теперь один `InvisibleButton` с отрисовкой на draw list.
- График — отдельное окно `Plot` (открывается кнопкой `Plot` и сам, когда добавляешь серию):
  в панели он был высотой в сотню пикселей и не читался. Он читает ту же камеру, что и
  таймлайн, и рисует окно кадра на всю свою высоту; при окне длиннее `PLOT_SAMPLES` (=2048)
  кадров кривая сэмплируется с шагом, и в углу честно написано «1 sample in N frames» —
  иначе 150k чтений истории на серию за кадр уходили бы в панель, которая меряет кадр.
- Таймлайн — две полосы: CPU по дорожкам `depth`, ниже разделителя GPU-пассы по своим
  дорожкам (по одной на пасс, порядок стабилен, пока стабилен граф). GPU-полосы всегда в
  фиолетовой гамме и с обводкой: CPU-время и GPU-время нельзя путать. Число дорожек берётся
  из таблицы зон (`EnsureLaneCounts`, кеш по `ProfileScopeCount`), поэтому высота таймлайна
  меняется только при появлении новой зоны.
- Окно из тысяч кадров рисуется **агрегатом** (`IsAggregateView`): при `px < 4` на кадр или
  больше `MAX_DRAWN_CALLS` (=20000) видимых вызовов вместо полосы на вызов рисуется колонка
  на 3 px — бледная полоса времени кадра и стопка фаз (`depth == 1`, дети корня; глубже
  считать нельзя — вложенные зоны посчитались бы дважды). Колонки считаются
  `ProfileRangeScopeMs`/`ProfileRangeFrameMsMax` — один залоченный вызов на диапазон кадров,
  а сам агрегат пересобирается не чаще `AGG_REFRESH_SEC` (0.12 s): на 1000 fps окно
  сдвигается на кадр за кадр, и пересборка каждый кадр была бы ровно той работой, от которой
  агрегат избавляет. Это ключевое: до него панель на 50k кадров делала по мутексу и
  `CalcTextSize` на **каждый вызов каждого видимого кадра** и съедала кадр, который меряет.
- Имена зон и их ширины кешируются (`EnsureScopeNames`): один `ProfileScopeName` + один
  `CalcTextSize` на зону, а не на вызов. Кеш сбрасывается, когда меняется `ProfileScopeCount`
  (и явно — из `Reset` и `Load latest`: там меняются имена при том же числе).
- Дорожка — 20 px, полоса 18 px: на 13 px подписи не читались. Минимальная ширина полосы
  4 px, иначе вызов в 0.05 ms при любом зуме остаётся волоском. Максимальный зум 1e7 px на
  кадр: при 1 px ≈ 1.6 ns он упирается в разрешение таймстемпов, а не в камеру. Имя
  печатается внутри полосы, если оно влезает, иначе — справа от неё, но только если там
  есть место: на каждую дорожку хранится правый край последней подписи (`label_end`), иначе
  на среднем зуме подписи налезали друг на друга.
- Колонки кадров чередуются еле заметной подложкой, над каждой печатается номер кадра
  (при зуме ≥ 60 px на кадр): обрезанная окном колонка иначе читается как оборванная полоса.
- Клик по полосе выбирает **вызов** (`focus_frame` + `selected_event`), клик по пустому
  месту — только кадр. Выделенный вызов обводится контуром (заливка перекрывала бы соседей),
  закреплённый кадр — линией в 2 px, а не заливкой на всю высоту. Полоса, которую выбрал бы
  клик, обводится под курсором ещё до нажатия (`PickCall` + `DrawCallOutline`).
- Геометрия полосы в одном месте (`BarSpan`): отрисовка, попадание и контур читают один и
  тот же прямоугольник, поэтому подсветка не может «съехать». Попадание выбирает самый
  глубокий вызов (родитель не перебивает ребёнка), затем строгое попадание, затем более
  короткий.
- Камера хранится парой `cam_first` (номер кадра) + `cam_frac` (доля кадра): на 1e7 px на
  кадр один float не держит и номер кадра, и долю. Позиции полос считаются относительно
  `cam_first`, поэтому на длинном захвате (десятки тысяч кадров) нет дрожания.
- Зум идёт **вокруг курсора** и снимает `Follow live`: то, что под мышью, остаётся под
  мышью. Он висит на `Ctrl`+колесо: без `Ctrl` колесо листает панель, иначе зум срабатывал
  случайно, стоило провести мышью над таймлайном. Двойной клик по полосе разворачивает вызов
  почти на всю ширину (`ZoomToCall`).
- Камера: галочка `Follow live` — единственный переключатель «живой край / кусок прошлого».
  Пока она стоит, правый край камеры приклеен к последнему кадру, а зум сохраняется;
  перетаскивание и зум снимают галочку (пользователь ушёл в прошлое), повторное включение
  возвращает к живому краю с тем же `px_per_frame`. Клик по таймлайну фиксирует кадр
  (`focus_frame`) **и снимает галочку** (`FreezeCamera`): иначе камера уезжала бы к живому
  краю, и закреплённый кадр выходил из окна. Дерево всегда показывает закреплённый кадр;
  выбор строки в дереве тоже закрепляет кадр.
- Дерево строится один раз на кадр (`BuildTree`): списки детей через `first_child`/
  `next_sibling` и итеративный DFS. События идут в порядке закрытия, поэтому дети
  вставляются в голову списка при обратном обходе — так они остаются в порядке старта.
  Кеш сбрасывается, когда меняются `frame` или число событий (GPU-пассы доезжают позже).
- Блок выделения (`DrawSelectionDetails`) показывает сам вызов (start, duration, доля
  кадра), число вызовов этой функции в текущем кадре и историю за весь захват: сколько раз
  вызвана, суммарное/среднее/минимальное/максимальное время, путь от корня.
- `Export` (`Profiler::ExportToLogs`) пишет `logs/profiler-YYYYMMDD-HHMMSS.csv` (локальное
  время) с колонками `frame,frame_ms,event,parent,depth,kind,scope,scope_name,start_ms,
  duration_ms` — по строке на вызов, дерево восстанавливается по `parent`. `logs/` в
  `.gitignore`: это результат прогона, а не исходники.
- Инструментированы и сами приложения: корень кадра, фазы `Input.PollEvents`,
  `Time.NewFrame`, `Async.Pull`, `Async.Submit` и `Render` в `EditorApp`/`GameApp`,
  `DrawEditor` и панели редактора через `[profile]`, `GameUpdate`. Без этого дерево
  выродится в один корень, а время кадра будет «теряться» между детьми корня.
- Скрипты инструментируются макросом `[profile]` / `[profile(name = "...")]` из
  `tryengine/core/Profiling`. Две аннотации в daslang нельзя писать двумя строками — только
  `[export, profile]`. При выключенном C++-профайлере `apply` макроса не трогает тело, и в
  скрипте не остаётся вызовов.
- Язык `.das` — только английский (см. корневой `AGENTS.md` §7).

## Игровой UI (`UiPass`, `UiSystem`, `tryUi`)

- `UiPass` (`src/UiPass.cpp`, имя пасса `Ui`) читает плоский список команд из скрипта
  (`[export] get_ui_draw_cmds`, массив `UiDrawCmd`) и **сам** разворачивает его в вершины:
  глифы текста собираются здесь, а не в daslang (push вершины в скрипте ~45 нс, команды —
  ~60 нс). Один `vkCmdDraw` на серию команд с одинаковыми `(material, scissor)`.
- Текстура в UI — отдельный материал на guid (`UiSystem::TextureMaterial`): `Material` с тем же
  шейдером, что и базовый, но `albedo_map` привязан к картинке (как атлас шрифта в базовом).
  Материал кешируется по guid и пересобирается, если `TextureSampler` перезапечён; старый
  материал уничтожается сразу, а его набор дескрипторов доосвобождает `DeferredGpuDelete`.
  Команды UI несут материал указателем, поэтому `UiPass` об этом ничего не знает.
- Пасс пишет `ForwardColor` своего scope с `LOAD_OP_LOAD`, без depth, с
  премультиплицированным блендингом (`RasterState.blend_enable` +
  `ONE/ONE_MINUS_SRC_ALPHA`). Регистрируется **после** `OpaquePass` в том же scope и должен
  быть последним писателем `ForwardColor`: явного `DependsOn` у графа нет, порядок держится
  на индексной стабильности топосорта, а читатели (ImGuiPass, BlitPass) получают ребро
  через producer. Меняешь порядок `AddNode` — проверь композит вьюпорта и игры.
- Контракт раскладки: `UiDrawCmd` = 80 Б, `UiVertex` = 64 Б (оба под `static_assert`),
  push constants `{ VkDeviceAddress vertices; VkDeviceAddress frame; }`,
  `UiFrameData { viewport, pad, params }`, где `params.x = onedge/255`,
  `params.y = pixel_dist_scale`. Вершины и кадр едут через транзиентный аллокатор с
  выравниванием 16 (std430), как в `GizmoPass`.
- `Ui.slang`: режим лежит в `params.x` вершины — `0` заливка скруглённого прямоугольника,
  `1` SDF-текст, `2` текстурированный квад, `3` рамка. У фигур `shape.xy` — radius/border,
  `shape.zw` — половина размера, `uv` — локальные пиксели; у текста `params.y` — px на em.
  `albedo_map` (set 1) — атлас шрифта; кастомный UI-материал обязан сохранить этот binding.
- Вершинный шейдер UI обязан брать **абсолютный** индекс вершины. `SV_VertexID` в Slang — это
  HLSL-семантика с нумерацией от начала draw: бэкенд SPIR-V вычитает `gl_BaseVertex`, а для
  неиндексированного `vkCmdDraw(count, 1, firstVertex, 0)` `gl_BaseVertex == firstVertex`.
  Проход рисует все серии из одного массива вершин и передаёт смещение серии именно в
  `firstVertex`, поэтому с `SV_VertexID` смещение молча терялось: каждая серия читала
  `pc.vertices[0..count-1]` (картинка рисовалась базовым материалом в серии текста, т.е.
  выглядела как атлас шрифта). Используй `SV_VulkanVertexID` — он отображается в
  `gl_VertexIndex` как есть. То же правило для любого шейдера, который индексирует
  BDA-массив по `firstVertex`; для `vkCmdDrawIndexed(..., firstIndex, ...)` с ramp-индексом
  обе семантики совпадают.
- Шрифт — обычный ассет: `.ttf` в `game/assets`, `FontImporter` (editor) печёт
  `FontBinary` (metrics + вложенный `TextureBinary` с R8 SDF-атласом), `FontLoader`
  поднимает атлас через `TextureLoader::Parse`. Атлас привязывается к материалу через
  `Material::SetRawTexture`: это текстура не из `ResourceManager`, и после
  `FinalizeDescriptors` материал выделяет новый descriptor set, как при live-правке.
- `UiSystem` — сервис процесса (один на приложение). Он **не запрашивает** ресурсы: базовый
  материал задан `UiConfig.material_key` (константа `kUiMaterialKey`, `ui/ui.mat`) и лежит в
  бандле `game` обычным ассетом; `Tick` только опрашивает `ResourceManager`.
  Единственная точка чтения с диска — `Loader`; шрифты и текстуры экранов приходят из
  бандлов, `UiSystem::TextureMaterial`/`FontMaterial` лишь читают готовые
  `TextureSampler`/`Font` и один раз пишут ошибку, если ресурс никто не
  предзагрузил. Сеттера `UiSetAssets` нет: базовый материал — фиксированный конфиг, а
  шрифт/текстура выбираются виртуальным путём через `Catalog` и превращаются в материал
  на месте. Бандл обязан объявить `ui/ui.mat`: отдельного `AddResource` у загрузчика больше
  нет.
- Материал на шрифт строится `FontMaterial(font_id)`: тот же шейдер, `albedo_map` = атлас
  шрифта. `FontForMaterial` — обратный поиск для текстовой команды. Кэш перестраивается при
  перезапекании атласа: старый материал уничтожается сразу, его набор доосвобождает
  `DeferredGpuDelete`. `UiStyle.font`/`material` — виртуальные пути, а не guid; UI резолвит их
  через `Catalog`, один C++-каталог на процесс.
- SDF-параметры (`onedge_value`, `pixel_dist_scale`) — одни на проход (`UiFrameData.params`),
  поэтому все UI-шрифты должны иметь одинаковые `FontBakeSettings`; до per-batch push
  constants разные настройки не поддержаны.
- Скриптовые биндинги `tryUi` достают `UiSystem` через `UiSystem::ForScripts()`, **без**
  `das::Context*` и приведения к `TryengineContext`: CLI-контекст — обычный `Context`, и
  такое приведение падает. Все биндинги с глобальным состоянием регистрируются с
  `SideEffects::accessGlobal`; чистых биндингов у `tryUi` нет.
- Если базовый материал ещё не готов, UI молчит: дерево строится, пасс ничего не рисует.
  Один раз пишется ошибка, если материал не был предзагружен бандлом.
- GPU-строка пасса в профайлере появляется сама (имя `Ui`); CPU-зону вокруг пасса не ставь.

## Directional light, небо и ray-query тени

- **Directional light один на сцену.** Компонент `DirectionalLight` (`tryengine/ecs/Types`)
  — обычная авторская сущность; `Render.das::get_directional_light` берёт **первую**,
  нормализует `direction` (вектор направлен **на** свет, это же L в шейдере) и
  **поворачивает его мировым поворотом сущности** (`WorldTransform.rotation`): направление
  авторское и локальное, поэтому гизмо/Инспектор на Sun-ноде реально меняют угол падения.
  В C++ это
  `CollectDirectionalLight` (`LightPass.hpp`) и `DirectionalLightGPU` (`RenderCommon.hpp`,
  `[cpp_layout] DirectionalLightC` = 28 байт: направление и упакованный цвет + intensity +
  флаг теней). Блок лежит **хвостом** `FragmentDataGPU`/`FragmentData`: шейдер, собранный до
  появления поля, его просто не читает.
- **Небо — процедурный пасс, не кубмап.** `SkyPass` (`engine/graphics`) — полноэкранный
  треугольник, шейдер `engine_content/shaders/Sky.slang` с зашитым в `.meta` guid
  `SkyPass::kSkyShaderGuid`. Пасс регистрируется **после** `OpaquePass` своего scope и
  пишет те же `SceneColor`/`SceneDepth` теги: глубину он только читает, а полноэкранный
  треугольник стоит в дальней плоскости (`z == w`), поэтому аппаратный тест оставляет небо
  только там, где opaque оставил дальнюю плоскость. `SV_Depth` не пишется: шейдер, который
  его эмитит, теряет early-Z и считается на закрытых пикселях. Шейдер — engine-ассет, но в
  пак не попадает сам: его объявляет бандл (`game/bundles/game.bundle`, ключ
  `engine/sky.slang`), как шрифт. Пасс не выключается, пока шейдер грузится, — иначе его
  `Collect` никогда бы не вызвался и загрузка не началась.
- **Модель неба одна на три потребителя.** `engine_content/shader_modules/engine/sky.slang`
  — single-scattering Rayleigh/Mie в плоской экспоненциальной атмосфере; её читают `SkyPass`,
  ambient/отражения `Standard.slang` и `RayTrace.slang`. Параметры едут блоком `SkySettings`:
  13 float в `RenderSettings.hpp` (зеркало `SkyC` в `Render.das`), одним и тем же BDA-указателем
  в push constants `SkyPass`, в хвост `FragmentData` (материал) и в `TraceScene` (трассировщик).
  Авторинг — компонент `Sky` в сцене; `GetSkySettings` заполняет блок, приложения копируют его
  в `RenderSettings::sky` каждый кадр (как `SceneSettings`). `time` — из корневого клока, для
  анимации сияния; без компонента возвращаются ясные умолчания.
  Луч зрения интегрируется по `u`, доле рэлеевской колонки (`rho*dt` превращается в
  равномерный `du`): 12 отсчётов на небе, 3–4 в ambient. Ночью `SkyAtmosphere` гаснет
  `smoothstep(-0.32, 0.02, sun.z)`, иначе плоская модель светит небо всю полярную ночь.
  Погода — `overcast` (гасит прямое солнце через `SunWeather` в обоих путях, серый потолок,
  скрывает звёзды/сияние) и `haze` (только горизонт). `DirectionalLight.time_of_day` +
  `latitude` — единственное место, где считается солнечная траектория; `-1` оставляет
  авторский `direction`, поэтому старые сцены не меняются. Ночью марш атмосферы пропускается
  (`SkyNight >= 0.999`), поэтому сияние на весь кадр в 1080p — 0.371 ms против 0.765 без
  отсечки, полдень на пустой сцене — 0.517 ms; на сцене с 600 тел — 0.33–0.35 ms, ambient
  добавляет ~0.1 ms к `Opaque`.
- **Тени — VK_KHR_ray_query, опция, а не обязательная возможность.** `VulkanDevice` больше
  не добавляет `VK_KHR_acceleration_structure` + `VK_KHR_ray_query` в required: после выбора
  адаптера `SupportsRayTracing()` проверяет наличие расширений и фич и включает их только
  тогда. `RenderFeatures::ray_tracing` — единственный ответ, который читают меню и пассы;
  `TRY_NO_RT=1` выключает их принудительно (так no-RT путь проверяется на 3050).
- **Без RT Standard грузится в варианте без `RayQuery`.** `Standard.slang` помечен
  `TRY_NO_RAY_TRACING_SUPPORTED`; `ShaderCompilerSystem::Compile` компилирует файл второй раз
  с `#define TRY_NO_RAY_TRACING`, `ShaderBinary v6` хранит второй набор SPIR-V/рефлексии, а
  `ShaderLoader` выбирает его по `SupportsRayTracing()`. В варианте нет `tlas`, нет
  `[require(spirv, spvRayQueryKHR)]`, `sunShadow` возвращает 1.0. `MeshLoader` без RT не
  строит BLAS; `TlasPass` и `RayTracePass` не работают (`RayTracingScene::Available()`), меню
  «Ray tracing» остаётся выключенным.
- **`VK_KHR_deferred_host_operations` включается явно, но только вместе с AS.** По
  спецификации `VK_KHR_acceleration_structure` без него не включается, и в Debug-сборке
  `vkCreateDevice` отвергается с `VUID-vkCreateDevice-ppEnabledExtensionNames-01387`.
  vk-bootstrap зависимости сам не тянет, поэтому расширение включается в том же
  `if`, что и AS/RQ.
- **BLAS принадлежит мешу и строится в загрузчике, если RT есть.** `MeshLoader` пишет
  сборку в тот же one-shot submit, что и заливку буферов, и ждёт fence; scratch и временный
  буфер живут до этого ожидания (`FreeMeshBlasBuildResources`). Позиции/индексы обязаны
  иметь `VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR`. UInt8-индексы
  (мелкие меши) для AS не годятся — загрузчик расширяет их в UInt16 во временном буфере.
  Без RT шаг 6 пропускается: меш грузится без BLAS, TLAS его всё равно не увидит.
- **TLAS — отдельный пасс и один на кадр, а не на scope.** Строит `TlasPass`
  (`Name()` = `RT.Tlas`), чтобы цена сборки была отдельной строкой профайлера и не
  раздувала `Opaque`. Список инстансов приходит через CPU-blackboard: `OpaquePass::Collect`
  кладёт `TlasBuildRequest` (span на отсортированную очередь + `needed`), а `TlasPass`
  исполняется раньше Opaque, поэтому читает список в `Execute`, а не в `Collect` — все
  Collect кадра идут до любого Execute. В редакторе проходов два (editor и game scope),
  у них общий command buffer, поэтому второй вызов `RecordBuild` гасит сам
  `RayTracingScene` (`last_build_cmd_`). Сборка пишется **до** `BeginRendering`:
  `vkCmdBuildAccelerationStructuresKHR` внутри render pass запрещён. Слоты —
  `kMaxFramesInFlight`; старый TLAS слота можно уничтожать при росте capacity, потому что
  `FrameSync::BeginFrame` уже дождался fence этого слота.
- **Без потребителя TLAS не перестраивается, но на RT-устройстве и не пропадает.**
  `needed` ложно, когда солнце не пускает луч (`cast_shadows`) и трассировщик-превью
  выключен; тогда пасс пропускает сборку, а слот биндит структуру прошлого кадра. Нулевой
  хэндл был бы хуже устаревшего: `OpaquePass::RecordDraws` выбрасывает draw'ы, чей шейдер
  биндит `AccelerationStructure`, а RT-вариант `Standard.slang` объявляет биндинг всегда —
  кадр стал бы пустым. На устройстве без RT варианта с биндингом нет, `TlasPass` вообще не
  исполняет сборку. `RayTracePass::Collect` выставляет `needed = true` сам: его консумер не
  про тени.
- **Буфер инстансов TLAS — кешируемая host-память, и это не мелочь.** Он переписывается
  целиком каждый кадр, поэтому лежит в host-visible памяти; но `VMA_MEMORY_USAGE_AUTO` с
  resizable BAR отдаёт host-visible **VRAM**, где каждая запись идёт по PCIe: замерено
  1.7 мкс на инстанс (0.87 ms на 500 объектов, 34% CPU кадра). `HOST_ACCESS_SEQUENTIAL_WRITE`
  тянет за собой write-combined память, а `VkAccelerationStructureInstanceKHR` заполняется
  по полям — 0.29 мкс на инстанс. Правильно `HOST_ACCESS_RANDOM_BIT` +
  `VMA_MEMORY_USAGE_AUTO_PREFER_HOST` (host-cached): те же 500 инстансов — 0.006 ms. Правило
  общее: CPU пишет в маппленный буфер каждый кадр — проси кешируемую host-память и не
  полагайся на `AUTO`, если не готов, что это окажется BAR.
- **TLAS едет в set 0 push-дескриптором.** Структура перестраивается каждый кадр, поэтому
  в наборе материала (set 1) или в обычном наборе слота она жить не может:
  `ShaderLoader` создаёт set 0 (pass scope) с `PUSH_DESCRIPTOR`, `OpaquePass` пишет TLAS
  через `vkCmdPushDescriptorSet` перед каждым draw шейдера, у которого в рефлексии есть
  `ShaderResourceKind::AccelerationStructure`. У no-RT варианта `Standard.slang` этого
  биндинга нет, и set 0 содержит только `ao_map`. Пустой TLAS (0 инстансов) строить можно —
  это легальный «нет попаданий», поэтому на RT-устройстве дескриптор всегда валиден.
- **Скиннинг в тени не входит.** В TLAS попадают только жёсткие меши (`joint_count == 0`):
  позиции скиннинг-меша на GPU остаются в bind pose, и тень не совпадала бы с анимацией.
  Для персонажей нужен per-frame refit BLAS или GPU-скиннинг — отдельная задача.
- **Рефлексия поднимает формат.** `ShaderResourceKind::AccelerationStructure` и
  `ShaderParamType::Color` дописаны в конец; у параметра материала появились `is_color`,
  `range_curve` (Serializer v5). Вариант без ray tracing добавил в контейнер второй набор
  SPIR-V/рефлексии, поэтому `kShaderBinaryVersion = 6`, а `SlangImporter::GetVersion()` = 9:
  иначе старые `.tshd` со свежим штампом не переимпортировались бы и материалы не загрузились.

## Рантайм-геометрия (`ProceduralMesh`)

- Меш, которого нет на диске, — это `ProceduralMeshCache` (`ProceduralMesh.hpp`). Скрипт-генератор
  отдаёт массивы (`CreateProceduralMesh` из `tryResources`), кеш собирает из них `MeshBinary`-
  раскладку и грузит **тем же** `CreateMeshOnGpu` (`src/MeshLoader.cpp`), что и артефакты: буферы,
  one-shot submit и BLAS. Поэтому процедурный меш так же рисуется и трассируется, как импортированный,
  и второй путь загрузки не появляется.
- **Сглаживание нормалей зависит от угла.** У `BuildPrism` соседние боковые грани делят вершины
  только когда угол между ними мал (`2π/sides < 0.55`); у четырёхгранной призмы каждая грань
  получает свою нормаль. Иначе радиальные нормали в углах усредняются, и зеркальная грань
  отражает внутрь соседней (в трассировщике — чёрное ребро). Тест `procedural_geometry`
  проверяет, что 4-гранная призма плоская, а 12-гранная — сглаженная.
- Ключ меша — хеш параметров рецепта (его считает `tryengine/render/Procedural`): одинаковая
  геометрия грузится один раз, правка параметра даёт новый ключ и новый меш.
- Владение — по отрисовке, а не по сущности: `OpaquePass::Collect` сначала зовёт `Purge(frame)`
  (освобождает всё, что не рисовалось `kMaxFramesInFlight + 1` кадров), а `CollectDrawable` зовёт
  `Touch(mesh, frame)` на каждый draw. Крючка на удаление сущности в ECS нет, и он не нужен:
  коллектор и так обходит все сущности кадра, а «не рисовалось» = «на него больше никто не ссылается».
  Уборка отложена на кадры в полёте, иначе записанный command buffer держал бы освобождённый BLAS.
- Вершины пакуются в формат меша общими `PackNormalSNorm8x4`/`PackUVHalf2`
  (`MeshPacking.hpp`): тот же код у импортёра (`MeshProcessor`), поэтому раскладка не расходится.
- Индексы процедурного меша — всегда UInt16/UInt32 (BLAS не принимает UInt8), порог — число вершин
  `0xFFFF`.
- Ретранслируемый меш (террейн-чанк, правка ProBuilder) — это новый ключ, а не мутация буфера:
  старый меш доумирает в кеше, кадр, который его уже записал, не повреждается.

## Режимы показа (`RenderSettings`)

- `RenderSettings` (`RenderSettings.hpp`) — рантайм-переключатели, не принадлежащие объекту:
  `wireframe` и `ray_trace`. Их читает проход (`OpaquePass`/`RayTracePass`) через `engine.TryGet`,
  а редактор меняет через биндинги `tryResources` (`WireframeEnabled`/`RayTraceEnabled`); меню только
  зеркалит состояние, чтобы после перезагрузки скриптов галочка не разошлась с тем, что рисуется.
- `wireframe` — `VkPolygonMode::LINE` в `RasterState`; требует `fillModeNonSolid` (включён в
  `VulkanDevice`). Рисуются те же треугольники, что и заливкой: это режим GL `Polygon`/`Line`, а не
  отдельный edge-меш. Толщина линии — 1 px, расширять её отдельным проходом, когда понадобятся рёбра
  ProBuilder.

## Трассировка сцены (`RayTracePass`)

- Пасс — полноэкранный фрагментный трассировщик по уже существующему TLAS (`RayQuery` в фрагментной
  стадии, как теневой луч в `Standard.slang`). Он ничего не строит: TLAS собирает `OpaquePass` в этом
  же command buffer, пасс только читает `Tlas(frame)`.
- **Порядок — часть контракта.** Трассировщик пишет `SceneColor` и обязан идти после всех остальных
  писателей этого тега (Sky, Grid, Debug, Gizmo): в графе у них нет зависимостей, порядок задаёт
  `AddNode`. Иначе небо закрасит трассированный фон.
- **Число лучей — настройка, а не константа.** `RenderSettings::ray_trace_samples` (меню View →
  `Ray tracing: 4/16/64 rays`, биндинги `RayTraceSamples`/`SetRayTraceSamples`) уезжает в
  `SceneRecord::samples` и там же ограничивается (`kMinSamples`/`kMaxSamples`); пасс трассирует
  полное разрешение при любом значении, поэтому это только обмен времени кадра на оставшийся
  шум.
- **Прогрессивное накопление.** Несколько сэмплов на пиксель — это шум, который не сходится, поэтому
  пасс держит постоянный буфер истории (`RayTracePass::history_*`, один `float4` линейной
  радиации на пиксель, BDA в `TraceScene`) и каждый кадр смешивает текущий кадр с ним с весом
  `1/(historySample+1)`. Счётчик сбрасывается, когда меняется камера, солнце или список
  draw'ов (`HistoryKey`, FNV) либо размер вьюпорта: пока камера едет, картинка — один кадр,
  а на неподвижной сходится. Между кадрами буфер пишется и читается фрагментным шейдером,
  поэтому перед рисованием стоит memory barrier; `historySample = 0` — кадр сброса, шейдер
  игнорирует историю и не читает мусор только что выделенного буфера. Буфер не транзиент
  графа: он живёт вне кадра, пересоздаётся по размеру вьюпорта и освобождается в деструкторе
  пасса.
- **Накопление — отдельный флаг, по умолчанию выключено.** `RenderSettings::ray_trace_accumulate`
  (меню View → `Ray tracing: accumulate`, биндинги `RayTraceAccumulateEnabled`/
  `SetRayTraceAccumulateEnabled`) включает историю; без него пасс не выделяет буфер и всегда
  рисует кадр сброса, а `scene.seed` остаётся нулём — шум выборки замирает по позе, зато
  камера идёт без шлейфа. Это два разных режима: интерактивный предпросмотр и сошедшаяся
  картинка (или лаг при движении, если накопление включено).
- **`historySample` — ещё и seed кадра.** При включённом накоплении набор случайных чисел
  берётся из индекса накопления, поэтому кадр N сэмплирует не те же лучи, что N-1, и история
  действительно усредняет. Seed из `frame_index` повторялся через число слотов кадра, шум
  замирал и складывался в полосы на пологих поверхностях.
- **Пишется линейная радиация, без tonemap.** `SceneColor` — тот же 8-битный таргет, что у
  растра, и вьюпорт переводит его в sRGB один раз. Свой Reinhard+гамма в трассировщике
  означал двойное преобразование: картинка выцветала, а градиенты сжимались в десяток
  уровней из 255 и ступеньками складывались в кольца.
- **Нормаль и грань — разные вещи.** `Trace` возвращает и интерполированную нормаль (для шейдинга),
  и геометрическую нормаль хитнувшего треугольника. Смещение луча и тест «входит/выходит из
  среды» берутся только от геометрической: сглаженная нормаль на остром ребре смотрит внутрь
  соседней грани, и луч стартовал внутри тела — на зеркале это чёрные полосы у рёбер. Направление
  следующего луча проверяется против грани (`dot(reflected, face) < 0` — зеркалим от грани), а
  origin ставится с той стороны, куда луч летит.
- **Луч тени стартует от `SHADOW_BIAS`, а не от 2 мм.** Он идёт вдоль нормали освещения от
  `hit.position + normal * SHADOW_BIAS` (2 см, константа общая с `Standard.slang`). При
  скользящем угле луч идёт почти вдоль своей грани, а сглаженная нормаль тесселированной
  кривой разрешает свет там, где нижележащие грани торчат в луч: смещение в 2 мм по грани
  пробивало треугольник, и тень переключалась через сэмпл — на терминаторе появлялась
  дизеренная полоса из полного солнца и ambient. Растр с теми же 2 см был чистым; это и был
  дифф, который разошёлся между путями.
- **Инстанс = слот draw'а.** `RayTracingScene::RecordBuild` пишет в `instanceCustomIndex` индекс draw'а
  в *отсортированной* очереди `OpaquePass`, а не номер собранного инстанса. Трассировщик берёт ту же
  очередь через `ctx.graph.Get<OpaquePass>(scope)->DrawQueue()`, поэтому его таблицы
  (`TraceInstance`/`TraceMaterial` под `instanceCustomIndex`) выровнены с TLAS без второй сортировки.
  Меняешь порядок/фильтр инстансов в `RecordBuild` — меняй и таблицы пасса.
- Материал трассировщика — это UBO стандартного материала (`albedo_color`, `roughness`, `metallic`,
  `transmission`, `ior`), прочитанный на CPU через `Material::GetParamRaw`; поэтому коэффициенты
  правятся в Инспекторе материала, отдельного UI у пасса нет. `ior <= 1` считается «стекло по
  умолчанию» (1.5): старые `.mat` этого поля не знают и получают 0.
- Текстуры в трассировке не сэмплируются: материал даёт цвет, а не картинку. Это осознанно — таблица
  текстур потребовала бы bindless-набора, а лабе нужны коэффициенты, а не альбедо-карта.
- Прямой свет считается **тем же Cook-Torrance**, что в `Standard.slang` (`/π` у диффуза,
  `kD = (1-F)(1-metal)(1-transmission)`, GGX-блик). Без спекуляра у солнца полированная
  поверхность на свету выглядела матовой, а в тени (где остаётся только отражение неба) —
  зеркалом: разница воспринималась как инверсия освещения. `MIN_ROUGHNESS = 0.045` — тот же
  пол, что у растра, иначе `roughness = 0` даёт идеальное зеркало.
- Отражение окружения трассируется, а не подменяется псевдо-IBL растра; поэтому затенённая
  поверхность реально отражает небо, и это **не** баг. Насколько это заметно, задаёт roughness
  материала.
- **Трассируется только зеркало, широкую долю считает растр.** До `MIRROR_ROUGHNESS` (0.15)
  отражение — один луч по зеркальному направлению, дальше пасс берёт тот же
  `AmbientSpecular`, что и растр, и путь на этом заканчивается. Четыре луча на пиксель
  широкую долю не интегрируют: сэмпл высококонтрастной комнаты попадает либо в светлую
  стену, либо в тёмную, и отражение схлопывается в пять уровней `k/4`, которые ложатся по
  краям сцены кольцами на стенах и полосами на полу и мигают при движении камеры. Поэтому
  стохастики в отражении нет вообще: ни `k/4`, ни мерцания, ни нужды ждать накопления.
- **Вес отражения — `f0` материала, а не Френель выбранного полувектора.** У зеркального
  луча полувектора нет, а свой Френель считает `AmbientSpecular`. Френель `F(V·H)` на
  широком лепестке почти всегда близок к единице: он добавлял скользящий блик на каждой
  поверхности (картинка вымывалась) и модулировал шум отражения углом зрения.
- Стекло (`transmission > 0`, `ior > 1`): диффуз отсутствует, отражение неба добавляется по
  Френелю, остаток проходит по преломлённому лучу. Сторона попадания берётся по
  **геометрической** нормали (`front = dot(hit.normal, direction) < 0`): по ней выбирается
  `eta = 1/ior` при входе и `ior` при выходе. Если определять вход/выход по уже развёрнутой
  нормали, луч «входит» вечно, преломление не считается и TIR не наступает.

## DLSS (NVIDIA NGX)

- **Модель DLSS носит приложение, а не система.** `libnvidia-ngx-dlss.so.<версия>` из `rel/`
  SDK лежит рядом с исполняемым файлом (сборка копирует её целью `nvsdk_ngx_runtime`, см.
  `cmake/DlssSdk.cmake`), а NGX-ядро приходит из драйвера (`libnvidia-ngx.so.1`). Системный
  `nvidia-ngx-updater` для нативных приложений не нужен: он обслуживает Wine/Proton-стор
  `/usr/lib64/nvidia/wine/ngx-builtins`, где лежат только Windows-модели (`nvngx_dlssd.dll`).
  Без сети и root DLSS работает, если модель лежит рядом с бинарником.
- **`SDL_GetBasePath()` возвращает закешированный буфер SDL, а не копию.** Освобождает его
  `SDL_QuitFilesystem` внутри `SDL_Quit`, поэтому `SDL_free` на этом указателе — второе
  освобождение того же чанка. Падает не в момент вызова, а на первом `free` после него:
  glibc печатает `double free or corruption (!prev)` в `~LogHistory` или в самом
  `SDL_QuitFilesystem`, а рядом в памяти оказываются чужие строки (у нас — daslang), и это
  выглядит как порча кучи в скриптах. Каталог исполняемого файла (`ExecutableDirWide`)
  копируй в свой буфер, оригинал не освобождай.
- **Без двух расширений устройства NGX рапортует «DLSS недоступен».** Спрашивать их нужно
  до создания `VkDevice`: `NVSDK_NGX_VULKAN_GetFeatureDeviceExtensionRequirements` по
  документации вызывается без `NVSDK_NGX_VULKAN_Init`. На драйвере 620.x это
  `VK_NVX_binary_import` и `VK_NVX_image_view_handle` — через них NGX импортирует ядра
  модели; `VK_KHR_buffer_device_address` и `VK_KHR_push_descriptor` уже включены как фичи
  ядра 1.2/1.4. `VulkanDevice` включает всё это через `enable_extension_if_present`, иначе
  `RenderFeatures::dlss` остаётся `false` при живом NGX.
- Отказ инициализации и «доступность» — разные ответы. `NVSDK_NGX_VULKAN_GetFeatureRequirements`
  может рапортовать `support=0x0` (драйвер и адаптер годятся) и одновременно
  `SuperSampling.Available = 0` (не хватает расширений или модели) — смотреть надо оба.
- Project ID обязан быть GUID-ом: строка без дефисов даёт `FAIL_InvalidParameter`
  (0xBAD00005) на `NVSDK_NGX_VULKAN_Init_with_ProjectID`.
- `eastl::string::sprintf` в этой сборке не линкуется (EAStdC не подключён) — причину
  собирай `snprintf`-ом в стековый буфер.
- **Векторы движения — `prev - cur` в NDC, пару флагов NGX не перепутай.** Шейдер пишет
  `(prevClip.xy/prevClip.w - curClip.xy/curClip.w)` в `SceneMotion` (`R16G16_SFLOAT`,
  второй цветовой таргет `OpaquePass`), а масштаб живёт в C++: `InMVScaleX/Y = 0.5 *
  размер_рендера`, потому что NDC в пиксели переводит именно он. Проекция Vulkan смотрит
  вниз по Y так же, как пиксельные координаты, поэтому знак по Y не инвертируется (в D3D
  инвертируется — не копируй оттуда формулу слепо). `NVSDK_NGX_DLSS_Feature_Flags_MVLowRes`
  обязателен: векторы нарисованы в разрешении рендера; `MVJittered` наоборот НЕ ставится,
  потому что они считаются по проекции без сдвига, и NGX снимает сдвиг сам.
- **Второй цветовой таргет — это MRT: динамическое состояние задаётся на все таргеты.**
  `RasterState.color_attachments` (`OpaquePass` и `SkyPass` ставят 2) размножает бленд,
  маску записи и color write enable на все активные таргеты. С `attachmentCount = 1` состояние
  второго таргета остаётся неопределённым, и валидация ругается
  `VUID-vkCmdDraw-firstAttachment-07476`/`07478` и `attachmentCount-07750`.
- **Субпиксельный сдвиг входит в проекцию со знаком минус.** У `perspective_rh_0_to_1`
  `m[2].w == -1`, то есть `clip.w == -z`: прибавление `2*пиксель/размер` к `m[2]` смещает
  отсчёт на `-пиксель`, а NGX сообщают `+пиксель` и он вычитает этот сдвиг сам. С плюсом
  история уезжает на пиксель, и картинка выходит такой же мыльной, как билинейка (замер по
  PPM: переход края 4–5 px с немонотонностью `118→116→202→208`, против 2–3 px
  монотонного с минусом). Тот же сдвиг обязан получить и `SkyPass`: направление луча в
  `Sky.slang` берётся из `projInverse`, и на неjitter-ой проекции фон оказывается в
  полупикселе от геометрии — NGX этого не прощает, мылит горизонт. Поэтому матрица со
  сдвигом считается один раз в `OpaquePass::Collect` и едет дальше в `CameraMotion`
  (`jittered_proj`); небо берёт из неё `proj`/`projInverse`, а векторы движения — из
  неjitter-ых `view_proj`/`prev_view_proj`.
- **Смотреть картинку — только через `tools/bench.sh --shot out.ppm`.** Это выгрузка
  последнего кадра замера без кодировщика (`--video` пишет mpeg4 crf20 4:2:0 там, где нет
  libx264: он сглаживает ровно те края, про которые вопрос). PPM открывается GIMP-ом, а в
  PNG переводится без потерь: `ffmpeg -i out.ppm out.png`.
- **Снимок — нативный и без апскейла, иначе он отвечает не на тот вопрос.** `--shot` сам
  снимает `TRY_UPSCALER` (переменная окружения могла остаться от другого прогона) и включает
  `--offscreen`; явный `--upscaler` рядом с `--shot` возвращает апскейл. Для сравнимого
  кадра нужны ещё `--frames N` и `--camera fixed`: «последний кадр» двух real-time прогонов
  — разные кадры сцены, и разница картинки тогда про сцену, а не про рендер. Размер замера и
  снимка — `1920x1080`. Растрированный 1080p-снимок чёткий (край куба 2–3 px, середина
  гладкая); мыло приходит от `--video` и от апскейла, а не от выгрузки.
- **A/B двух прогонов сравнимы только в фиксированном режиме.** Кадр замера — последний
  отрисованный, а в реальном времени два прогона проходят разное число кадров, поэтому
  отличаются и сцена, и куча тел. `--frames N --warmup M` делает кадр функцией номера шага:
  прогоны с одинаковыми флагами останавливаются на одном и том же кадре, и разница картинки
  — это разница рендера, а не сцены. `--camera fixed` убирает ещё и путь камеры, но для
  A/B он не обязателен.
- **Поза для векторов — `PrevRenderTransform`, а не `PrevWorldTransform`.** Интерполяция
  двигает `WorldTransform` к логической позе каждый кадр, поэтому «прошлый `WorldTransform`»
  — это логический шаг назад, а не кадр назад; векторы по нему дают дрожание. То же для
  скелета: `Skinning::BuildPalettes` собирает вторую палитру, и `g_prev_palette` адресуется
  той же таблицей смещений, что и текущая.
- **Небо пишет свои векторы, иначе оно «залипает» на повороте камеры.** Направление в
  бесконечность (гомогенный `w = 0`) через прошлую проекцию даёт чисто вращательную
  скорость — этого достаточно, потому что небо на бесконечности и не двигается от
  трансляции. `SkyPass` пишет в `SceneMotion` с `LOAD_OP_LOAD`, поверх очищенного нулями
  таргета непрозрачного прохода.
- **Сдвиг кадра считается в `OpaquePass` и публикуется тегом `CameraMotion`.** Он же
  кладёт его в `proj[2]` (row-vector: `m[2].x`/`m[2].y` — член, который делится на `w`),
  а не в отдельные поля, поэтому вершинный шейдер о джиттере не знает и `getClipPosition`
  не меняется. Номер кадра для Холтона — свой счётчик: `ctx.frame_index` это слот кадра в
  полёте и повторяется каждые `kMaxFramesInFlight` кадров.
- **`UpscalePass` всегда временной, а оверлеи рисуются после него.** Каждый scope, где стоит
  проход, обязан оставлять векторы движения; в редакторе это `OpaquePass` и `SkyPass`. Сетка,
  гизмо, отладочные линии и трассировщик векторов не пишут, поэтому переехали в
  `ForwardColor` — после апскейла, в целевом разрешении. Так выбор DLSS в меню View виден
  прямо в Scene View (а не только в Game View), а оверлеи остаются резкими. Вьюпорт
  редактора при этом рендерится в `RenderExtent`, как игровой кадр: правило «редактор 1:1»
  отменено вместе с `UpscalePass(temporal)`.
- **У каждого временного scope своя фича NGX.** История кадров живёт внутри фичи, поэтому
  Scene View и Game View редактора зовут `Dlss::Evaluate` с разными слотами (вьюпорт — 1,
  Game View и игровые приложения — 0). С одной общей фичей две живые картинки пересоздавали
  бы её и сбрасывали историю каждый кадр. Слот задаётся в `AddNode<UpscalePass>`, а не
  выводится из `RenderSettings`: он свойство scope, как и разрешение рендера.
- **DLAA — то же семейство без апскейла.** `UpscaleQuality::Dlaa` даёт `RenderExtent == target`
  и `NVSDK_NGX_PerfQuality_Value_DLAA`; пресет для него лежит под своим ключом
  `DLSS.Hint.Render.Preset.DLAA`, а не под Quality. Фича создаётся с `InWidth == InTargetWidth`,
  джиттер и векторы движения остаются прежними. Это единственный режим DLSS, который не
  мягче натива, и ответ на «DLSS мыльный»: мыльным его делает растяжение 1.5x, а не модель.
- **Mip bias материалов компенсирует мелкий таргет.** `log2(рендер / цель)` уходит в
  `FragmentData.mipBias` (хвост блока, размер не меняется) и в `SampleBias` шейдера
  материала: без него аппаратные производные в меньшем таргете выбирают более грубый мип, и
  апскейлер получает уже потерянную деталь.
- **Пресет модели решает и цену, и вид.** В SDK 310.9.16 (DLSS 4.5, самый свежий тег на
  конец 2026) есть E (свёрточная, deprecated), J, K, L и M. NGX по умолчанию отдаёт Quality,
  Balanced и DLAA пресет K, Performance — M, Ultra Performance — L. `Default` в настройках
  означает именно этот выбор драйвера, и NVIDIA App может переопределить его поверх
  приложения, поэтому наш `Default` — единственный вариант, который не стареет вместе с
  закреплённым пресетом.
  Замер на RTX 3050 Laptop, 1920x1080 из 1280x720, одна и та же сцена: `K` — 2.9 ms на
  проход, `J` — 2.9 ms, `E` — 1.4 ms, `M` — **9.2 ms** (вторая генерация трансформера
  считает впятеро больше, а у Ampere нет FP8). Пресет лежит в `RenderSettings::upscale_preset`,
  едет в `Dlss::Frame` и пересоздаёт фичу вместе с качеством; имя модели пишется в журнал
  строкой `DLSS: WxH -> WxH, preset ...`. Поэтому «DLSS медленнее натива» — это сначала
  вопрос к пресету, а не к включению.
- **K оставляет сетку на почти белых поверхностях, J и M — нет.** Воспроизводится на PPM
  при неподвижной камере: ровное место яркостью 233/255 после K темнеет на ~5 кодов и
  получает решётку с периодом 4 пикселя (FFT по области: доминирующий пик 4.0, `roi_std`
  1.58 против 0.58 у натива), при 182/255 — байт в байт натив (181.95 у обоих). То есть это
  не джиттер и не векторы, а поведение модели у верхней границы диапазона: сцена, у которой
  есть выбеленные области (наш бенчмарк при экспозиции 1.0), показывает «шум и микро
  полосы», нормально экспонированная — нет. `J` (та же цена), `M` и `E` сетки не дают.
  Симптом лечится экспозицией/пресетом, а не правкой интеграции; в меню View оба пресета
  названы, чтобы это можно было проверить на живой сцене.
- **Цена.** На RTX 3050 Laptop при выходе 1920x1080 свёрточная модель стоит ~1.4 ms, а
  непрозрачный проход в этом кадре — ~1.3 ms на 1280x720 против ~2.0 ms на нативном 1080p:
  на этом GPU DLSS едва отбивает свою цену, потому что сцена почти не нагружает
  fill rate (356 draw call, 260k треугольников, ни одной текстуры — кадр упирается в
  вершины, а их апскейл не уменьшает). Судить по тяжёлой сцене, а не по этой.
- **Дрожание картинки в нативном режиме — это её же сдвиг.** Субпиксельная сетка нужна
  только тому, кто складывает кадры в историю; без истории она видна как тряска на пиксель
  (и это ровно то, что видно на `--camera fixed`). Поэтому сцена сдвигается лишь при
  живом `TemporalUpscaleActive(engine)` (он же означает, что оба scope видят апскейлер), а
  `Upscaler::Off` и билинейка получают нулевой сдвиг и стоят байт-в-байт: две выгрузки подряд 비교мы через
  `cmp`.

## TAA (нативное сглаживание до тонмаппинга)

- **`TaaPass` стоит между `SkyPass` и `TonemapPass`**, в обоих scope. Он читает
  `SceneColor` (HDR), `SceneDepth` и `SceneMotion`, пишет `TaaColor`; `TonemapPass` читает
  `TaaColor`, когда TAA включён, и `SceneColor`, когда нет. Порядок `AddNode` — контракт:
  `TaaPass::Collect` кладёт в CPU-борду флаг `TaaResolved`, его читает тонмаппинг.
- **TAA доступен, но дефолт — `Off`.** На живой сцене с падающими телами история
  движущихся объектов даёт заметное дрожание краёв; на 585 fps бенчмарка фаза джиттера
  ещё и алиасит о 60-герцовый монитор (`TRY_PRESENT_MODE=fifo` не помог). `TaaPass` всегда
  в графе, но при выключенном режиме не объявляет ни одного ресурса и ничего не пишет;
  `TonemapPass` берёт `SceneColor`, и off-путь не платит. Смена режима и переход шейдера
  «не готов → готов» инвалидируют граф из `Collect`: без этого `Setup` остался бы старым до
  ресайза, а `TaaColor` — то есть граф просил бы несуществующий тег.
- **История — своя, не транзиент графа.** Две пары ping-pong: `RGBA16F` цвет и `R32F`
  линейная глубина. Render идёт в одну пару, затем `vkCmdCopyImage2` в `TaaColor`; вторая
  пара — прошлый кадр. Транзиент графа умирает на каждой пересборке, поэтому история в нём
  невозможна. Ресайз отдаёт старую пару `DeferredGpuDelete::RetireTexture` — картинки, как
  и буферы материалов, освобождаются после fence'а слота.
- **Джиттер уже был для DLSS.** `TemporalUpscaleActive` возвращает true и для TAA, поэтому
  `OpaquePass` сдвигает проекцию тем же Холтоном. Новое поле — `CameraMotion::prev_jitter_*`:
  история прошлого кадра лежит в его джиттер-пространстве, и правильный fetch —
  `uv_history = uv + motion * 0.5 + (prev_jitter - jitter) / size`. Без этой поправки
  неподвижная камера «мылится» на каждом шаге Холтона, хотя ничего не двигалось. Знак —
  именно `prev - jitter`: обратный удваивает ошибку. На статичной сцене бенчмарка
  (1280x720, llvmpipe) временной std на 0.5% самых контрастных пикселей: 3.0 кода у
  правильного знака против 4.3 у обратного. Векторы движения остаются неjitter-ыми: их
  считает шейдер по `viewProj`/`prevViewProj`.
- **Нефинитный motion vector отбраковывает историю на всей поверхности.** Большая
  плоскость (пол бенчмарка, 120x120 м) уходит вершинами за камеру; после клиппинга
  интерполированные clip-координаты фрагмента могут стать нефинитными, и
  `screenMotion` отдаёт NaN/Inf. TAA проверяет `historyUv` на границы, видит NaN и
  отвергает историю **на каждом пикселе пола** — пол перестаёт накапливаться и дрожит
  от джиттера, хотя сцена статична. Поэтому `screenMotion` в `engine/common.slang`
  возвращает `float2(0,0)`, если `w` близок к нулю или любая компонента clip нефинитна.
  Это же чинит motion-буфер для DLSS. Диагностика: временная заливка по причине отказа
  (`valid`/bounds/motion/depth) в `Taa.slang` — на полу было 51% кадра с NaN-motion.
- **Resolve идёт до ACES, и это не косметика.** В 8-битной display-referred картинке край
  снега уже обрезан в 255, и сглаживать там нечего. История хранит радиансу, статистика
  окрестности считается в `log2(1+x)` YCoCg (у линейной радиансы нет рабочей шкалы), а
  блендинг — в линейном свете. `TaaColor` — `R16G16B16A16_SFLOAT`, как и `SceneColor`.
- **`UpscalePass` не должен уходить в NGX при `Upscaler::Taa`.** `TemporalUpscaleActive`
  отвечает и за TAA, поэтому одной этой функции мало: в `UpscalePass::Collect` обязательна
  проверка `settings->upscaler == Upscaler::Dlss`. Иначе TAA молча создаёт DLAA-фичу NGX и
  платит за неё 3 ms. При TAA `UpscalePass` делает обычный 1:1 blit `DisplayColor`.
- **Отсечение истории:** 3x3 variance clipping в YCoCg, сравнение линейной глубины с
  допуском 5%, отказ при длине вектора больше 0.1 UV (кат/телепорт) и сброс на смене режима
  или размера. Линейная глубина восстанавливается как `m32 / (ndc + m22)` из
  `CameraMotion::jittered_proj` — там же, где джиттер, поэтому отдельного near/far нет.
- **Цена** на RTX 3050 Laptop, 1920x1080, offscreen: TAA-проход 0.378 ms при 0.052 ms у
  blit и 3.16 ms у DLSS DLAA. Кадр 3.24 ms против 2.82 ms без сглаживания. Историю в
  `RGBA8` (LDR-вариант до тонмаппинга) пробовали: 0.309 ms, но она теряет пересветы и
  поэтому не путь.

## HDR, тонмаппинг и экспозиция

- **Сцена живёт в `R16G16B16A16_SFLOAT`, дисплей — в 8 битах.** `OpaquePass` создаёт
  `SceneColor` полу-float-ом в обоих scope-ах, а `TonemapPass` снимает её отсюда и пишет
  тег `DisplayColor` (`R8G8B8A8_UNORM`, разрешение рендера) — экспозиция, кривая ACES и
  точный sRGB-энкод. Без HDR всё, что ярче 1.0, обрезалось **до** апскейлера: на кадре
  бенчмарка это было 23.6% пикселей в 255, то есть четверть кадра без деталей.
- **Апскейлер читает `DisplayColor`, а не сцену.** DLSS обучен на display-referred
  картинке; линейная радианса с пересветами — не его вход. Поэтому порядок жёсткий:
  `SceneColor` (HDR) -> `TonemapPass` -> `UpscalePass` -> UI.
- **Оверлеи пишут `ForwardColor` после апскейла.** Сетка, гизмо, отладочные линии и
  трассированный предпросмотр регистрируются после `UpscalePass` и рисуют авторские цвета
  прямо в готовый кадр целевого разрешения: кривая к ним не применяется, и цвета остаются
  теми, что были. Сетке для окклюзии нужна глубина сцены — она читает `SceneDepth` как
  текстуру, потому что depth-аттачмент не подходит: глубина нарисована в разрешении
  рендера, а сетка живёт в целевом. `PickingPass` объявляет глубину read-only: пока он
  числился её писателем, сетка получала зависимость от picking и рисовалась поверх гизмо и
  отладочных линий. Трассированный предпросмотр остаётся без тонмаппинга (режим просмотра,
  не путь кадра) и перерисовывает уже собранный кадр целиком.
- **Экспозиция — свойство сцены, а не камеры.** Компонент `SceneSettings` (одна сущность на
  сцену, первая побеждает) авторский; `Render.das::get_scene_settings` отдаёт его в C++
  зеркалом `SceneSettingsData`, а приложение (`EditorRender`, `GameRender`,
  `OffscreenRender`) копирует число в `RenderSettings::exposure` каждый кадр. Сам
  тонмаппинг читает только поле настроек — один читатель, иначе он брал бы то одно, то
  другое. Сцена без компонента рендерится с 1.0. Бенчмарк задаёт число флагом `--exposure`
  (переменная `TRY_BENCH_EXPOSURE`), но доезжает оно **только через компонент**:
  `BenchWorld::BuildSettings` создаёт сущность `SceneSettings`, иначе `GetSceneSettings`
  каждый кадр возвращал бы 1.0 и затирал значение из окружения.
- **Полноэкранный проход обязан брать экран так же, как `Sky.slang`.** Ось Y клипа в этом
  движке смотрит **вниз** (проекция `perspective_rh_0_to_1` даёт `clip.w == -z`, а небо
  строит луч из `ndc = position.xy / screenSize * 2 - 1` без переворота), поэтому
  `corner * 2 - 1` — это прямая картинка, а привычный `1 - corner.y * 2` переворачивает кадр
  целиком. Ошибка видна не сразу: ray-trace пишет в `DisplayColor` мимо тонмаппинга, и в нём
  кадр выглядит правильным, пока остальной вид перевёрнут. Проверка — позиция горизонта:
  у прямого кадра она совпадает со старой LDR-картинкой (y = 500 на 1920x1080), у
  перевёрнутого равна `высота - y`.
- **ACES на серой сцене выглядит плоско, и это не баг.** Кривая рассчитана на scene-referred
  кадр со средним серым около 0.18, а у сцены бенчмарка радианса почти вся около 1:
  при экспозиции 1.0 кадр уходит на плечо, при 0.4 — в середину, и в обоих случаях теряет
  контраст (замер: p10..p90 = 113..199 при 0.4 против 77..255 до HDR). Судить о цвете
  нужно на текстурной сцене и с авторской экспозицией, а не на этом бассейне.
