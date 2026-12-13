#include "engine/graphics/SkyPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/UpscalePass.hpp"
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
    das::float4x4 view_proj;
    das::float4x4 prev_view_proj;
    das::float3 position;
    float _pad = 0.0f;
};

static_assert(sizeof(SkyCameraGPU) == 400, "SkyCameraGPU must match SkyCamera in Sky.slang");

// Mirror of SkyPushConstants in Sky.slang.
struct SkyPushConstants {
    VkDeviceAddress camera;
    VkDeviceAddress sun;
    VkDeviceAddress sky;
    float screen_width;
    float screen_height;
};

static_assert(sizeof(SkyPushConstants) == 32, "SkyPushConstants must match Sky.slang");

}  // namespace

void SkyPass::Collect(CollectContext& ctx) {
    sun_ = CollectDirectionalLight(ctx.engine);
    // The scene's atmosphere and night sky, filled by the app from its `Sky` component every
    // frame. Absence of the system is the clear-sky default, like a scene without the
    // component: the sky pass still draws a sky.
    sky_ = SkySettings{};
    if (const auto* settings = ctx.engine.TryGet<RenderSettings>())
        sky_ = settings->sky;
    // Whether the frame writes motion vectors at all: they exist for a temporal upscaler, and
    // without one the sky would fill a full-resolution target that nobody reads.
    temporal_ = TemporalUpscaleActive(ctx.engine);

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
    // Same attachments as the opaque pass of this scope, but the depth is only tested: the
    // sky's fullscreen triangle sits at the far plane (`z == w`), so the hardware test keeps it
    // to the background and depth writes stay off. Declaring a write would make this pass the
    // producer of `SceneDepth` and order every depth reader after the sky instead of after the
    // geometry. `DepthStencilAttachmentRead` says exactly what happens.
    color_ = builder.Write(RGTag_v<"SceneColor">, RGUsageHint::ColorAttachment);
    depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::DepthStencilAttachmentRead);
    // The sky's own motion vectors land in the target the opaque pass cleared: the background
    // is not static when the camera turns, and an upscaler that believes it is will smear it.
    motion_ = builder.Write(RGTag_v<"SceneMotion">, RGUsageHint::ColorAttachment);
}

void SkyPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!shader)
        return;

    const auto* extent = ctx.cpu_bb->GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    if (!extent || !camera_cpu)
        return;

    // Before the first scene load the blackboard carries a zero projection matrix; inverting it
    // would fill the viewport with NaN.
    if (camera_cpu->proj.m[0].x == 0.0f)
        return;

    // The sky writes into the same motion target as the opaque pass and needs the camera
    // history for it; the pass that drew the scene is the one that owns that history.
    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    if (motion == nullptr)
        return;

    SkyCameraGPU camera{};
    camera.view = camera_cpu->view;
    camera.proj = motion->jittered_proj;
    camera.view_inverse = das::float4x4_inverse(camera_cpu->view);
    camera.proj_inverse = das::float4x4_inverse(motion->jittered_proj);
    camera.view_proj = motion->view_proj;
    camera.prev_view_proj = motion->prev_view_proj;
    camera.position = camera_cpu->position;

    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera, sizeof(camera), alignof(SkyCameraGPU));
    TransientAllocation sun_alloc = ctx.AllocateTransient(&sun_, sizeof(sun_), alignof(DirectionalLightGPU));
    TransientAllocation sky_alloc = ctx.AllocateTransient(&sky_, sizeof(sky_), alignof(SkySettings));

    RGColorAttachment color_attachment{};
    color_attachment.handle = color_;
    color_attachment.load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    color_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    RGColorAttachment motion_attachment{};
    motion_attachment.handle = motion_;
    motion_attachment.load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    motion_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    RGDepthStencilAttachment depth_attachment{};
    depth_attachment.handle = depth_;
    depth_attachment.depth_load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;

    const VkRect2D render_area{{0, 0}, *extent};
    // The sky's motion vectors only matter to a temporal upscaler; without one the target is
    // a full-resolution write that nothing reads, so it is left out of the attachment list.
    const RGColorAttachment color_attachments[] = {color_attachment, motion_attachment};
    ctx.BeginRendering(eastl::span<const RGColorAttachment>(color_attachments, temporal_ ? 2u : 1u), &depth_attachment,
                       render_area);

    SetViewportScissor(ctx.cmd_buffer, *extent);
    // The fullscreen triangle's depth is the far plane and the buffer holds 1.0 where nothing
    // was drawn, so the test keeps the sky out of the geometry. Nothing is written back, and
    // no SV_Depth is emitted: a depth-writing fragment shader loses early-Z and runs on every
    // covered pixel, including the scene it is about to be rejected behind.
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE,
                                      .depth_test = true,
                                      .depth_write = false,
                                      .depth_compare = VK_COMPARE_OP_LESS_OR_EQUAL,
                                      .color_attachments = temporal_ ? 2u : 1u});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    SkyPushConstants pc{.camera = camera_alloc.bda_address,
                        .sun = sun_alloc.bda_address,
                        .sky = sky_alloc.bda_address,
                        .screen_width = static_cast<float>(extent->width),
                        .screen_height = static_cast<float>(extent->height)};

    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(SkyPushConstants), &pc);

    // Three vertices of a full-screen triangle; the geometry lives in the vertex shader.
    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);

    ctx.EndRendering();
}

}  // namespace tryengine::graphics
