#include "engine/graphics/CloudCompositePass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

// Mirror of CloudCompositePushConstants in CloudComposite.slang.
struct CloudCompositePushConstants {
    float screen_width;
    float screen_height;
    float cloud_width;
    float cloud_height;
    float depth_m22;
    float depth_m32;
};

static_assert(sizeof(CloudCompositePushConstants) == 24,
              "CloudCompositePushConstants must match CloudComposite.slang");

}  // namespace

CloudCompositePass::~CloudCompositePass() {
    if (device_ == nullptr)
        return;
    const VkDevice device = device_->GetDevice();
    if (linear_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device, linear_sampler_, nullptr);
    if (point_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device, point_sampler_, nullptr);
}

void CloudCompositePass::Collect(CollectContext& ctx) {
    device_ = &ctx.graph.GetDevice();
    const VkDevice device = device_->GetDevice();
    if (linear_sampler_ == VK_NULL_HANDLE) {
        VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        info.magFilter = VK_FILTER_LINEAR;
        info.minFilter = VK_FILTER_LINEAR;
        info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        if (vkCreateSampler(device, &info, nullptr, &linear_sampler_) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "CloudComposite: не удалось создать линейный сэмплер");
            linear_sampler_ = VK_NULL_HANDLE;
        }
    }
    if (point_sampler_ == VK_NULL_HANDLE) {
        VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
        info.magFilter = VK_FILTER_NEAREST;
        info.minFilter = VK_FILTER_NEAREST;
        info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        if (vkCreateSampler(device, &info, nullptr, &point_sampler_) != VK_SUCCESS) {
            LogError(LogCategory::Graphics, "CloudComposite: не удалось создать точечный сэмплер");
            point_sampler_ = VK_NULL_HANDLE;
        }
    }

    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "CloudComposite: shader {} is not registered", kShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void CloudCompositePass::Setup(RenderGraphBuilder& builder) {
    // The scene colour is blended in place: the graph serializes this after `Sky` and before
    // TAA/Bloom, which read the same tag. Depth is sampled rather than bound as an attachment,
    // so no extra depth-only render pass is introduced.
    color_ = builder.Write(RGTag_v<"SceneColor">, RGUsageHint::ColorAttachment);
    depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);
    cloud_color_ = builder.Read(RGTag_v<"CloudTexture">, RGUsageHint::ShaderRead);
    cloud_depth_ = builder.Read(RGTag_v<"CloudDepth">, RGUsageHint::ShaderRead);
}

void CloudCompositePass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (shader == nullptr || linear_sampler_ == VK_NULL_HANDLE || point_sampler_ == VK_NULL_HANDLE)
        return;

    const RGTextureDesc& desc = ctx.GetTextureDesc(color_);
    if (desc.width == 0 || desc.height == 0)
        return;

    const VkImageView depth_view = ctx.GetImageView(depth_);
    const VkImageView cloud_color_view = ctx.GetImageView(cloud_color_);
    const VkImageView cloud_depth_view = ctx.GetImageView(cloud_depth_);
    if (depth_view == VK_NULL_HANDLE || cloud_color_view == VK_NULL_HANDLE ||
        cloud_depth_view == VK_NULL_HANDLE) {
        return;
    }

    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    if (motion == nullptr)
        return;

    RGColorAttachment attachment{};
    attachment.handle = color_;
    attachment.load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    const RGColorAttachment attachments[] = {attachment};
    const VkRect2D render_area{{0, 0}, {desc.width, desc.height}};

    ctx.BeginRendering(attachments, nullptr, render_area);
    SetViewportScissor(ctx.cmd_buffer, {desc.width, desc.height});
    // Premultiplied cloud light over the scene, keeping its alpha channel untouched. The
    // shader returns `rgb = cloud`, `a = 1 - transmittance`, so this is `cloud + scene * T`.
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE,
                                      .depth_test = false,
                                      .depth_write = false,
                                      .color_write_mask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                                                          VK_COLOR_COMPONENT_B_BIT,
                                      .blend_enable = true,
                                      .src_color = VK_BLEND_FACTOR_ONE,
                                      .dst_color = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                      .src_alpha = VK_BLEND_FACTOR_ONE,
                                      .dst_alpha = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                      .color_attachments = 1});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    VkDescriptorImageInfo image_infos[3]{};
    image_infos[0].sampler = linear_sampler_;
    image_infos[0].imageView = cloud_color_view;
    image_infos[0].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[1].sampler = point_sampler_;
    image_infos[1].imageView = cloud_depth_view;
    image_infos[1].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    image_infos[2].sampler = point_sampler_;
    image_infos[2].imageView = depth_view;
    image_infos[2].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkWriteDescriptorSet writes[3]{};
    for (uint32_t i = 0; i < 3; ++i) {
        writes[i].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[i].dstBinding = i;
        writes[i].descriptorCount = 1;
        writes[i].descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
        writes[i].pImageInfo = &image_infos[i];
    }
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, 0, 3, writes);

    const RGTextureDesc& cloud_desc = ctx.GetTextureDesc(cloud_color_);
    CloudCompositePushConstants pc{};
    pc.screen_width = static_cast<float>(desc.width);
    pc.screen_height = static_cast<float>(desc.height);
    pc.cloud_width = static_cast<float>(cloud_desc.width);
    pc.cloud_height = static_cast<float>(cloud_desc.height);
    pc.depth_m22 = motion->jittered_proj.m[2].z;
    pc.depth_m32 = motion->jittered_proj.m[3].z;
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(pc), &pc);

    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    ctx.EndRendering();
}

}  // namespace tryengine::graphics
