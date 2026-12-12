#pragma once

#ifndef VK_NO_PROTOTYPES
#define VK_NO_PROTOTYPES
#endif

#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <volk.h>

#include "engine/graphics/RenderSettings.hpp"

namespace tryengine::graphics {

class VulkanDevice;

//! Расширения, которые NGX просит включить для Super Resolution, раздельно по инстансу и
//! устройству. Спрашивать нужно **до** их создания: после расширение уже не добавить, а без
//! него NGX может инициализироваться, но сообщить `SuperSampling.Available = 0`.
struct DlssExtensions {
    eastl::vector<eastl::string> instance;
    eastl::vector<eastl::string> device;
};

//! Спрашивает у NGX его требования. Не требует `NVSDK_NGX_VULKAN_Init` и работает до
//! создания `VkDevice` — это документированный порядок, а не догадка.
[[nodiscard]] DlssExtensions QueryDlssExtensions(VkInstance instance, VkPhysicalDevice physical_device);

//! DLSS Super Resolution через NVIDIA NGX (NVSDK_NGX).
//!
//! Одна сессия на устройство: `Dlss` поднимает NGX при старте приложения, спрашивает у
//! драйвера, умеет ли эта карта апскейлить, и держит ответ. Решение «включён ли апскейл» —
//! это `RenderSettings`, а не здесь: тут только «умеет ли железо».
//!
//! Фич внутри сессии столько, сколько временных картинок в процессе (в редакторе — Scene
//! View и Game View): история кадров живёт в фиче, и общая на два вида пересоздавалась бы
//! каждый кадр. Номер фичи выбирает вызывающий (`Evaluate`), а не сам класс.
//!
//! NGX не потокобезопасен и грузит модель из `libnvidia-ngx-dlss.so.*` рядом с бинарником;
//! стаб-библиотека (`libnvsdk_ngx.a`) только объявляет API, а работает настоящий код из
//! драйвера. Если движок собран без SDK (`TRY_DLSS=OFF`), объект живёт и честно отвечает
//! «нет».
class Dlss {
public:
    explicit Dlss(VulkanDevice& device);
    ~Dlss();

    Dlss(const Dlss&) = delete;
    Dlss& operator=(const Dlss&) = delete;
    Dlss(Dlss&&) = delete;
    Dlss& operator=(Dlss&&) = delete;

    //! Всё, что NGX читает и пишет за один кадр. Размеры и форматы — уже фактические: фича
    //! пересоздаётся, когда они меняются, потому что NGX запоминает размеры при создании.
    struct Frame {
        VkImage color_image = VK_NULL_HANDLE;  //!< сцена, в разрешении рендера
        VkImageView color_view = VK_NULL_HANDLE;
        VkFormat color_format = VK_FORMAT_UNDEFINED;
        VkImage depth_image = VK_NULL_HANDLE;  //!< глубина сцены, тот же размер
        VkImageView depth_view = VK_NULL_HANDLE;
        VkFormat depth_format = VK_FORMAT_UNDEFINED;
        VkImage motion_image = VK_NULL_HANDLE;  //!< векторы движения, тот же размер
        VkImageView motion_view = VK_NULL_HANDLE;
        VkFormat motion_format = VK_FORMAT_UNDEFINED;
        VkImage output_image = VK_NULL_HANDLE;  //!< целевое разрешение
        VkImageView output_view = VK_NULL_HANDLE;
        VkExtent2D render{};
        VkExtent2D target{};
        //! Субпиксельный сдвиг кадра в пикселях рендера; NGX снимает его с векторов движения.
        float jitter_x = 0.0f;
        float jitter_y = 0.0f;
        UpscaleQuality quality = UpscaleQuality::Quality;
        UpscalePreset preset = UpscalePreset::Default;
    };

    //! true, если NGX инициализировался и драйвер сообщил о поддержке Super Sampling.
    [[nodiscard]] bool Available() const {
        return available_;
    }

    //! Причина отказа — для журнала и подсказки в меню: молча несуществующий пункт хуже,
    //! чем пункт, который объясняет, чего не хватает.
    [[nodiscard]] const eastl::string& UnavailableReason() const {
        return reason_;
    }

    //! Записывает в `cmd` один вызов NGX и возвращает false, когда апскейла не будет:
    //! недоступен, фича не создалась или NGX отказал. Вызывающий обязан иметь запасной путь —
    //! это не ошибка, а ответ.
    //!
    //! `slot` — владелец фичи. У каждого временного scope своя: NGX держит историю кадров
    //! внутри фичи, поэтому две живые картинки (Scene View и Game View редактора) в одной
    //! фиче пересоздавали бы её и сбрасывали историю на каждом кадре.
    bool Evaluate(uint32_t slot, VkCommandBuffer cmd, const Frame& frame);

private:
    //! Одна фича NGX на слот: своя история и запомненные при создании размеры.
    struct Feature {
        void* handle = nullptr;
        VkExtent2D render{};
        VkExtent2D target{};
        UpscaleQuality quality = UpscaleQuality::Quality;
        UpscalePreset preset = UpscalePreset::Default;
        //! Первый вызов после создания фичи обязан сбросить историю: в ней кадр другого размера.
        bool reset = true;
    };

    bool EnsureFeature(uint32_t slot, VkCommandBuffer cmd, const Frame& frame);
    static void ReleaseFeature(Feature& feature);
    void ReleaseFeatures();

    VkDevice device_ = VK_NULL_HANDLE;
    bool available_ = false;
    //! Сессия NGX поднята и её нужно закрыть в деструкторе. Отдельно от `available_`:
    //! инициализация может пройти, а карта окажется неспособной апскейлить — тогда сессию
    //! всё равно надо закрыть.
    bool ngx_initialised_ = false;
    eastl::string reason_;

    //! Параметры возможностей NGX. Один объект на всё: по документации его же заполняет
    //! создание фичи, а второй экземпляр от `GetCapabilityParameters` разошёлся бы с первым.
    void* params_ = nullptr;
    //! Фичи NGX по слотам: `NVSDK_NGX_Handle` Super Resolution, создаётся лениво, на первом
    //! кадре. Вектор, а не одна фича: у каждого временного scope своя история.
    eastl::vector<Feature> features_;
};

}  // namespace tryengine::graphics
