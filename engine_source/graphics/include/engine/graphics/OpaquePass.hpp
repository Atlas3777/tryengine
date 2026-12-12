#pragma once

#include <EASTL/span.h>
#include <EASTL/vector.h>

#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

class RayTracingScene;

class OpaquePass final : public IRenderPass {
public:
    //! `temporal` — в этом scope картинку сцены читает апскейлер с историей, поэтому кадр
    //! рисуется со субпиксельным сдвигом камеры. Сдвиг нужен только ему (`TemporalUpscaleActive`
    //! решает, включён ли он сейчас); без истории он не складывается, а виден как дрожание
    //! картинки на пиксель, поэтому сцена сдвигается лишь в temporal-scope и лишь тогда,
    //! когда апскейлер действительно читает кадр.
    explicit OpaquePass(bool temporal = false) : temporal_(temporal) {}

    const char* Name() const override {
        return "Opaque";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

    // Очередь отсортирована в Collect; Picking переиспользует её без повторного сбора.
    [[nodiscard]] eastl::span<const MeshDrawCall> DrawQueue() const {
        return draw_queue_;
    }

private:
    void RecordDraws(RGExecuteContext& ctx);

    VkExtent2D viewport_{};
    //! Целевое разрешение кадра: из него и `viewport_` считается mip bias материалов.
    VkExtent2D target_{};
    eastl::vector<MeshDrawCall> draw_queue_;
    eastl::vector<PointLightGPU> point_lights_;
    DirectionalLightGPU sun_{};
    //! Frame's ray-tracing scene, used to build the TLAS and to bind it as a push descriptor.
    RayTracingScene* ray_tracing_ = nullptr;
    //! View mode of this frame, read once in `Collect`: `RGExecuteContext` has no engine.
    bool wireframe_ = false;
    uint32_t frame_index_ = 0;
    //! Scope рисует кадр для апскейлера с историей (решает `Collect`).
    bool temporal_ = false;

    //! Номер кадра по порядку, а не слот кадра в полёте: сдвиг проекции обязан идти по
    //! последовательности, а слот повторяется каждые `kMaxFramesInFlight` кадров.
    uint32_t jitter_frame_ = 0;
    //! Проекция прошлого кадра без сдвига. Ноль означает «истории нет»: первый кадр после
    //! старта и после пересборки графа рисует себя же предыдущим, и векторы движения нулевые.
    das::float4x4 prev_view_proj_{};

    RGResourceHandle color_;
    RGResourceHandle depth_;
    RGResourceHandle motion_;
};

}  // namespace tryengine::graphics