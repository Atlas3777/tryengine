#include "engine/graphics/DepthPrepass.hpp"

#include <cstring>
#include <daScript/simulate/aot_builtin_matrix.h>

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/OpaqueData.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

void DepthPrepass::Collect(CollectContext& ctx) {
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent != nullptr)
        viewport_ = *extent;
    if (const auto* settings = ctx.engine.TryGet<RenderSettings>(); settings != nullptr) {
        wireframe_ = settings->wireframe;
        enabled_ = settings->ssao;
    }

    LoadShader(ctx.engine);
    // `Opaque` has to know whether depth is actually there before it decides to test with
    // EQUAL: a missing shader (a stale pak, for example) must degrade to the forward path, not
    // to an empty frame. The queue itself is only known after `OpaquePass::Collect`, but an
    // empty queue draws nothing either way.
    ctx.cpu_bb.Put(RGTag_v<"PrepassActive">, enabled_ && shader_.Get() != nullptr);
}

void DepthPrepass::Setup(RenderGraphBuilder& builder) {
    if (viewport_.width == 0 || viewport_.height == 0)
        return;

    RGTextureDesc depth_desc{.width = viewport_.width,
                             .height = viewport_.height,
                             .layers = 1,
                             .mips = 1,
                             .format = VK_FORMAT_D32_SFLOAT,
                             .usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                             .aspect_mask = VK_IMAGE_ASPECT_DEPTH_BIT,
                             .debug_name = "SceneDepth"};

    // World-space normal, xyz used. A wider than 8-bit format keeps the sign and enough
    // precision for the hemisphere reconstruction in SSAO; the alpha channel is a marker for
    // "geometry here" and stays 1 for every drawn pixel.
    RGTextureDesc normal_desc{.width = viewport_.width,
                              .height = viewport_.height,
                              .layers = 1,
                              .mips = 1,
                              .format = VK_FORMAT_R16G16B16A16_SFLOAT,
                              .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                              .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                              .debug_name = "SceneNormal"};

    depth_ = builder.Write(builder.CreateTexture("SceneDepth", depth_desc), RGUsageHint::DepthStencilAttachment);
    normal_ = builder.Write(builder.CreateTexture("SceneNormal", normal_desc), RGUsageHint::ColorAttachment);

    builder.Export(RGTag_v<"SceneDepth">, depth_);
    builder.Export(RGTag_v<"SceneNormal">, normal_);

    // `Opaque` consumes the depth through its attachment state, which the graph does not see
    // as a read: without this the pass would be culled when no sampled reader exists and the
    // opaque pass would load an uninitialized depth buffer.
    builder.MarkSideEffect();
}

void DepthPrepass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();

    const auto* request = ctx.cpu_bb->GetAs<RasterDrawRequest>(RGTag_v<"RasterDraws">);
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    const bool has_work = enabled_ && shader != nullptr && request != nullptr && camera_cpu != nullptr &&
                          motion != nullptr && !request->draws.empty() && camera_cpu->proj.m[0].x != 0.0f;

    RGColorAttachment normal_attachment{};
    normal_attachment.handle = normal_;
    normal_attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    normal_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    normal_attachment.clear_value.color = {{0.0f, 0.0f, 0.0f, 0.0f}};

    RGDepthStencilAttachment depth_attachment{};
    depth_attachment.handle = depth_;
    depth_attachment.depth_load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;
    depth_attachment.clear_value.depthStencil = {1.0f, 0};

    // Clear even when nothing is drawn: `Opaque` loads this depth, so the buffer has to be
    // defined on every path, including the first frames before the shader is resident.
    const VkRect2D render_area{{0, 0}, viewport_};
    ctx.BeginRendering({&normal_attachment, 1}, &depth_attachment, render_area);

    if (has_work) {
        const auto& draws = request->draws;

        SetViewportScissor(ctx.cmd_buffer, viewport_);
        RasterState raster{};
        if (wireframe_)
            raster.polygon_mode = VK_POLYGON_MODE_LINE;
        raster.depth_test = true;
        raster.depth_write = true;
        raster.depth_compare = VK_COMPARE_OP_LESS;
        raster.color_attachments = 1;
        ApplyRasterState(ctx.cmd_buffer, raster);

        VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
        VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
        vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

        CameraGPU camera_gpu{.view = camera_cpu->view,
                             .proj = motion->jittered_proj,
                             .view_proj = motion->view_proj,
                             .prev_view_proj = motion->prev_view_proj};
        TransientAllocation camera_alloc = ctx.AllocateTransient(&camera_gpu, sizeof(CameraGPU), alignof(CameraGPU));

        FragmentDataGPU frag_data{};
        frag_data.camera = camera_alloc.bda_address;
        frag_data.lights = 0;
        frag_data.light_count = 0;
        frag_data.ambient_color = das::float4(0.0f, 0.0f, 0.0f, 0.0f);
        frag_data.view_pos = das::float4(camera_cpu->position.x, camera_cpu->position.y, camera_cpu->position.z, 0.0f);
        frag_data.mip_bias = 0.0f;
        frag_data.screen_size = das::float2(static_cast<float>(viewport_.width), static_cast<float>(viewport_.height));
        TransientAllocation frag_alloc =
            ctx.AllocateTransient(&frag_data, sizeof(FragmentDataGPU), alignof(FragmentDataGPU));

        TransientAllocation objects_alloc =
            ctx.AllocateTransient(nullptr, sizeof(GPUObjectData) * draws.size(), alignof(GPUObjectData));
        auto* mapped_objects = reinterpret_cast<GPUObjectData*>(objects_alloc.mapped_ptr);

        // Skinning: the prepass reads the current palette only, but `PBRVSOutput::assemble`
        // also asks for the previous world position, so `prev_palette` points at the same
        // current matrix instead of null.
        size_t total_joints = 0;
        for (const MeshDrawCall& queued : draws)
            total_joints += queued.joint_count;
        TransientAllocation palette_alloc = ctx.AllocateTransient(
            nullptr, sizeof(das::float4x4) * (total_joints > 0 ? total_joints : 1), alignof(das::float4x4));
        auto* mapped_palette = reinterpret_cast<das::float4x4*>(palette_alloc.mapped_ptr);
        size_t palette_cursor = 0;

        int64_t drawn = 0;
        // The same runs as `Opaque`: one instanced draw per contiguous mesh+material group.
        // The depth shader is shared, but keeping the grouping identical means the prepass and
        // the shading pass see the same objects in the same order; the run length is the
        // instance count and `pc.objects` points at its first slot.
        auto drawable = [](const MeshDrawCall& cmd) {
            return cmd.mesh && cmd.mesh->position_buffer_addr && cmd.mesh->attribute_buffer_addr &&
                   cmd.mesh->index_buffer && cmd.material && cmd.material->shader;
        };
        for (size_t i = 0; i < draws.size();) {
            const MeshDrawCall& first = draws[i];
            // Same draws as `Opaque`: a depth written for an object the shading pass skips
            // would leave a hole the sky cannot fill (its fragment is behind that depth).
            if (!drawable(first)) {
                ++i;
                continue;
            }

            size_t end = i + 1;
            while (end < draws.size() && draws[end].mesh == first.mesh && draws[end].material == first.material &&
                   drawable(draws[end])) {
                ++end;
            }

            for (size_t k = i; k < end; ++k) {
                const MeshDrawCall& cmd = draws[k];
                GPUObjectData& obj = mapped_objects[k];
                obj.model = cmd.model_matrix;
                obj.prev_model = cmd.model_matrix;
                obj.normal_matrix = das::float4x4_transpose(das::float4x4_inverse(cmd.model_matrix));
                obj.pointers = {cmd.mesh->position_buffer_addr, cmd.mesh->attribute_buffer_addr,
                                static_cast<uint32_t>(cmd.mesh->attribute_flags), cmd.mesh->attribute_stride};
                obj.palette = 0;
                obj.prev_palette = 0;
                obj.joint_count = 0;
                obj._pad = 0;
                if (cmd.joint_count > 0 && cmd.palette != nullptr) {
                    das::float4x4* dst = mapped_palette + palette_cursor;
                    memcpy(dst, cmd.palette, sizeof(das::float4x4) * cmd.joint_count);
                    const VkDeviceAddress base = palette_alloc.bda_address + palette_cursor * sizeof(das::float4x4);
                    obj.palette = base;
                    obj.prev_palette = base;
                    obj.joint_count = cmd.joint_count;
                    palette_cursor += cmd.joint_count;
                }
            }

            vkCmdBindIndexBuffer(ctx.cmd_buffer, first.mesh->index_buffer, 0, first.mesh->index_type);

            PushConstants pc{};
            pc.objects = objects_alloc.bda_address + i * sizeof(GPUObjectData);
            pc.fragment = frag_alloc.bda_address;
            vkCmdPushConstants(ctx.cmd_buffer, shader->layout,
                               VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0, sizeof(PushConstants),
                               &pc);

            vkCmdDrawIndexed(ctx.cmd_buffer, first.mesh->num_indices, static_cast<uint32_t>(end - i), 0, 0, 0);
            ++drawn;
            i = end;
        }

        TRY_PROFILE_COUNTER("prepass.draws", drawn);
    }

    ctx.EndRendering();
}

bool DepthPrepass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "DepthPrepass: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

}  // namespace tryengine::graphics
