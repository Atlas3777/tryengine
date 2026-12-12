#pragma once

#include "engine/core/Engine.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/rg/IRenderPass.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

class Dlss;

//! Читает ли сцену этого кадра временной апскейлер. Субпиксельный сдвиг камеры нужен
//! только ему: он один складывает кадры в историю и вычитает сдвиг при перепроецировании.
//! Выключенный и пространственный апскейлер сдвиг не читают, а на экране он виден как
//! дрожание картинки на пиксель. Сцена спрашивает об этом здесь, а не повторяет условие у
//! себя: ответ обязан быть один, иначе сдвиг и история разъедутся.
[[nodiscard]] bool TemporalUpscaleActive(const core::Engine& engine);

//! Композит сцены в целевое разрешение. Сцена рисуется в `RenderSize` (оно меньше целевого,
//! когда включён апскейл) и приходит сюда тегом `SceneColor`; наружу уходит `ForwardColor`
//! в размере вьюпорта, который читают UI, ImGui и blit на swapchain.
//!
//! Два пути и один и тот же набор ресурсов: NVIDIA DLSS (когда карта умеет и настройка
//! выбрана) и билинейный blit как запасной. Билинейка ничего не выдумывает — она не
//! апскейлер, а честный композит, и годится только на то, чтобы кадр был, когда модель
//! недоступна.
class UpscalePass final : public IRenderPass {
public:
    //! `temporal` — в этом scope каждый писатель цвета сцены оставляет векторы движения.
    //! Только такой scope можно отдавать апскейлеру с историей: сетка, гизмо и отладочные
    //! линии редактора векторов не пишут, и DLSS поволок бы их за прошлыми кадрами.
    explicit UpscalePass(bool temporal) : temporal_(temporal) {}

    [[nodiscard]] const char* Name() const override {
        return "Upscale";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    //! Записать в кадр билинейный композит. `dst_layout` называет то состояние, в котором
    //! таргет оказался: NGX пишет в него как в storage image, blit — как в transfer dst.
    void RecordBlit(RGExecuteContext& ctx, VkImage source, VkImage destination, VkImageLayout src_layout,
                    VkImageLayout dst_layout);

    bool temporal_ = false;
    //! Этот кадр отдан NGX. Решено в `Collect`, потому что `Setup` — единственное место, где
    //! форма графа может зависеть от режима, и читать покадровые данные там нельзя.
    bool ngx_ = false;
    Dlss* dlss_ = nullptr;
    //! Режим качества кадра: NGX запоминает его при создании фичи.
    UpscaleQuality quality_ = UpscaleQuality::Quality;
    //! Модель DLSS того же кадра: NGX запоминает и её, поэтому смена пересоздаёт фичу.
    UpscalePreset preset_ = UpscalePreset::Default;

    RGResourceHandle scene_color_;
    RGResourceHandle scene_depth_;
    RGResourceHandle scene_motion_;
    RGResourceHandle forward_color_;
};

}  // namespace tryengine::graphics
