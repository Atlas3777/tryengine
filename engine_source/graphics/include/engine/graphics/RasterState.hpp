#pragma once

#include <volk.h>

namespace tryengine::graphics {

// Общий каркас динамического состояния Shader Objects для Opaque/Picking/Debug.
// Раньше этот блок на ~40 строк был скопирован в каждый пасс.
struct RasterState {
    VkCullModeFlags cull_mode = VK_CULL_MODE_BACK_BIT;
    //! LINE needs `fillModeNonSolid`; the wireframe display mode of the editor uses it.
    VkPolygonMode polygon_mode = VK_POLYGON_MODE_FILL;
    bool depth_test = true;
    bool depth_write = true;
    VkCompareOp depth_compare = VK_COMPARE_OP_LESS;
    VkColorComponentFlags color_write_mask =
        VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    // Blending is off by default so opaque passes keep their current state; translucent
    // passes (grid, gizmo, UI) enable it and set their factors explicitly.
    bool blend_enable = false;
    VkBlendFactor src_color = VK_BLEND_FACTOR_ONE;
    VkBlendFactor dst_color = VK_BLEND_FACTOR_ZERO;
    VkBlendFactor src_alpha = VK_BLEND_FACTOR_ONE;
    VkBlendFactor dst_alpha = VK_BLEND_FACTOR_ZERO;
    //! Сколько цветовых таргетов пишет проход. Состояние бленда и записи задаётся на все:
    //! при MRT невыставленный второй таргет остаётся неопределённым, и валидация ругается
    //! VUID-vkCmdDraw-firstAttachment-07476/07478 и attachmentCount-07750.
    uint32_t color_attachments = 1;
};

inline void ApplyRasterState(VkCommandBuffer cmd, const RasterState& s = {}) {
    vkCmdSetRasterizerDiscardEnableEXT(cmd, VK_FALSE);
    vkCmdSetCullModeEXT(cmd, s.cull_mode);
    vkCmdSetFrontFaceEXT(cmd, VK_FRONT_FACE_COUNTER_CLOCKWISE);
    vkCmdSetPrimitiveTopologyEXT(cmd, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST);
    vkCmdSetPolygonModeEXT(cmd, s.polygon_mode);
    vkCmdSetPrimitiveRestartEnableEXT(cmd, VK_FALSE);

    // BDA без стандартных Vertex Buffers
    vkCmdSetVertexInputEXT(cmd, 0, nullptr, 0, nullptr);

    vkCmdSetDepthTestEnableEXT(cmd, s.depth_test ? VK_TRUE : VK_FALSE);
    vkCmdSetDepthWriteEnableEXT(cmd, s.depth_write ? VK_TRUE : VK_FALSE);
    vkCmdSetDepthCompareOpEXT(cmd, s.depth_compare);
    vkCmdSetDepthBiasEnableEXT(cmd, VK_FALSE);
    vkCmdSetStencilTestEnableEXT(cmd, VK_FALSE);

    constexpr VkSampleCountFlagBits samples = VK_SAMPLE_COUNT_1_BIT;
    constexpr VkSampleMask sample_mask = 0xFFFFFFFF;
    vkCmdSetRasterizationSamplesEXT(cmd, samples);
    vkCmdSetSampleMaskEXT(cmd, samples, &sample_mask);
    vkCmdSetAlphaToCoverageEnableEXT(cmd, VK_FALSE);

    const VkBool32 blend_enable = s.blend_enable ? VK_TRUE : VK_FALSE;
    const VkColorBlendEquationEXT blend_equation{
        .srcColorBlendFactor = s.src_color,
        .dstColorBlendFactor = s.dst_color,
        .colorBlendOp = VK_BLEND_OP_ADD,
        .srcAlphaBlendFactor = s.src_alpha,
        .dstAlphaBlendFactor = s.dst_alpha,
        .alphaBlendOp = VK_BLEND_OP_ADD,
    };

    // Потолок движка — два цвета (SceneColor + SceneMotion); массивы под состояние
    // фиксированные, потому что вызовы принимают указатель, а не одно значение.
    constexpr uint32_t kMaxColorAttachments = 2;
    const uint32_t count = s.color_attachments < kMaxColorAttachments ? s.color_attachments : kMaxColorAttachments;

    VkBool32 blend_enables[kMaxColorAttachments];
    VkColorComponentFlags write_masks[kMaxColorAttachments];
    VkColorBlendEquationEXT blend_equations[kMaxColorAttachments];
    for (uint32_t i = 0; i < count; ++i) {
        blend_enables[i] = blend_enable;
        write_masks[i] = s.color_write_mask;
        blend_equations[i] = blend_equation;
    }

    vkCmdSetColorBlendEnableEXT(cmd, 0, count, blend_enables);
    vkCmdSetColorWriteMaskEXT(cmd, 0, count, write_masks);
    vkCmdSetColorBlendEquationEXT(cmd, 0, count, blend_equations);

    constexpr VkBool32 write_enables[kMaxColorAttachments] = {VK_TRUE, VK_TRUE};
    vkCmdSetColorWriteEnableEXT(cmd, count, write_enables);
}

inline void SetViewportScissor(VkCommandBuffer cmd, VkExtent2D extent) {
    const VkViewport viewport{0.0f, 0.0f, static_cast<float>(extent.width), static_cast<float>(extent.height),
                              0.0f, 1.0f};
    const VkRect2D scissor{{0, 0}, extent};
    vkCmdSetViewportWithCountEXT(cmd, 1, &viewport);
    vkCmdSetScissorWithCountEXT(cmd, 1, &scissor);
}

}  // namespace tryengine::graphics