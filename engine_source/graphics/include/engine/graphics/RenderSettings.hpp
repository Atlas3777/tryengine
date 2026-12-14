#pragma once

#include <cstdint>

namespace tryengine::graphics {

//! Mirror of `SkyC` in `tryengine/render/Render.das`: the scene's atmosphere, weather, night
//! sky and aurora. Plain floats in the script's order — the struct travels as a BDA pointer
//! into three shaders (sky, standard material, ray tracer), and Slang lays floats out in the
//! same order, so the fields are read as they are written.
//!
//! The authoring values live in the `Sky` component, the script fills this block from it once
//! per frame (`GetSkySettings`), and the apps copy it into `RenderSettings::sky` exactly like
//! `SceneSettings`. `time` is the only runtime field: seconds of the root clock, which the
//! aurora reads to move.
struct SkySettings {
    float rayleigh = 1.6f;
    float mie = 0.5f;
    float mie_anisotropy = 0.76f;
    float overcast = 0.0f;
    float haze = 0.0f;
    float stars = 1.0f;
    float moon = 1.0f;
    float moon_phase = 0.5f;
    float aurora = 0.0f;
    float aurora_speed = 0.5f;
    float aurora_height = 180.0f;
    float aurora_scale = 1.0f;
    float clouds = 0.55f;
    float cloud_speed = 0.25f;
    float halo = 0.85f;
    float time = 0.0f;
};

static_assert(sizeof(SkySettings) == 64, "SkySettings must match SkyC in tryengine/render/Render.das");

//! Куда приходит картинка сцены: сразу в целевое разрешение или через апскейлер.
//! `Dlss` доступен только там, где `RenderFeatures::dlss` — решение принял драйвер, а не
//! настройка, поэтому меню и предлагает пункт по этому флагу. `Taa` — не апскейл, а
//! сглаживание: сцена рисуется в целевое разрешение, а история только убирает ступеньки.
enum class Upscaler : uint8_t {
    //! Сцена рисуется сразу в целевое разрешение.
    Off = 0,
    //! Билинейный композит: запасной путь, когда DLSS недоступен. Работает всегда.
    Spatial = 1,
    //! NVIDIA DLSS: тот же композит, но моделью; включается только при `RenderFeatures::dlss`.
    Dlss = 2,
    //! Темпоральный AA в нативном разрешении: сцена уже джиттерится и оставляет векторы
    //! движения для DLSS, поэтому истории нужны те же данные, а не модель. Апскейла нет:
    //! `RenderExtent` равен цели, так что это антиалиасинг, а не дешёвый DLSS.
    Taa = 3,
};

//! Качество апскейла: доля пикселей рендера. Значения совпадают с режимами NGX, поэтому
//! рендер-разрешение и `NVSDK_NGX_PerfQualityValue` не могут разъехаться. На `Taa` не
//! действует: у нативного сглаживания нет доли рендера.
enum class UpscaleQuality : uint8_t {
    Quality = 0,
    Balanced = 1,
    Performance = 2,
    UltraPerformance = 3,
    //! DLAA: рендер в целевом разрешении, то есть без апскейла вообще. Модель только
    //! сглаживает кадр историей, поэтому это единственный режим DLSS, который не теряет
    //! чёткость на растяжении: 1280x720 -> 1920x1080 всегда мягче натива, 1920x1080 -> 1920x1080
    //! нет. Дороже всех остальных режимов при том же разрешении кадра, и это ответ на
    //! «DLSS мыльный»: мыльным его делает апскейл, а не модель.
    Dlaa = 4,
};

//! Доля пикселей рендера от целевого разрешения по режиму качества.
[[nodiscard]] constexpr float UpscaleRenderScale(UpscaleQuality quality) {
    switch (quality) {
        case UpscaleQuality::Quality:
            return 1.0f / 1.5f;
        case UpscaleQuality::Balanced:
            return 1.0f / 1.7f;
        case UpscaleQuality::Performance:
            return 1.0f / 2.0f;
        case UpscaleQuality::UltraPerformance:
            return 1.0f / 3.0f;
        case UpscaleQuality::Dlaa:
            return 1.0f;
    }
    return 1.0f;
}

//! Какую модель просит DLSS. Выбор не косметический: цена кадра и рисунок артефактов разные,
//! и по коду это не видно, поэтому имя модели пишется в журнал при создании фичи.
//!
//! Замер на RTX 3050 Laptop, 1920x1080 из 1280x720: `TransformerK` — 2.9 мс на кадр,
//! `Convolutional` — 1.4 мс, `TransformerM` — 9.2 мс (вторая генерация трансформера считает
//! впятеро больше, а у Ampere нет FP8). Картинка: K на ровных почти белых поверхностях
//! (233/255) оставляет сетку с периодом 4 пикселя и делает их на ~2% темнее; J, M и E — нет.
enum class UpscalePreset : uint8_t {
    //! Что NGX считает лучшим для этого режима качества: K для Quality/Balanced/DLAA,
    //! M для Performance, L для Ultra Performance. Меняется драйвером и NVIDIA App,
    //! поэтому замер, сделанный сегодня, может завтра относиться к другой модели.
    Default = 0,
    //! Preset E: прежняя свёрточная модель, вдвое дешевле. NVIDIA пометила её deprecated,
    //! и в какой-то версии она исчезнет — тогда NGX вернётся к своему умолчанию.
    Convolutional = 1,
    //! Preset K: трансформер DLSS 4, рекомендация NGX для Quality.
    TransformerK = 2,
    //! Preset J: тот же трансформер и та же цена, меньше призраков ценой большего мерцания.
    //! В отличие от K не рисует сетку на выбеленных ровных местах ни при 1:1, ни при 1.5x.
    TransformerJ = 3,
    //! Preset M: модель DLSS 4.5, оптимизирована под Performance, но работает и в остальных
    //! режимах. На Ampere втрое дороже K.
    TransformerM = 4,
};

//! Display switches of the renderer that are not a property of any object and are not a
//! per-material effect. They live in one system so a pass reads them from the engine instead
//! of every consumer re-plumbing a flag through the frame.
struct RenderSettings {
    //! Draw opaque geometry as polygon edges instead of filled triangles. Needs the
    //! `fillModeNonSolid` device feature; the editor toggles it from the View menu, and the
    //! lab uses it as the "draw in lines" mode of the primitive zoo.
    bool wireframe = false;

    //! Replace the raster image with a ray-traced preview of the same scene. A full-screen
    //! trace at a low sample count: a viewing mode, not the game path.
    bool ray_trace = false;

    //! Blend the traced preview into a persistent history instead of showing one frame. The
    //! image then refines while the camera stands still, at the cost of a lag while it moves,
    //! so it is off unless asked for: the tracer on its own is the interactive view.
    bool ray_trace_accumulate = false;

    //! Rays per pixel of the traced preview. The pass's only quality knob: the cost is linear
    //! in it, and the image is traced at full resolution whatever it is. Four keeps the preview
    //! interactive; more matters only for noise that four rays leave behind.
    uint32_t ray_trace_samples = 4;

    //! Как сцена попадает в целевое разрешение. По умолчанию TAA: это один resolve на
    //! нативном разрешении, который убирает ступеньки почти бесплатно. `Off` остаётся для
    //! замеров и сравнений, DLSS — осознанный выбор качества на машине, где он окупается.
    Upscaler upscaler = Upscaler::Off;

    //! Качество апскейла: от него считается разрешение рендера.
    UpscaleQuality upscale_quality = UpscaleQuality::Quality;

    //! Модель DLSS. Действует только на путь `Dlss`: у билинейки модели нет.
    UpscalePreset upscale_preset = UpscalePreset::Default;

    //! Экспозиция сцены: множитель линейной радиансы перед кривой тонмаппинга. Авторское
    //! значение живёт в компоненте `SceneSettings` сцены, приложение копирует его сюда каждый
    //! кадр; бенчмарк, у которого компонента нет, задаёт число сам. Один писатель на кадр —
    //! иначе тонмаппинг брал бы то одно, то другое.
    float exposure = 1.0f;

    //! Экранное затенение (SSAO) по prepass-глубине и нормалям. Включается на кадр, граф при
    //! этом не пересобирается: пасс всё равно создаёт таргет и заливает его белым, материал
    //! читает готовую картинку. Выключение — это сравнение с чистым forward-путём, а не
    //! другой порядок проходов. Авторские значения живут в `SceneSettings`, как экспозиция.
    bool ssao = true;
    //! Радиус полусферы SSAO в метрах и множитель затенения: транспорт полей `SceneSettings`.
    float ssao_radius = 0.75f;
    float ssao_intensity = 1.0f;

    //! Солнечные тени каскадными картами теней. По умолчанию выключены: основной путь тени —
    //! луч по TLAS, у которого нет ни четырёх отрисовок очереди, ни своей карты на каждый
    //! каскад. Авторитетное значение живёт в `SceneSettings` сцены, приложение копирует его
    //! сюда каждый кадр, как экспозицию и SSAO. Выключение — не пересборка графа: пасс всё
    //! равно создаёт массив, но ничего в него не рисует и публикует `count == 0`, и материал
    //! уходит на путь луча. Это и позволяет сравнивать `forward+csm` с `forward+rt-shadows`
    //! на одной сборке.
    bool csm = false;
    //! Сколько каскадов фитит пасс, 1..4. Больше каскадов — резче ближние тени и дороже
    //! столько же отрисовок очереди. По умолчанию 3: на 4 у границы дальнего каскада пока
    //! видна область ложной тени (граница каскадов, следующий шаг), а 3 укладывается в
    //! «3–4 каскада» роадмапа и выглядит чисто.
    uint32_t csm_cascades = 3;
    //! Дальность теней в метрах: дальше последнего каскада солнце не затеняет. Это авторская
    //! ручка сцены (поле `shadow_distance`), а не свойство устройства.
    float csm_distance = 80.0f;

    //! Сияние: bright pass и широкий блюр HDR-сцены, который тонмаппинг добавляет до кривой.
    //! Авторские значения живут в `SceneSettings` сцены, приложение копирует их сюда каждый
    //! кадр, как экспозицию и SSAO. Порог задан в экспонированных единицах — это то, что
    //! решает, что вообще светится (снег да, белая стена нет), поэтому он тоже ручка сцены.
    bool bloom = true;
    float bloom_intensity = 0.10f;
    float bloom_threshold = 1.2f;

    //! Пост-эффекты, читаемые `TonemapPass`: след яркого кадра, линзовые блики и световые
    //! столбы. Это тот же транспорт, что у bloom: авторские значения живут в `SceneSettings`.
    //! Послеобраз выключен, пока сцена не попросит его сама.
    float afterimage = 0.0f;
    float lens_flare = 1.0f;
    float volumetric_light = 1.0f;

    //! Атмосфера, погода, звёзды и сияние: транспорт блока `Sky` сцены. Не пересобирает
    //! граф — шейдеры читают его по указателю каждый кадр, поэтому правка любого ползунка
    //! видна сразу, в том числе в ray tracer'е.
    SkySettings sky{};

    //! Счётчик правок из настроек. Граф собирается под разрешение рендера, поэтому смена
    //! режима или качества требует пересборки — приложение сравнивает счётчик с прошлым
    //! кадром и сбрасывает граф ровно один раз.
    uint32_t version = 0;
};

}  // namespace tryengine::graphics
