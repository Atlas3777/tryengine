#pragma once

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

struct Shader;

//! Procedural skybox, drawn after the opaque pass of the same scope.
//!
//! It is a full-screen triangle with no vertices, no material and no texture: the ray of each
//! pixel is reconstructed from the camera and shaded as a gradient with the sun disc of the
//! scene's directional light. A fragment emits the far depth for the test, so only the pixels
//! the opaque pass left at the far plane are shaded; depth writes are off, and the graph
//! records this attachment as a read so the sky does not become the producer of `SceneDepth`.
//!
//! The shader is an engine asset (`engine_content/shaders/Sky.slang`), resolved by its guid:
//! the editor reads the engine artifact, the game its pak. Until it is resident the pass draws
//! nothing; it is not culled, so the graph does not rebuild when the shader arrives.
class SkyPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Sky.slang (see its .meta).
    static constexpr uint64_t kSkyShaderGuid = 1336809728311134009ULL;

    SkyPass() = default;

    [[nodiscard]] const char* Name() const override {
        return "Sky";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    DirectionalLightGPU sun_{};
    //! Atmosphere, weather, stars, moon and aurora of this frame, from `RenderSettings::sky`.
    SkySettings sky_{};

    RGResourceHandle color_;
    RGResourceHandle depth_;
    RGResourceHandle motion_;
    //! Whether a temporal upscaler reads the frame's motion target this frame.
    bool temporal_ = false;
};

}  // namespace tryengine::graphics
