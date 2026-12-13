#include "engine/graphics/TlasPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/RayTracing.hpp"

namespace tryengine::graphics {

void TlasPass::Collect(CollectContext& ctx) {
    frame_index_ = ctx.frame_index;
    ray_tracing_ = ctx.engine.TryGet<RayTracingScene>();
}

void TlasPass::Setup(RenderGraphBuilder& builder) {
    // The structure is not a graph resource: it is bound through a push descriptor, and the
    // build is a command outside any render pass. Say so, or the graph would be free to drop
    // a node that writes nothing it can see.
    builder.MarkSideEffect();
}

void TlasPass::Execute(RGExecuteContext& ctx) {
    if (ray_tracing_ == nullptr || !ray_tracing_->Available() || !ctx.cpu_bb->Has(RGTag_v<"TlasBuild">))
        return;
    const auto* request = ctx.cpu_bb->GetAs<TlasBuildRequest>(RGTag_v<"TlasBuild">);
    if (request == nullptr || request->draws.empty())
        return;

    // No consumer this frame — the sun casts no shadow ray and no tracer is on — so the build
    // is not paid for. The handle this frame slot already holds stays bindable: the draws that
    // bind it trace nothing, while a null handle would make `Opaque` drop them. The first frame
    // still builds, because until then the slot holds no structure at all.
    if (!request->needed && ray_tracing_->Tlas(frame_index_) != VK_NULL_HANDLE)
        return;

    ray_tracing_->RecordBuild(ctx.cmd_buffer, frame_index_, request->draws);
}

}  // namespace tryengine::graphics
