#include "editor/render/GridPass.hpp"

#include <daScript/simulate/aot_builtin_matrix.h>

#include "engine/core/Log.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryeditor {

using namespace tryengine::graphics;

namespace {

// Зеркало GridCamera из Grid.slang: матрицы движка (row-vector) плюс их обратные, чтобы
// шейдер не инвертировал 4x4 на каждый пиксель.
struct alignas(16) GridCameraGPU {
    das::float4x4 view;
    das::float4x4 proj;
    das::float4x4 view_inverse;
    das::float4x4 proj_inverse;
    das::float3 position;
    float _pad;
};

static_assert(sizeof(GridCameraGPU) == 272, "GridCameraGPU должен совпадать с GridCamera из Grid.slang");

// Зеркало GridPushConstants: смещения совпадают с std430-блоком из SPIR-V.
struct GridPushConstants {
    VkDeviceAddress camera;
    float screen_width;
    float screen_height;
    float cell_size;
    float min_pixels_between_cells;
    float grid_size;
    float _pad;
};

static_assert(sizeof(GridPushConstants) == 32, "GridPushConstants должен совпадать с Grid.slang");

}  // namespace

void GridPass::Collect(CollectContext& ctx) {
    // Устройство живёт в графе: `VulkanDevice` — не система движка, и в реестре его нет.
    device_ = &ctx.graph.GetDevice();
}

void GridPass::Setup(RenderGraphBuilder& builder) {
    const auto* extent = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    if (extent == nullptr || extent->width == 0 || extent->height == 0)
        return;

    // Сетка рисуется поверх готового кадра, в целевом разрешении: она оверлей, а не часть
    // сцены, которую видит апскейлер. Глубина сцены нужна ей как текстура — depth-тест на
    // аттачменте невозможен, потому что глубина нарисована в разрешении рендера.
    color_ = builder.Write(RGTag_v<"ForwardColor">, RGUsageHint::ColorAttachment);
    depth_ = builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::ShaderRead);
}

void GridPass::BindDepth(VulkanDevice& device, const VkImageView view) {
    const auto* binding = shader_->reflection.FindBinding("depth_map");
    if (binding == nullptr) {
        LogError(LogCategory::Graphics, "Grid: the shader has no 'depth_map' binding");
        return;
    }

    // Дескриптор сетки на один сэмплер — материал для этого и нужен; собственный
    // дескриптор проходу заводить нечего.
    auto created = eastl::make_unique<Material>(shader_);
    created->SetDefaultTexture(device.GetDefaultWhiteTexture().view, device.GetDefaultWhiteTexture().sampler);
    created->InitGpuResources(device.GetDevice(), device.GetPhysicalDevice());
    // Линейный сэмплер глубины чуть сглаживает силуэт (на пиксель), но nearest ради этого
    // заводить второй сэмплер не стоит: перекрытие видно и так.
    created->SetRawTexture(binding->binding, view, device.GetDefaultWhiteTexture().sampler);
    created->FinalizeDescriptors();

    material_ = eastl::move(created);
    depth_view_ = view;
}

void GridPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!shader)
        return;

    const auto* extent = ctx.cpu_bb->GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    TRY_ASSERT(extent && camera_cpu, "ViewportSize/Camera missing in CPUBlackboard!");
    if (!extent || !camera_cpu)
        return;

    // До первой загрузки сцены editor-камеры нет, и в CPU-борде лежит нулевая матрица
    // проекции: инвертировать её нельзя, иначе весь вьюпорт заполнится NaN.
    if (camera_cpu->proj.m[0].x == 0.0f)
        return;

    const VkImageView depth_view = ctx.GetImageView(depth_);
    if (depth_view == VK_NULL_HANDLE)
        return;
    if (depth_view != depth_view_ || !material_)
        BindDepth(*device_, depth_view);
    if (!material_)
        return;

    GridCameraGPU camera{};
    camera.view = camera_cpu->view;
    camera.proj = camera_cpu->proj;
    camera.view_inverse = das::float4x4_inverse(camera_cpu->view);
    camera.proj_inverse = das::float4x4_inverse(camera_cpu->proj);
    camera.position = camera_cpu->position;
    auto camera_alloc = ctx.AllocateTransient(&camera, sizeof(camera), alignof(GridCameraGPU));

    RGColorAttachment color_att{};
    color_att.handle = color_;
    color_att.load_op = VK_ATTACHMENT_LOAD_OP_LOAD;
    color_att.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    const VkRect2D render_area{{0, 0}, *extent};
    ctx.BeginRendering(eastl::span(&color_att, 1), nullptr, render_area);

    SetViewportScissor(ctx.cmd_buffer, *extent);
    // Глубина уже проверена в шейдере по `SceneDepth`: сетка за геометрией сцены не рисуется,
    // но и сама ничего не заслоняет — отладочные линии и picking идут следом.
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE, .depth_test = false, .depth_write = false});

    // Линии полупрозрачные, цвет premultiplied: так альфа-канал буфера сцены остаётся
    // единицей (вьюпорт рисуется этой же текстурой через ImGui).
    constexpr VkBool32 blend_enable = VK_TRUE;
    vkCmdSetColorBlendEnableEXT(ctx.cmd_buffer, 0, 1, &blend_enable);
    constexpr VkColorBlendEquationEXT blend_equation{
        .srcColorBlendFactor = VK_BLEND_FACTOR_ONE,
        .dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .colorBlendOp = VK_BLEND_OP_ADD,
        .srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE,
        .dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .alphaBlendOp = VK_BLEND_OP_ADD,
    };
    vkCmdSetColorBlendEquationEXT(ctx.cmd_buffer, 0, 1, &blend_equation);

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    constexpr uint32_t kMaterialSet = static_cast<uint32_t>(BindingScope::Material);
    if (shader->descriptor_set_layouts.size() > kMaterialSet && material_->descriptor_set != VK_NULL_HANDLE) {
        vkCmdBindDescriptorSets(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, kMaterialSet, 1,
                                &material_->descriptor_set, 0, nullptr);
    }

    GridPushConstants pc{.camera = camera_alloc.bda_address,
                         .screen_width = static_cast<float>(extent->width),
                         .screen_height = static_cast<float>(extent->height),
                         .cell_size = cell_size,
                         .min_pixels_between_cells = min_pixels_between_cells,
                         .grid_size = grid_size,
                         ._pad = 0.0f};

    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(GridPushConstants), &pc);

    // Три вершины полноэкранного треугольника, буферов нет.
    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);

    ctx.EndRendering();
}

}  // namespace tryeditor
