#include "engine/graphics/TonemapPass.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! Mirror of TonemapPushConstants in Tonemap.slang.
struct TonemapPushConstants {
    float exposure;
    //! 1 when the bloom target is bound, 0 when the frame has none. The material always holds a
    //! descriptor for `bloom_map` (the default white texture fills the gap), so the multiply in
    //! the shader is what turns that placeholder into "no glow".
    float bloom;
    float _pad[2] = {0.0f, 0.0f};
};

static_assert(sizeof(TonemapPushConstants) == 16, "TonemapPushConstants must match Tonemap.slang");

}  // namespace

TonemapPass::~TonemapPass() = default;

void TonemapPass::Collect(CollectContext& ctx) {
    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    // Ноль или отрицательное значение сделало бы кадр чёрным независимо от сцены.
    const float authored = settings != nullptr ? settings->exposure : 1.0f;
    exposure_ = authored > 0.05f ? (authored < 16.0f ? authored : 16.0f) : 0.05f;
    // TAA идёт до тонмаппинга и оставляет вместо сцены HDR-разрешение. Флаг кладёт `TaaPass`
    // в том же scope; порядок `AddNode` — контракт, а без пасса флаг отсутствует и сцена
    // читается напрямую.
    const auto* taa = ctx.cpu_bb.GetAs<bool>(RGTag_v<"TaaResolved">);
    taa_input_ = taa != nullptr && *taa;
    // Устройство живёт в графе: `VulkanDevice` — не система движка, и в реестре его нет.
    device_ = &ctx.graph.GetDevice();

    if (load_requested_)
        return;
    load_requested_ = true;

    auto& resources = ctx.engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kTonemapShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "Tonemap: shader {} is not registered", kTonemapShaderGuid);
        return;
    }
    shader_ = eastl::move(*shader);
}

void TonemapPass::Setup(RenderGraphBuilder& builder) {
    const auto* extent = builder.GetCPUBlackboard().GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    if (extent == nullptr || extent->width == 0 || extent->height == 0)
        return;

    // Вход — сцена в разрешении рендера: тональная компрессия идёт до апскейла, иначе
    // апскейлер получил бы линейную картинку с пересветами, то есть не то, на чём обучен.
    // С включённым TAA это уже разрешённый кадр, но всё ещё HDR: кривая применяется после
    // временного блендинга, а не до него.
    if (taa_input_)
        color_ = builder.Read(RGTag_v<"TaaColor">, RGUsageHint::ShaderRead);
    else
        color_ = builder.Read(RGTag_v<"SceneColor">, RGUsageHint::ShaderRead);

    // The glow of this frame, already in exposed units and with its own intensity applied.
    // `BloomPass` runs before this pass in every scope; its target is a quarter of the frame.
    bloom_ = builder.Read(RGTag_v<"BloomTexture">, RGUsageHint::ShaderRead);

    RGTextureDesc desc{
        .width = extent->width,
        .height = extent->height,
        .layers = 1,
        .mips = 1,
        .format = VK_FORMAT_R8G8B8A8_UNORM,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
        .debug_name = "DisplayColor"};
    display_ = builder.Write(builder.CreateTexture("DisplayColor", desc), RGUsageHint::ColorAttachment);
    builder.Export(RGTag_v<"DisplayColor">, display_);
}

void TonemapPass::BindSource(VulkanDevice& device, VkImageView view, VkImageView bloom) {
    const auto* binding = shader_->reflection.FindBinding("albedo_map");
    if (binding == nullptr) {
        LogError(LogCategory::Graphics, "Tonemap: the shader has no 'albedo_map' binding");
        return;
    }

    auto created = eastl::make_unique<Material>(shader_);
    created->SetDefaultTexture(device.GetDefaultWhiteTexture().view, device.GetDefaultWhiteTexture().sampler);
    created->InitGpuResources(device.GetDevice(), device.GetPhysicalDevice());
    // Сэмплер белой текстуры — линейный и с зажимом: вход и выход совпадают по размеру,
    // так что фильтрация тут ничего не сглаживает, а второй сэмплер был бы лишним объектом.
    // Сияние читается им же: его таргет вчетверо мельче кадра, и билинейная выборка — то,
    // что растягивает его обратно без ступенек.
    created->SetRawTexture(binding->binding, view, device.GetDefaultWhiteTexture().sampler);
    if (const auto* bloom_binding = shader_->reflection.FindBinding("bloom_map");
        bloom_binding != nullptr && bloom != VK_NULL_HANDLE) {
        created->SetRawTexture(bloom_binding->binding, bloom, device.GetDefaultWhiteTexture().sampler);
    }
    created->FinalizeDescriptors();

    material_ = eastl::move(created);
    source_view_ = view;
    bloom_view_ = bloom;
}

void TonemapPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    if (!shader || device_ == nullptr)
        return;

    const VkImageView source = ctx.GetImageView(color_);
    const VkImageView bloom = ctx.GetImageView(bloom_);
    const RGTextureDesc& desc = ctx.GetTextureDesc(display_);
    if (source == VK_NULL_HANDLE || desc.width == 0 || desc.height == 0)
        return;

    if (source_view_ != source || bloom_view_ != bloom || !material_)
        BindSource(*device_, source, bloom);
    if (!material_)
        return;

    RGColorAttachment attachment{};
    attachment.handle = display_;
    // Весь таргет переписывается полноэкранным треугольником, старое содержимое не нужно.
    attachment.load_op = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;

    const VkRect2D area{{0, 0}, {desc.width, desc.height}};
    ctx.BeginRendering({&attachment, 1}, nullptr, area);
    SetViewportScissor(ctx.cmd_buffer, {desc.width, desc.height});
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE, .depth_test = false, .depth_write = false});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    constexpr uint32_t kMaterialSet = static_cast<uint32_t>(BindingScope::Material);
    if (shader->descriptor_set_layouts.size() > kMaterialSet && material_->descriptor_set != VK_NULL_HANDLE) {
        vkCmdBindDescriptorSets(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, kMaterialSet, 1,
                                &material_->descriptor_set, 0, nullptr);
    }

    const TonemapPushConstants pc{.exposure = exposure_, .bloom = bloom_view_ != VK_NULL_HANDLE ? 1.0f : 0.0f};
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(TonemapPushConstants), &pc);

    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);
    ctx.EndRendering();
}

}  // namespace tryengine::graphics
