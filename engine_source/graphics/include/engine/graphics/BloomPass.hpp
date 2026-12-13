#pragma once

#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {

struct Shader;
class VulkanDevice;

//! Bright pass and wide blur of the HDR scene, at a quarter of the render resolution.
//!
//! It runs after the temporal resolve and before the tonemap: the curve has to see the scene
//! *with* the glow, because a clipped 8-bit highlight cannot spill. The pass reads the same
//! target `TonemapPass` does (`TaaColor` with TAA on, `SceneColor` otherwise) and publishes
//! `BloomTexture`, which the tonemap adds to the exposed radiance.
//!
//! `bloom == false` does not remove the node: the pass writes black and the tonemap adds
//! nothing. Keeping the graph shape independent of the switch is what lets the editor toggle
//! the look of a scene without rebuilding the pass graph mid-frame.
class BloomPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Bloom.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 3270167420125494643ULL;

    BloomPass() = default;
    ~BloomPass() override;

    [[nodiscard]] const char* Name() const override {
        return "Bloom";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    bool LoadShader(core::Engine& engine);
    bool EnsureSampler(VulkanDevice& device);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    VulkanDevice* device_ = nullptr;
    //! Linear clamp: the kernel samples between texels of the bloom target and the tonemap
    //! upsamples it, so both reads are filtered.
    VkSampler sampler_ = VK_NULL_HANDLE;

    //! Per-frame values, written in `Collect` and read in `Execute`.
    VkExtent2D size_{};
    float threshold_ = 1.2f;
    float intensity_ = 0.0f;
    float exposure_ = 1.0f;
    bool taa_input_ = false;

    RGResourceHandle source_;
    RGResourceHandle bloom_;
};

}  // namespace tryengine::graphics
