#include "engine/graphics/SkyEnvironmentPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! The environment map is a lookup, not a picture: its resolution only has to keep the sky's
//! large gradients smooth under bilinear sampling. 256x128 is 32k pixels against two million
//! shaded pixels at 1080p, and it keeps smooth surfaces (glass, metal) from reflecting a
//! visibly coarse sky.
constexpr uint32_t kEnvironmentWidth = 256;
constexpr uint32_t kEnvironmentHeight = 128;

// Mirror of SkyEnvironmentPushConstants in SkyEnvironment.slang.
struct SkyEnvironmentPushConstants {
    VkDeviceAddress sky;
    VkDeviceAddress sun;
    float width;
    float height;
};

static_assert(sizeof(SkyEnvironmentPushConstants) == 24, "SkyEnvironmentPushConstants must match SkyEnvironment.slang");

}  // namespace

void SkyEnvironmentPass::Collect(CollectContext& ctx) {
    sun_ = CollectDirectionalLight(ctx.engine);
    // Same source the visible sky reads: the frame's atmosphere, weather and night sky. No
    // system or a scene without the component keeps the clear-sky default.
    sky_ = SkySettings{};
    if (const auto* settings = ctx.engine.TryGet<RenderSettings>())
        sky_ = settings->sky;

    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "SkyEnvironment: shader {} is not registered", kShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void SkyEnvironmentPass::Setup(RenderGraphBuilder& builder) {
    RGTextureDesc desc{.width = kEnvironmentWidth,
                       .height = kEnvironmentHeight,
                       .layers = 1,
                       .mips = 1,
                       .format = VK_FORMAT_R16G16B16A16_SFLOAT,
                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                       .debug_name = "SkyEnvironment"};
    env_ = builder.Write(builder.CreateTexture("SkyEnvironment", desc), RGUsageHint::ColorAttachment);
    builder.Export(RGTag_v<"SkyEnvironment">, env_);
}

void SkyEnvironmentPass::Execute(RGExecuteContext& ctx) {
    const RGTextureDesc& desc = ctx.GetTextureDesc(env_);
    if (desc.width == 0 || desc.height == 0)
        return;

    RGColorAttachment attachment{};
    attachment.handle = env_;
    attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    const VkRect2D render_area{{0, 0}, {desc.width, desc.height}};
    ctx.BeginRendering(eastl::span<const RGColorAttachment>(&attachment, 1), nullptr, render_area);

    // A missing shader still clears the target: the material binding then reads black instead
    // of whatever a previous frame left in the transient image.
    if (Shader* shader = shader_.Get()) {
        TransientAllocation sky_alloc = ctx.AllocateTransient(&sky_, sizeof(sky_), alignof(SkySettings));
        TransientAllocation sun_alloc = ctx.AllocateTransient(&sun_, sizeof(sun_), alignof(DirectionalLightGPU));

        BindFullscreenShader(ctx.cmd_buffer, *shader, VkExtent2D{desc.width, desc.height});

        SkyEnvironmentPushConstants pc{.sky = sky_alloc.bda_address,
                                       .sun = sun_alloc.bda_address,
                                       .width = static_cast<float>(desc.width),
                                       .height = static_cast<float>(desc.height)};
        vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                           sizeof(pc), &pc);
        vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    }

    ctx.EndRendering();
}

}  // namespace tryengine::graphics
