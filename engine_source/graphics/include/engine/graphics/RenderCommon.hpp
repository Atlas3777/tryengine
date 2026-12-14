#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <daScript/misc/vectypes.h>
#include <daScript/simulate/runtime_matrices.h>

#include "RuntimeTypes.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderSettings.hpp"

namespace tryengine::graphics {

struct CameraData {
    das::float4x4 view;
    das::float4x4 proj;
    das::float3 position;
};

//! Shader and raster state of a fullscreen pass: no depth, no culling, one target, the whole
//! viewport. The passes that fill a target with a triangle share it so their state cannot
//! drift apart (a blend bit left on in one of them is a silently brighter effect).
inline void BindFullscreenShader(VkCommandBuffer cmd, const Shader& shader, VkExtent2D extent) {
    SetViewportScissor(cmd, extent);
    ApplyRasterState(cmd, {.cull_mode = VK_CULL_MODE_NONE, .depth_test = false, .depth_write = false});
    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader.vertex_shader, shader.fragment_shader};
    vkCmdBindShadersEXT(cmd, 2, stages, shaders);
}

//! Compute stage of a dispatch pass. There is no raster state to set: the shader object and
//! the descriptor set are the whole pipeline, and `vkCmdDispatch` follows.
inline void BindComputeShader(VkCommandBuffer cmd, const Shader& shader) {
    VkShaderStageFlagBits stage = VK_SHADER_STAGE_COMPUTE_BIT;
    VkShaderEXT object = shader.compute_shader;
    vkCmdBindShadersEXT(cmd, 1, &stage, &object);
}

//! Разрешение рендера сцены: целевое, ужатое по режиму апскейла. Обе стороны чётные —
//! NGX и тайловые проходы требуют чётных размеров, — иначе ровно те же, что ждёт проекция.
//! `Dlaa` не апскейл, а сглаживание: рендер и цель совпадают, иначе модель тянула бы кадр.
//! `Taa` — тоже сглаживание, причём без модели: рендер совпадает с целью всегда.
[[nodiscard]] inline VkExtent2D RenderExtent(VkExtent2D target, const RenderSettings& settings) {
    if (settings.upscaler == Upscaler::Off || settings.upscaler == Upscaler::Taa ||
        settings.upscale_quality == UpscaleQuality::Dlaa || target.width == 0 || target.height == 0)
        return target;
    const auto even = [](const float value, const uint32_t limit) {
        const auto rounded = static_cast<uint32_t>(std::lround(value));
        return std::min(std::max(2u, rounded) & ~1u, limit);
    };
    const float scale = UpscaleRenderScale(settings.upscale_quality);
    return VkExtent2D{.width = even(static_cast<float>(target.width) * scale, target.width),
                      .height = even(static_cast<float>(target.height) * scale, target.height)};
}

struct alignas(16) CameraGPU {
    das::float4x4 view;
    //! Проекция кадра с субпиксельным сдвигом: по ней рисуется геометрия.
    das::float4x4 proj;
    //! Та же проекция без сдвига и её версия из прошлого кадра: из этой пары считаются
    //! векторы движения, поэтому сдвиг кадра не попадает в них (NGX снимает его сам).
    das::float4x4 view_proj;
    das::float4x4 prev_view_proj;
};

//! Зеркало `SceneSettingsC` в Render.das: что сцена говорит о своём виде. Читают тонмаппинг
//! (экспозиция) и проходы сцены (SSAO, каскады теней); компоновка — 24 байта, как у
//! скриптовой структуры.
struct SceneSettingsData {
    float exposure = 1.0f;
    //! Ненулевое значение — сцена хочет SSAO. Слово, а не `bool`: daslang-структура держит
    //! поле в четыре байта, и C++-зеркало обязано совпасть побайтно.
    uint32_t ssao = 1;
    //! Радиус полусферы в метрах и множитель затенения. Это авторские ручки сцены: радиус
    //! решает, достанет ли AO от висящего объекта до пола.
    float ssao_radius = 0.75f;
    float ssao_intensity = 1.0f;
    //! Солнечные тени каскадными картами: слово вместо `bool` по той же причине, что у SSAO,
    //! и дальность в метрах — до какого расстояния от камеры солнце вообще затеняет. Ноль —
    //! основной путь: тень считает луч по TLAS.
    uint32_t csm = 0;
    float shadow_distance = 80.0f;
    //! Сияние: включено ли, множитель и порог в единицах экспонированной радиансы. Порог
    //! решает, что вообще светится, поэтому он ручка сцены, а не отладки: снег и лёд светятся
    //! при одном значении, а белая стена при том же — уже нет.
    uint32_t bloom = 1;
    float bloom_intensity = 0.10f;
    float bloom_threshold = 1.2f;
    //! Пост-эффекты кадра: послеобраз, линзовые блики и световые столбы. Ноль выключает
    //! эффект, не меняя форму графа. Послеобраз по умолчанию выключен: включённый, он
    //! оставляет шлейф за движущимися объектами и близкой к камере геометрией.
    float afterimage = 0.0f;
    float lens_flare = 1.0f;
    float volumetric_light = 1.0f;
};

static_assert(sizeof(SceneSettingsData) == 48, "SceneSettingsData must match SceneSettingsC in Render.das");
static_assert(offsetof(SceneSettingsData, csm) == 16);
static_assert(offsetof(SceneSettingsData, shadow_distance) == 20);
static_assert(offsetof(SceneSettingsData, bloom) == 24);
static_assert(offsetof(SceneSettingsData, bloom_threshold) == 32);

//! Камера кадра в форме, нужной апскейлеру. Публикует её `OpaquePass::Collect` — он один
//! знает, с каким сдвигом нарисована сцена, — а читают `SkyPass` (векторы движения неба) и
//! `UpscalePass` (сдвиг, который надо вернуть NGX). Второй владелец истории камеры рано или
//! поздно разошёлся бы с первым на кадр, поэтому она одна.
struct CameraMotion {
    das::float4x4 view_proj;
    das::float4x4 prev_view_proj;
    //! Проекция со сдвигом этого кадра: по ней рисуется и сцена, и небо. Небо считает
    //! направление луча из обратной матрицы, поэтому ему нужен ровно тот же сдвиг — иначе
    //! фон окажется на полпикселя в стороне от геометрии, а NGX уверен, что сдвинут весь кадр.
    das::float4x4 jittered_proj;
    float jitter_x = 0.0f;  //!< в пикселях рендера, диапазон (-0.5, 0.5)
    float jitter_y = 0.0f;
    //! Сдвиг прошлого кадра. TAA перепроецирует историю из джиттер-пространства прошлого
    //! кадра в текущее: `uv_history = uv + motion * 0.5 + (prev_jitter - jitter) / size`.
    //! DLSS эту поправку делает сам из переданного сдвига и эти поля не читает.
    float prev_jitter_x = 0.0f;
    float prev_jitter_y = 0.0f;
};

//! Субпиксельный сдвиг кадра по последовательности Холтона (2,3). Разные основания по осям
//! дают равномерное покрытие пикселя за период, а не диагональную линию. Возвращает сдвиг в
//! пикселях рендера — его же получает NGX, и его же надо внести в проекцию.
[[nodiscard]] inline das::float2 HaltonJitter(uint32_t frame) {
    const auto radical_inverse = [](uint32_t index, uint32_t base) {
        float result = 0.0f;
        float weight = 1.0f;
        while (index > 0) {
            weight /= static_cast<float>(base);
            result += weight * static_cast<float>(index % base);
            index /= base;
        }
        return result;
    };
    // Период 32 — та длина, на которой Холтон покрывает пиксель равномерно; и DLSS, и TAA
    // истории длиннее не хранят.
    const uint32_t sample = frame % 32 + 1;
    return das::float2(radical_inverse(sample, 2) - 0.5f, radical_inverse(sample, 3) - 0.5f);
}

struct AmbientSettings {
    das::float4 ambient_color{0.05f, 0.05f, 0.08f, 1.0f};
    das::float4 clear_color{0.1f, 0.1f, 0.12f, 1.0f};
};

//! The scene's directional light (the sun). Mirrors [cpp_layout] DirectionalLightC in
//! tryengine/render/Render.das. `direction.xyz` points from the surface toward the light, so
//! it is the shading vector L itself; `direction.w == 0` means the scene has no sun and both
//! the shading and the sky skip it.
struct DirectionalLightGPU {
    das::float4 direction;         // xyz = unit vector toward the light, w = present (1)
    uint32_t color = 0xFFFFFFFFu;  // packed sRGB RGBA8
    float intensity = 0.0f;
    float cast_shadows = 0.0f;  // 1 = ray-query shadows
};

// Slang lays a BDA struct out naturally: no 16-byte rounding after the last float, so a
// positional `alignas(16)` here would shift the stride and every field would be misread.
static_assert(sizeof(DirectionalLightGPU) == 28, "DirectionalLightGPU must match DirectionalLight");
static_assert(offsetof(DirectionalLightGPU, color) == 16, "DirectionalLight.color offset");
static_assert(offsetof(DirectionalLightGPU, cast_shadows) == 24, "DirectionalLight.castShadows offset");

struct GlobalLight {
    das::float4 ambient_color;
    das::float4 view_pos;
};

//! Cascades of the sun's shadow map. The shader keeps the same number as a compile-time array
//! size, so the block never resizes at runtime; `count` is how many of the slots this frame
//! filled, and zero means "no cascaded shadows" (the shader then falls back to the ray query).
inline constexpr uint32_t kMaxShadowCascades = 4;

//! One cascade, mirrored by `ShadowCascade` in engine/opaque.slang.
//!
//! `view_proj` is a world-to-clip transform of a light-space orthographic camera whose depth
//! runs 0..1 from the near plane facing the sun to the far one; the shader divides nothing,
//! because an orthographic w is always 1.
//!
//! `params.x` is the world size of one shadow texel, `params.y` the world depth the whole 0..1
//! range covers (the shader divides its bias by it), and `params.zw` the camera distances this
//! cascade covers, in meters.
struct alignas(16) ShadowCascadeGPU {
    das::float4x4 view_proj;
    das::float4 params;
};

static_assert(sizeof(ShadowCascadeGPU) == 80, "ShadowCascadeGPU must match ShadowCascade in engine/opaque.slang");

//! The frame's cascaded shadow block, appended to `FragmentData` at offset 112. `map_width`
//! and `map_height` are the resolution of a single cascade, in texels.
struct alignas(16) ShadowDataGPU {
    ShadowCascadeGPU cascades[kMaxShadowCascades];
    uint32_t count = 0;
    uint32_t map_width = 0;
    uint32_t map_height = 0;
    uint32_t _pad = 0;
};

static_assert(sizeof(ShadowDataGPU) == 336, "ShadowDataGPU must match ShadowData in engine/opaque.slang");

}  // namespace tryengine::graphics
