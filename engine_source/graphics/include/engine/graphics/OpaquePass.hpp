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
    eastl::vector<MeshDrawCall> draw_queue_;
    eastl::vector<PointLightGPU> point_lights_;
    DirectionalLightGPU sun_{};
    //! Frame's ray-tracing scene, used to build the TLAS and to bind it as a push descriptor.
    RayTracingScene* ray_tracing_ = nullptr;
    //! View mode of this frame, read once in `Collect`: `RGExecuteContext` has no engine.
    bool wireframe_ = false;
    uint32_t frame_index_ = 0;

    RGResourceHandle color_;
    RGResourceHandle depth_;
};

}  // namespace tryengine::graphics