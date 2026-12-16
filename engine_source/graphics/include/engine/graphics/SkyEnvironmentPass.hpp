#pragma once

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

struct Shader;

//! Renders the sky radiance the raster materials use for their ambient specular.
//!
//! It is the same model the visible sky paints, evaluated once per frame at the pixels of a
//! small equirectangular map (`SkyEnvironment.slang`) instead of in every material pixel. The
//! material shaders sample it through the `env_map` pass binding; the visible sky keeps its own
//! pass and shader, so the two do not have to change together.
class SkyEnvironmentPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/SkyEnvironment.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 15882752495855173030ULL;

    SkyEnvironmentPass() = default;

    [[nodiscard]] const char* Name() const override {
        return "SkyEnvironment";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    DirectionalLightGPU sun_{};
    SkySettings sky_{};
    RGResourceHandle env_;
};

}  // namespace tryengine::graphics
