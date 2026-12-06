#include "editor/render/ImGuiPass.hpp"

#include <cstring>
#include <imgui_impl_sdl3.h>
#include <imgui_impl_vulkan.h>

#include "editor/render/EditorRender.hpp"
#include "engine/core/Assert.hpp"
#include "engine/core/Engine.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/graphics/VulkanSwapchain.hpp"
#include "engine/platform/InputService.hpp"

namespace tryeditor {

namespace {

// Бэкенд ImGui по умолчанию молча глотает VkResult: ошибка выделения дескриптора
// выглядит как VK_NULL_HANDLE в наборе и падение драйвера. Пусть хотя бы попадает в лог.
void LogVkResult(VkResult err) {
    if (err != VK_SUCCESS)
        LogError("ImGui Vulkan backend: VkResult {}", static_cast<int>(err));
}

//! Запасной экран, пока контекста скриптов нет (первая загрузка) или он перекомпилируется.
//! Интерфейс редактора сам написан на daslang, поэтому без этого окно осталось бы пустым.
bool DrawScriptStatusOverlay(tryengine::core::ScriptSystem& script) {
    const bool failed = script.IsFailed();
    const bool compiling = script.IsCompiling();
    if (!failed && !compiling)
        return false;

    bool retry_requested = false;

    ImGuiViewport* viewport = ImGui::GetMainViewport();
    ImGui::SetNextWindowPos(viewport->GetCenter(), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowBgAlpha(0.94f);
    const ImGuiWindowFlags flags = ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoSavedSettings |
                                   ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoMove |
                                   ImGuiWindowFlags_NoNav | ImGuiWindowFlags_NoFocusOnAppearing;

    if (ImGui::Begin("##script-status", nullptr, flags)) {
        if (compiling) {
            const int dots = static_cast<int>(ImGui::GetTime() * 2.0) % 3 + 1;
            ImGui::TextUnformatted("Compiling scripts");
            ImGui::SameLine();
            ImGui::TextUnformatted(dots == 1 ? "." : dots == 2 ? ".." : "...");
        } else {
            ImGui::TextColored(ImVec4(1.0f, 0.35f, 0.3f, 1.0f), "Script compilation failed");
            const eastl::string& error = script.LastError();
            if (!error.empty()) {
                char buffer[4001];
                const size_t length = error.size() < 4000 ? error.size() : 4000;
                std::memcpy(buffer, error.data(), length);
                buffer[length] = '\0';
                ImGui::PushTextWrapPos(ImGui::GetFontSize() * 48.0f);
                ImGui::TextUnformatted(buffer);
                ImGui::PopTextWrapPos();
            }
            if (ImGui::Button("Retry (F5)"))
                retry_requested = true;
        }
    }
    ImGui::End();
    return retry_requested;
}

}  // namespace

ImGuiPass::ImGuiPass(tryengine::graphics::RenderGraph& rg, tryengine::graphics::VulkanDevice& device,
                     tryengine::graphics::VulkanSwapchain& swapchain)
    : rg_(rg), device_(device), swapchain_(swapchain) {
    IMGUI_CHECKVERSION();
    ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.IniFilename = "editor/imgui.ini";
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard | ImGuiConfigFlags_DockingEnable;

    ImGui::StyleColorsDark();
    ImGui_ImplSDL3_InitForVulkan(device.GetWindow());

    // Platform windows are what lets a panel be dragged outside the main SDL window, e.g. onto
    // another monitor. The SDL3 backend can only create them when it can read the global mouse
    // position: it does that on X11 and not on Wayland. The editor starts under XWayland when
    // the session offers it (see EditorApp::Init); on a Wayland-only box the flag stays off,
    // because `UpdatePlatformWindows` would call a null platform handler.
    if ((io.BackendFlags & ImGuiBackendFlags_PlatformHasViewports) != 0) {
        io.ConfigFlags |= ImGuiConfigFlags_ViewportsEnable;
    } else {
        LogWarn("ImGui multi-viewport is unavailable: the SDL3 backend cannot create platform windows on '{}'",
                SDL_GetCurrentVideoDriver());
    }

    // 1. Создание дескрипторного пула для ImGui
    VkDescriptorPoolSize pool_sizes[] = {
        {VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, 64},
    };
    VkDescriptorPoolCreateInfo pool_info{VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO};
    pool_info.flags = VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT;
    pool_info.maxSets = 64;
    pool_info.poolSizeCount = 1;
    pool_info.pPoolSizes = pool_sizes;

    TRY_CHECK(vkCreateDescriptorPool(device.GetDevice(), &pool_info, nullptr, &descriptor_pool_) == VK_SUCCESS,
              "Не удалось создать VkDescriptorPool для ImGuiPass");

    // 2. Инициализация Vulkan-бэкенда ImGui
    VkFormat swap_format = swapchain.GetImageFormat();

    ImGui_ImplVulkan_InitInfo init_info{};
    init_info.ApiVersion = VK_API_VERSION_1_4;
    init_info.Instance = device.GetInstance();
    init_info.PhysicalDevice = device.GetPhysicalDevice();
    init_info.Device = device.GetDevice();
    init_info.QueueFamily = device.GetGraphicsQueueFamily();
    init_info.Queue = device.GetGraphicsQueue();
    init_info.DescriptorPool = descriptor_pool_;
    init_info.MinImageCount = 2;
    init_info.ImageCount = static_cast<uint32_t>(swapchain.GetImages().size());
    init_info.UseDynamicRendering = true;

    VkPipelineRenderingCreateInfo rendering_info{VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO};
    rendering_info.colorAttachmentCount = 1;
    rendering_info.pColorAttachmentFormats = &swap_format;

    init_info.PipelineInfoMain.PipelineRenderingCreateInfo = rendering_info;
    init_info.PipelineInfoMain.MSAASamples = VK_SAMPLE_COUNT_1_BIT;
    // Secondary viewports get their own swapchain and pipeline from the backend; the surface
    // format is picked when the window is created, so only the sample count is fixed here.
    init_info.PipelineInfoForViewports.MSAASamples = VK_SAMPLE_COUNT_1_BIT;
    init_info.CheckVkResultFn = LogVkResult;

    ImGui_ImplVulkan_LoadFunctions(
        VK_API_VERSION_1_4,
        [](const char* function_name, void* user_data) {
            return vkGetInstanceProcAddr(static_cast<VkInstance>(user_data), function_name);
        },
        device.GetInstance());

    ImGui_ImplVulkan_Init(&init_info);

    // 3. Создание сэмплера для ImGui::Image
    VkSamplerCreateInfo sampler_info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    sampler_info.magFilter = VK_FILTER_LINEAR;
    sampler_info.minFilter = VK_FILTER_LINEAR;
    sampler_info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_LINEAR;
    sampler_info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sampler_info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    sampler_info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;

    TRY_CHECK(vkCreateSampler(device.GetDevice(), &sampler_info, nullptr, &sampler_) == VK_SUCCESS,
              "Не удалось создать VkSampler для ImGuiPass");
}

ImGuiPass::~ImGuiPass() {
    vkDeviceWaitIdle(device_.GetDevice());

    ClearTextureCache();

    if (sampler_)
        vkDestroySampler(device_.GetDevice(), sampler_, nullptr);

    ImGui_ImplVulkan_Shutdown();
    ImGui_ImplSDL3_Shutdown();
    ImGui::DestroyContext();

    if (descriptor_pool_)
        vkDestroyDescriptorPool(device_.GetDevice(), descriptor_pool_, nullptr);
}

void ImGuiPass::Setup(tryengine::graphics::RenderGraphBuilder& builder) {
    data_.game_scene_color =
        builder.Read(tryengine::graphics::At(tryengine::graphics::RGTag_v<"ForwardColor">, EditorRender::kGameScope),
                     tryengine::graphics::RGUsageHint::ShaderRead);
    data_.editor_scene_color =
        builder.Read(tryengine::graphics::At(tryengine::graphics::RGTag_v<"ForwardColor">, EditorRender::kEditorScope),
                     tryengine::graphics::RGUsageHint::ShaderRead);
    data_.swapchain_target =
        builder.Write(tryengine::graphics::At(tryengine::graphics::RGTag_v<"Swapchain">, EditorRender::kEditorScope),
                      tryengine::graphics::RGUsageHint::ColorAttachment);

    builder.MarkSideEffect();
}

void ImGuiPass::Collect(tryengine::graphics::CollectContext& ctx) {
    // Счётчик нужен, чтобы понять, когда GPU гарантированно закончил с наборами,
    // которые мы сняли с вьюпорта (см. PurgeRetiredDescriptorSets).
    ++frame_number_;
    PurgeRetiredDescriptorSets();

    ImGui_ImplVulkan_NewFrame();
    ImGui_ImplSDL3_NewFrame();

    // Игра захватила курсор (SDL relative mode): указателя нет, но бэкенд всё равно
    // передаёт ImGui относительное движение, и панели «наводятся» под скрытым курсором.
    // NoMouse выключает наведение, попадания и фокус по клику, пока курсор у игры.
    auto* input = ctx.engine.TryGet<tryengine::platform::InputService>();
    const bool pointer_captured = input != nullptr && input->IsRelativeMouseMode();
    ImGuiIO& io = ImGui::GetIO();
    if (pointer_captured) {
        io.ConfigFlags |= ImGuiConfigFlags_NoMouse;
    } else {
        io.ConfigFlags &= ~ImGuiConfigFlags_NoMouse;
        // Выход из захвата: последнее событие движения пришло ещё в relative mode, а новый
        // указатель появится только после первого движения. Ставим позицию сразу, чтобы
        // панель реагировала на клик без предварительного шевеления мышью.
        if (pointer_captured_ && SDL_GetKeyboardFocus() != nullptr) {
            float mouse_x = 0.0f;
            float mouse_y = 0.0f;
            SDL_GetMouseState(&mouse_x, &mouse_y);
            io.AddMousePosEvent(mouse_x, mouse_y);
        }
    }
    pointer_captured_ = pointer_captured;

    ImGui::NewFrame();

    auto& script = ctx.engine.Get<tryengine::core::ScriptSystem>();
    if (script.IsReady())
        script.InvokeFunctionSafe<"DrawEditor">();
    else if (DrawScriptStatusOverlay(script))
        script.RetryMainScriptAsync();

    ImGui::Render();
}

void ImGuiPass::Execute(tryengine::graphics::RGExecuteContext& ctx) {
    ImDrawData* draw_data = ImGui::GetDrawData();
    if (!draw_data || draw_data->CmdListsCount == 0)
        return;

    VkExtent2D swap_extent = swapchain_.GetExtent();

    tryengine::graphics::RGColorAttachment color_att{};
    color_att.handle = data_.swapchain_target;
    color_att.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    color_att.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    color_att.clear_value = {{{0.0f, 0.0f, 0.0f, 1.0f}}};

    VkRect2D render_area{{0, 0}, swap_extent};

    ctx.BeginRendering(eastl::span(&color_att, 1), nullptr, render_area, 1);
    ImGui_ImplVulkan_RenderDrawData(draw_data, ctx.cmd_buffer);
    ctx.EndRendering();
}

VkDescriptorSet ImGuiPass::GetTexture(tryengine::graphics::ScopeId scope, tryengine::graphics::RGTag tag) {
    auto viewport_handle = rg_.GetBlackboard().Get(scope, tag);

    VkImageView view = rg_.GetPhysicalImageView(viewport_handle);

    if (!view)
        return VK_NULL_HANDLE;

    const tryengine::graphics::RGTagKey key = tryengine::graphics::MakeTagKey(scope, tag);
    auto it = viewport_textures_.find(key);
    const VkDescriptorSet previous_set = it != viewport_textures_.end() ? it->second.set : VK_NULL_HANDLE;

    // Пока view тот же, набор переиспользуется: AddTexture на каждый кадр исчерпал бы пул.
    if (it != viewport_textures_.end() && it->second.set != VK_NULL_HANDLE && it->second.view == view)
        return it->second.set;

    VkDescriptorSet set = ImGui_ImplVulkan_AddTexture(sampler_, view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (set == VK_NULL_HANDLE) {
        // Бэкенд ImGui в этом случае всё равно вызовет vkUpdateDescriptorSets с
        // VK_NULL_HANDLE в dstSet. Держим прошлый набор, чтобы панель не пропала.
        LogError("ImGuiPass: пул дескрипторов исчерпан, текстура вьюпорта (scope {}, tag {}) не обновлена", scope, tag);
        return previous_set;
    }

    if (it != viewport_textures_.end()) {
        RetireDescriptorSet(it->second.set);
        it->second = ViewportTexture{view, set};
    } else {
        viewport_textures_.emplace(key, ViewportTexture{view, set});
    }
    return set;
}

void ImGuiPass::RetireDescriptorSet(VkDescriptorSet set) {
    if (set != VK_NULL_HANDLE)
        retired_sets_.push_back(RetiredTextureSet{set, frame_number_});
}

void ImGuiPass::PurgeRetiredDescriptorSets() {
    // Снятый набор мог попасть в command buffer прошлых кадров, поэтому освобождаем его
    // только когда кадры, которые могли его использовать, гарантированно завершены GPU.
    size_t write = 0;
    for (size_t read = 0; read < retired_sets_.size(); ++read) {
        const RetiredTextureSet& entry = retired_sets_[read];
        if (frame_number_ - entry.retired_frame >= tryengine::graphics::kMaxFramesInFlight) {
            ImGui_ImplVulkan_RemoveTexture(entry.set);
            continue;
        }
        if (write != read)
            retired_sets_[write] = entry;
        ++write;
    }
    retired_sets_.resize(write);
}

VkDescriptorSet ImGuiPass::GetGameViewportTexture() {
    return GetTexture(EditorRender::kGameScope, tryengine::graphics::RGTag_v<"ForwardColor">);
}

VkDescriptorSet ImGuiPass::GetEditorViewportTexture() {
    return GetTexture(EditorRender::kEditorScope, tryengine::graphics::RGTag_v<"ForwardColor">);
}

VkDescriptorSet ImGuiPass::GetAssetTexture(uint64_t guid, VkImageView view, VkSampler sampler) {
    if (view == VK_NULL_HANDLE)
        return VK_NULL_HANDLE;

    auto it = asset_textures_.find(guid);
    if (it != asset_textures_.end() && it->second.set != VK_NULL_HANDLE && it->second.view == view)
        return it->second.set;

    const VkDescriptorSet previous_set = it != asset_textures_.end() ? it->second.set : VK_NULL_HANDLE;

    // The ImGui pool holds 64 sets in total and viewport textures share it. Asset previews
    // live as long as the material panel is open, so keep only a handful and let the rest
    // go through the normal retired-set path; the next request recreates them.
    constexpr size_t kMaxAssetPreviews = 16;
    if (it == asset_textures_.end() && asset_textures_.size() >= kMaxAssetPreviews) {
        auto victim = asset_textures_.begin();
        RetireDescriptorSet(victim->second.set);
        asset_textures_.erase(victim);
    }

    VkDescriptorSet set = ImGui_ImplVulkan_AddTexture(sampler, view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (set == VK_NULL_HANDLE) {
        LogError("ImGuiPass: пул дескрипторов исчерпан, превью текстуры {} не обновлено", guid);
        return previous_set;
    }

    if (it != asset_textures_.end()) {
        RetireDescriptorSet(it->second.set);
        it->second = AssetTexture{view, set};
    } else {
        asset_textures_.emplace(guid, AssetTexture{view, set});
    }
    return set;
}

void ImGuiPass::ClearTextureCache() {
    device_.WaitIdle();
    for (auto& entry : viewport_textures_)
        if (entry.second.set)
            ImGui_ImplVulkan_RemoveTexture(entry.second.set);
    viewport_textures_.clear();
    for (auto& entry : asset_textures_)
        if (entry.second.set)
            ImGui_ImplVulkan_RemoveTexture(entry.second.set);
    asset_textures_.clear();
    for (const auto& entry : retired_sets_)
        if (entry.set)
            ImGui_ImplVulkan_RemoveTexture(entry.set);
    retired_sets_.clear();
    LogInfo("ImGuiPass: ClearTextureCache");
}

}  // namespace tryeditor