#pragma once

#include <vk_mem_alloc.h>

#include "engine/core/Engine.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/rg/IRenderPass.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

class VulkanDevice;
struct Shader;

//! Temporal anti-aliasing in HDR, before the tone map.
//!
//! The scene already leaves the two things a temporal resolve needs: the sub-pixel Halton
//! jitter in the projection (for DLSS) and unjittered motion vectors in `SceneMotion`. This
//! pass runs at native resolution, so it is an anti-aliasing pass, not an upscaler: it reads
//! `SceneColor` (linear radiance), reprojects its own history and writes `TaaColor`, which the
//! tone map reads instead of the scene colour. Resolving before ACES keeps the highlights
//! that the display-referred path already clipped: a bright snow edge is still above 1.0 when
//! the history blends it, so the edge antialiases instead of flattening at 255.
//!
//! History is a pair of ping-pong targets owned by this pass, not by the graph: a graph
//! transient dies on every rebuild, and history has to survive frames. The pass renders into
//! one target and copies it into the graph's `TaaColor`; the other target is the history.
class TaaPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Taa.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 8552102552664791049ULL;

    TaaPass() = default;
    ~TaaPass() override;

    [[nodiscard]] const char* Name() const override {
        return "TAA";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    //! Одна картинка истории: HDR-цвет или линейная глубина прошлого кадра.
    struct Target {
        VkImage image = VK_NULL_HANDLE;
        VmaAllocation allocation = VK_NULL_HANDLE;
        VkImageView view = VK_NULL_HANDLE;
        VkImageLayout layout = VK_IMAGE_LAYOUT_UNDEFINED;
    };

    bool LoadShader(core::Engine& engine);
    //! Пересоздаёт историю при смене размера. Старую пару отдаёт `DeferredGpuDelete`: кадры,
    //! которые её ещё читают, живут до fence'а своего слота.
    bool EnsureTargets(VulkanDevice& device, VkExtent2D extent);
    bool CreateTarget(VulkanDevice& device, VkExtent2D extent, VkFormat format, VkImageUsageFlags usage,
                      Target& target);
    static void TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
                                 VkPipelineStageFlags2 dst_stage, VkAccessFlags2 dst_access);
    void RetireTargets();
    void DestroyTargets();

    bool enabled_ = false;
    //! Был ли TAA включён в прошлом кадре: переход выключает историю, иначе первый кадр
    //! после включения смешался бы с картинкой другого режима.
    bool was_enabled_ = false;
    VulkanDevice* device_ = nullptr;
    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    //! Прошлое наблюдение готовности шейдера: переход «не готов → готов» требует пересборки
    //! графа, потому что `Setup` в это время был без TAA.
    bool shader_ready_ = false;

    Target history_color_[2];
    Target history_depth_[2];
    uint32_t history_index_ = 0;
    bool history_valid_ = false;
    VkExtent2D history_extent_{};
    VkSampler linear_sampler_ = VK_NULL_HANDLE;
    VkSampler point_sampler_ = VK_NULL_HANDLE;

    RGResourceHandle scene_color_;
    RGResourceHandle scene_depth_;
    RGResourceHandle scene_motion_;
    RGResourceHandle taa_color_;
};

}  // namespace tryengine::graphics
