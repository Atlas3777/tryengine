#pragma once

#include <cstdint>

namespace tryengine::graphics {

//! Куда приходит картинка сцены: сразу в целевое разрешение или через апскейлер.
//! `Dlss` доступен только там, где `RenderFeatures::dlss` — решение принял драйвер, а не
//! настройка, поэтому меню и предлагает пункт по этому флагу.
enum class Upscaler : uint8_t {
    //! Сцена рисуется сразу в целевое разрешение.
    Off = 0,
    //! Билинейный композит: запасной путь, когда DLSS недоступен. Работает всегда.
    Spatial = 1,
    //! NVIDIA DLSS: тот же композит, но моделью; включается только при `RenderFeatures::dlss`.
    Dlss = 2,
};

//! Качество апскейла: доля пикселей рендера. Значения совпадают с режимами NGX, поэтому
//! рендер-разрешение и `NVSDK_NGX_PerfQualityValue` не могут разъехаться.
enum class UpscaleQuality : uint8_t {
    Quality = 0,
    Balanced = 1,
    Performance = 2,
    UltraPerformance = 3,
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
    }
    return 1.0f;
}

//! Какой пресет модели просит DLSS. Выбор не косметический: с 310.9 NGX по умолчанию
//! отдаёт Quality и Balanced трансформеру (preset K), а он вдвое дороже прежней свёрточной
//! модели (preset E). Замер на RTX 3050 Laptop, 1920x1080 из 1280x720: `Default` — 2.9 мс
//! на кадр, `Convolutional` — 1.4 мс; на стоячей сцене край отличается на полпикселя, а в
//! движении трансформер чище. Имя пресета пишется в журнал при создании фичи.
enum class UpscalePreset : uint8_t {
    //! Что NGX считает лучшим для этого режима качества. Меняется драйвером, поэтому
    //! замер, сделанный сегодня, может завтра относиться к другой модели.
    Default = 0,
    //! Preset K: лучшая картинка, самая дорогая модель.
    Transformer = 1,
    //! Preset E: прежняя модель, вдвое дешевле. NVIDIA пометила её deprecated, и в
    //! какой-то версии она исчезнет — тогда NGX вернётся к своему умолчанию.
    Convolutional = 2,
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

    //! Как сцена попадает в целевое разрешение. `Off` — без апскейла, рендер равен целевому.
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

    //! Счётчик правок из настроек. Граф собирается под разрешение рендера, поэтому смена
    //! режима или качества требует пересборки — приложение сравнивает счётчик с прошлым
    //! кадром и сбрасывает граф ровно один раз.
    uint32_t version = 0;
};

}  // namespace tryengine::graphics
