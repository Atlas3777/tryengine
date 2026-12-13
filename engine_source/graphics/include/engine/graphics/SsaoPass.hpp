#pragma once

#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {

struct Shader;
class VulkanDevice;

//! Half-resolution screen-space ambient occlusion over the depth/normal prepass.
//!
//! It runs between `DepthPrepass` and `Opaque`: the depth buffer is already final, while the
//! shaded image does not exist yet, so the material can take the AO as an input rather than
//! have the scene darkened after the fact (a post multiply would dim direct light too).
//!
//! This pass writes `SsaoRaw` in (occlusion, linear view depth); `SsaoBlurPass` filters it
//! into `SceneAO`, which `Opaque` samples. The depth rides along because the blur needs it to
//! reject samples across a silhouette. `ssao == false` still clears the target to white, so
//! the material's sample is valid and the picture is exactly the old forward path.
class SsaoPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Ssao.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 3156101655735356230ULL;

    SsaoPass() = default;
    ~SsaoPass() override;

    const char* Name() const override {
        return "SSAO";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    bool LoadShader(core::Engine& engine);
    bool EnsurePointSampler(VulkanDevice& device);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    bool enabled_ = true;
    //! Whether the last graph rebuild declared the G-buffer reads. Kept apart from the
    //! per-frame `enabled_` so a flip invalidates the graph exactly once.
    bool setup_enabled_ = false;
    bool setup_prepass_active_ = false;
    //! Whether the depth prepass actually ran this frame. Without it there is no G-buffer to
    //! read, and the pass only clears its target.
    bool prepass_active_ = false;
    //! Authoring knobs of this frame, from `SceneSettings` through `RenderSettings`.
    float radius_ = 0.75f;
    float intensity_ = 1.0f;
    VulkanDevice* device_ = nullptr;
    VkSampler point_sampler_ = VK_NULL_HANDLE;
    VkExtent2D half_{};

    RGResourceHandle normal_;
    RGResourceHandle depth_;
    RGResourceHandle ao_;
};

//! Bilateral blur of `SsaoPass` into the target `Opaque` samples.
class SsaoBlurPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/SsaoBlur.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 6371005185195048523ULL;

    SsaoBlurPass() = default;
    ~SsaoBlurPass() override;

    const char* Name() const override {
        return "SSAOBlur";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    bool LoadShader(core::Engine& engine);
    bool EnsurePointSampler(VulkanDevice& device);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    bool enabled_ = true;
    VulkanDevice* device_ = nullptr;
    VkSampler point_sampler_ = VK_NULL_HANDLE;
    VkExtent2D half_{};

    RGResourceHandle raw_;
    RGResourceHandle ao_;
};

}  // namespace tryengine::graphics
