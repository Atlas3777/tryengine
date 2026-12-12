#pragma once

#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {

struct Shader;

//! Depth prepass with world normals, the first scene pass after the TLAS.
//!
//! It draws the frame's object list (`TlasBuildRequest`, published by `OpaquePass::Collect`)
//! with the same vertex path as the material shaders into `SceneDepth` plus a normal target.
//! The opaque pass then tests depth with EQUAL and does not write it, so every shaded pixel
//! is a pixel the sun/camera already saw, and overdraw costs no lighting.
//!
//! SSAO runs between this pass and `Opaque` and reads the pair: the shaded image does not
//! exist yet, which is the whole reason the prepass is a separate node. The normal target is
//! world space so later consumers (Forward+, CSM) get the same buffer.
//!
//! The pass is marked a side effect on purpose: its depth is consumed through the opaque
//! pass's depth attachment, a read the graph cannot see, so ordinary culling would drop it.
//!
//! Every scene material shares the `PBRVSOutput` vertex path, so the prepass and the shaded
//! draw produce bit-identical `SV_Position`. A material that displaces vertices would have to
//! bring its own depth variant, because EQUAL would then reject everything it draws.
class DepthPrepass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Depth.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 6686360286938555090ULL;

    const char* Name() const override {
        return "DepthPrepass";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    bool LoadShader(core::Engine& engine);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    bool wireframe_ = false;
    //! SSAO is the only consumer of the prepass today: with it off the pass is a depth clear
    //! and the opaque pass goes back to owning the buffer, so `forward` stays the old path.
    bool enabled_ = true;
    VkExtent2D viewport_{};

    RGResourceHandle depth_;
    RGResourceHandle normal_;
};

}  // namespace tryengine::graphics
