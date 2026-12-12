#pragma once

#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

class RayTracingScene;

//! Builds the frame's top-level acceleration structure as a pass of its own.
//!
//! It used to be a command at the top of `OpaquePass::Execute`, which made the RT price part of
//! the `Opaque` line: a rebuild of every instance, a build barrier and a per-fragment shadow ray
//! all read as "opaque got slower". As a node it has its own GPU timestamp, its own barrier and
//! its own place in the frame, and it is skipped when nothing traces (see TlasBuildRequest).
//!
//! The draws to instance come through the CPU blackboard, published by `OpaquePass::Collect`:
//! every Collect of the frame runs before any Execute, so this pass may execute before the one
//! that collected the list.
class TlasPass final : public IRenderPass {
public:
    const char* Name() const override {
        return "RT.Tlas";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    RayTracingScene* ray_tracing_ = nullptr;
    uint32_t frame_index_ = 0;
};

}  // namespace tryengine::graphics
