#include "engine/graphics/SkyPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

// Mirror of SkyCamera in Sky.slang: the camera matrices plus the inverses the fragment stage
// would otherwise compute per pixel.
struct alignas(16) SkyCameraGPU {
    das::float4x4 view;
    das::float4x4 proj;
    das::float4x4 view_inverse;
    das::float4x4 proj_inverse;
    das::float3 position;
    float _pad = 0.0f;
};

static_assert(sizeof(SkyCameraGPU) == 272, "SkyCameraGPU must match SkyCamera in Sky.slang");

// Mirror of SkyPushConstants in Sky.slang.
struct SkyPushConstants {
    VkDeviceAddress camera;
    VkDeviceAddress sun;
    float screen_width;
    float screen_height;
    float _pad[2] = {0.0f, 0.0f};
};

static_assert(sizeof(SkyPushConstants) == 32, "SkyPushConstants must match Sky.slang");

}  // namespace

void SkyPass::Collect(CollectContext& ctx) {
    sun_ = CollectDirectionalLight(ctx.engine);

    // The shader is an engine asset, loaded once through the resource manager. A request that
    // fails (the asset is missing from this pak) leaves the pass drawing nothing and logging
    // once, instead of retrying the same failing load every frame.
    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kSkyShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Sky: shader {} is not registered", kSkyShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void SkyPass::Setup(RenderGraphBuilder& builder) {
    // Same attachments as the opaque pass of this scope: the sky is the background of that
    // colour/depth pair and is ordered after it by registration.
    color_ = builder.Write(RGTag_v<"SceneColor">, RGUsageHint::ColorAttachment);
    depth_ = builder.Write(RGTag_v<"SceneDepth">, RGUsageHint::DepthStencilAttachment);
}

void SkyPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!shader)
        return;

    const auto* extent = ctx.cpu_bb->GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    if (!extent || !camera_cpu)
        return;

    // Before the first scene load the blackboard carries a zero projection matrix; inverting it
    // would fill the viewport with NaN.
    if (camera_cpu->proj.m[0].x == 0.0f)
        return;

    SkyCameraGPU camera{};
    camera.view = camera_cpu->view;
    camera.proj = camera_cpu->proj;
    camera.view_inverse = das::float4x4_inverse(camera_cpu->view);
    camera.proj_inverse = das::float4x4_inverse(camera_cpu->proj);
    camera.position = camera_cpu->position;

    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera, sizeof(camera), alignof(SkyCameraGPU));
    TransientAllocation sun_alloc = ctx.AllocateTransient(&sun_, sizeof(sun_), alignof(DirectionalLightGPU));

    RGColorAttachment color_attachment{};
    color_attachment.handle = color_;
    color_attachment.load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    color_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    RGDepthStencilAttachment depth_attachment{};
    depth_attachment.handle = depth_;
    depth_attachment.depth_load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;

    const VkRect2D render_area{{0, 0}, *extent};
    ctx.BeginRendering({&color_attachment, 1}, &depth_attachment, render_area);

    SetViewportScissor(ctx.cmd_buffer, *extent);
    // The fragment stage emits SV_Depth = 1, so the test keeps the sky only where the opaque
    // pass left the depth buffer at the far plane. Nothing is written back.
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE,
                                      .depth_test = true,
                                      .depth_write = false,
                                      .depth_compare = VK_COMPARE_OP_LESS_OR_EQUAL});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    SkyPushConstants pc{.camera = camera_alloc.bda_address,
                        .sun = sun_alloc.bda_address,
                        .screen_width = static_cast<float>(extent->width),
                        .screen_height = static_cast<float>(extent->height)};

    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(SkyPushConstants), &pc);

    // Three vertices of a full-screen triangle; the geometry lives in the vertex shader.
    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);

    ctx.EndRendering();
}

}  // namespace tryengine::graphics
