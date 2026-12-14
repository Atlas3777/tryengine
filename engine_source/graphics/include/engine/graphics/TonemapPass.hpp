#pragma once

#include <vk_mem_alloc.h>

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/IRenderPass.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

struct Shader;
class VulkanDevice;

//! HDR -> display: the only place where linear radiance leaves the scene target.
//!
//! The scene is drawn into `R16G16B16A16_SFLOAT` and keeps values above one, so a sunlit
//! highlight is still a highlight when it reaches this pass instead of a flat 255. Here it is
//! scaled by the scene exposure, combined with the bloom, the lens flare and the sun shafts,
//! pushed through a filmic curve and encoded to sRGB into an 8-bit target — the form a monitor
//! shows and the form a temporal upscaler was trained on.
//!
//! The pass also keeps an HDR history of its own. Target 0 is the display image; target 1 is
//! the exposed scene radiance stored for the next frame's afterimage. That history is
//! independent of `TaaColor`, so it has to reproject itself: the shader unprojects the current
//! depth through the camera and samples the previous frame at the point the same surface
//! occupied there, otherwise a turning camera leaves the bright frame behind in screen space.
//! Bloom, lens flare and sun shafts stay out of the history and are added from the current
//! frame, so their halo cannot smear behind a moving camera or object.
//!
//! With TAA on, the input is `TaaColor` (the same radiance, already resolved over frames)
//! instead of `SceneColor`: the temporal blend runs before the curve, because a clip to 255
//! cannot be antialiased. Without TAA the scene colour comes straight in, so the off path pays
//! nothing.
//!
//! Both scopes run the pass, which is what keeps the viewport and the game on one picture.
class TonemapPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Tonemap.slang (see its .meta).
    static constexpr uint64_t kTonemapShaderGuid = 1253078596692855494ULL;

    TonemapPass() = default;
    ~TonemapPass() override;

    [[nodiscard]] const char* Name() const override {
        return "Tonemap";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    //! One HDR history image: the exposed frame of an even or odd frame.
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
    bool CreateTarget(VulkanDevice& device, VkExtent2D extent, Target& target);
    static void TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
                                 VkPipelineStageFlags2 dst_stage, VkAccessFlags2 dst_access);
    void RetireTargets();
    void DestroyTargets();

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    VulkanDevice* device_ = nullptr;
    VkSampler linear_sampler_ = VK_NULL_HANDLE;
    VkSampler point_sampler_ = VK_NULL_HANDLE;

    Target history_[2];
    uint32_t history_index_ = 0;
    bool history_valid_ = false;
    VkExtent2D history_extent_{};
    //! Смена входа (`SceneColor` ↔ `TaaColor`) делает прошлый HDR-кадр чужим.
    bool was_taa_input_ = false;

    float exposure_ = 1.0f;
    bool bloom_enabled_ = true;
    float afterimage_ = 0.85f;
    float lens_flare_ = 1.0f;
    float volumetric_light_ = 1.0f;
    DirectionalLightGPU sun_{};
    //! Этот кадр читает `TaaColor` (TAA включён), а не `SceneColor`. Флаг публикует `TaaPass`
    //! в CPU-борде; без него режим менялся бы только при пересборке графа.
    bool taa_input_ = false;

    RGResourceHandle color_;
    RGResourceHandle bloom_;
    RGResourceHandle depth_;
    RGResourceHandle display_;
};

}  // namespace tryengine::graphics
