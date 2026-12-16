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
    OpaquePass() = default;
    ~OpaquePass() override;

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
    void RecordDraws(RGExecuteContext& ctx, eastl::span<const MeshDrawCall> draw_queue);

    VkExtent2D viewport_{};
    //! Целевое разрешение кадра: из него и `viewport_` считается mip bias материалов.
    VkExtent2D target_{};
    eastl::vector<MeshDrawCall> draw_queue_;
    //! Camera-visible subset of `draw_queue_`: what the raster passes draw. The full queue is
    //! what the TLAS instances, so an off-screen caster still shadows the visible frame.
    eastl::vector<MeshDrawCall> raster_queue_;
    //! Visible draws split by origin. Both are drawn by this pass, but the terrain chunks are
    //! a separate GPU-time segment so their cost is readable on its own.
    eastl::vector<MeshDrawCall> opaque_queue_;
    eastl::vector<MeshDrawCall> terrain_queue_;
    eastl::vector<PointLightGPU> point_lights_;
    DirectionalLightGPU sun_{};
    //! Atmosphere, weather and night sky of this frame, from `RenderSettings::sky`. It travels
    //! to every material shader by pointer, so ambient and reflections read the same model the
    //! sky pass draws.
    SkySettings sky_{};
    //! Frame's ray-tracing scene, used to build the TLAS and to bind it as a push descriptor.
    RayTracingScene* ray_tracing_ = nullptr;
    //! Device the samplers belong to; `Collect` fills it, the destructor needs it.
    VulkanDevice* device_ = nullptr;
    //! View mode of this frame, read once in `Collect`: `RGExecuteContext` has no engine.
    bool wireframe_ = false;
    //! Whether this frame has the depth prepass in front of it. With SSAO off, or with the
    //! prepass shader not resident, the prepass draws nothing, so this pass clears depth
    //! itself and tests with LESS — the forward path.
    bool prepass_ = false;
    uint32_t frame_index_ = 0;
    //! Номер кадра по порядку, а не слот кадра в полёте: сдвиг проекции обязан идти по
    //! последовательности, а слот повторяется каждые `kMaxFramesInFlight` кадров.
    uint32_t jitter_frame_ = 0;
    //! Сдвиг прошлого кадра: его читает TAA, чтобы вернуть историю из джиттер-пространства
    //! прошлого кадра. `had_jitter_` отличает «прошлый кадр был сдвинут на (0,0)» от
    //! «прошлый кадр вообще не сдвигался» (история тогда невалидна).
    float prev_jitter_x_ = 0.0f;
    float prev_jitter_y_ = 0.0f;
    bool had_jitter_ = false;
    //! Проекция прошлого кадра без сдвига. Ноль означает «истории нет»: первый кадр после
    //! старта и после пересборки графа рисует себя же предыдущим, и векторы движения нулевые.
    das::float4x4 prev_view_proj_{};

    RGResourceHandle color_;
    RGResourceHandle depth_;
    RGResourceHandle motion_;
    //! Whether a temporal consumer reads the motion target this frame. Without one the pass
    //! binds a single colour attachment and does not write it.
    bool temporal_ = false;
    //! Whether the last graph rebuild declared the depth as read-only. Kept apart from the
    //! per-frame `prepass_` so a flip can invalidate the graph exactly once.
    bool setup_prepass_ = false;
    //! Ambient occlusion resolved by `SsaoBlurPass` before this pass; sampled by materials
    //! that declare the `ao_map` pass binding.
    RGResourceHandle ao_;
    //! Linear clamp sampler of the white texture: AO is read with bilinear filtering and the
    //! 1x1 white fallback is the disabled path.
    VkSampler ao_sampler_ = VK_NULL_HANDLE;
    //! Point sampler of the shadow map: depth must not be filtered across two surfaces, so the
    //! material's soft edge comes from its own PCF kernel, not from the sampler.
    VkSampler shadow_sampler_ = VK_NULL_HANDLE;
    //! Linear sampler of the precomputed sky environment: the equirect U coordinate wraps at
    //! the seam behind the camera, V clamps at the poles.
    VkSampler env_sampler_ = VK_NULL_HANDLE;
    //! Sky radiance rendered once per frame by `SkyEnvironmentPass`; sampled by material
    //! shaders that declare the `env_map` pass binding for their ambient specular.
    RGResourceHandle env_;
    //! Cascades fitted by `CsmPass` this frame. Its Collect runs before this one, so the block
    //! is already published; zero `count` is the ray-query path.
    ShadowDataGPU shadows_{};
    //! The sun's cascaded shadow map, read by every material that declares the binding.
    RGResourceHandle shadow_map_;
};

}  // namespace tryengine::graphics