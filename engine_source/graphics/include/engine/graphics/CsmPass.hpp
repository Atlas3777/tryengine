#pragma once

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {

struct Shader;

//! Cascaded shadow map of the sun: one depth-only pass per cascade into one layer of a depth
//! array.
//!
//! The pass fills the hole the ray tracer leaves on devices without ray queries: before it the
//! only sun shadows were RT rays, so turning RT off meant turning shadows off. It fits an
//! orthographic camera around the frustum slice of each cascade (a bounding sphere, snapped to
//! the shadow texel grid so the map does not shimmer while the camera moves), draws the
//! frame's object list into the slice, and publishes the cascade transforms for the material
//! shader to compare against.
//!
//! Four cascades are allocated once, in `Setup`, and the feature is a runtime flag: a disabled
//! pass draws nothing and publishes `count == 0`, so switching shadows on and off does not
//! rebuild the graph. The shader then falls back to the ray query, which is what makes
//! `forward+csm` and `forward+rt-shadows` comparable on one build.
//!
//! The object list comes from `OpaquePass::Collect` (`TlasBuildRequest`): all Collects run
//! before any Execute, so this pass draws exactly what the opaque pass will shade.
class CsmPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Csm.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 15756935730632757181ULL;

    //! Resolution of one cascade, in texels. Four of these are 64 MB of depth, which the 8 GB
    //! target card can hold; the alternative (per-cascade sizes) buys sharpness near the
    //! camera only at the cost of a second code path.
    static constexpr uint32_t kMapSize = 2048;

    const char* Name() const override {
        return "CSM";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    bool LoadShader(core::Engine& engine);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;

    //! How many cascades this frame fitted; zero is the "no cascaded shadows" path.
    uint32_t cascade_count_ = 0;
    //! The block `OpaquePass` copies into the material's fragment data. Each cascade carries
    //! the composed world-to-clip transform, so the pass draws with an identity view and the
    //! sampling and the rasterization read one matrix.
    ShadowDataGPU shadows_{};

    RGResourceHandle shadow_;
};

}  // namespace tryengine::graphics
