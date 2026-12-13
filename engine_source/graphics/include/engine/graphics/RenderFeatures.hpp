#pragma once

#include <EASTL/string.h>
#include <cstdint>

namespace tryengine::graphics {

class Dlss;
class VulkanDevice;

//! Что железо и драйвер умеют сверх обязательного минимума. Заполняется один раз при
//! создании устройства, до компиляции скриптов, поэтому меню настроек читает готовый ответ
//! и не предлагает то, чего на этой машине нет.
//!
//! Здесь только возможности. Выбор пользователя живёт отдельно, в `RenderSettings`:
//! «поддерживается» и «включено» — разные вопросы, и смешивать их значит потерять
//! сохранённую настройку на машине без фичи и не суметь объяснить, почему пункт серый.
struct RenderFeatures {
    //! Потолок выборки MSAA — пересечение `framebufferColorSampleCounts` и
    //! `framebufferDepthSampleCounts`, по степеням двойки.
    uint32_t max_samples = 1;

    //! VK_KHR_acceleration_structure + VK_KHR_ray_query: the sun's shadow ray and the
    //! editor's tracer can run. Without it the Standard material uses its no-RT variant.
    bool ray_tracing = false;

    //! NVIDIA DLSS Super Resolution: NGX инициализировался и драйвер подтвердил поддержку.
    bool dlss = false;

    //! Почему DLSS недоступен. Пусто, если доступен.
    eastl::string dlss_reason;
};

//! Заполняет реестр и пишет одну строку в журнал: что есть, чего нет и почему.
[[nodiscard]] RenderFeatures ProbeRenderFeatures(VulkanDevice& device, Dlss& dlss);

}  // namespace tryengine::graphics
