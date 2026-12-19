#include "editor/render/EditorRender.hpp"

#include "editor/render/DebugPass.hpp"
#include "editor/render/GizmoPass.hpp"
#include "editor/render/GridPass.hpp"
#include "editor/render/ImGuiPass.hpp"
#include "editor/render/PickingPass.hpp"
#include "engine/core/Assert.hpp"
#include "engine/core/Engine.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/graphics/BloomPass.hpp"
#include "engine/graphics/CloudCompositePass.hpp"
#include "engine/graphics/CloudPass.hpp"
#include "engine/graphics/CsmPass.hpp"
#include "engine/graphics/DepthPrepass.hpp"
#include "engine/graphics/OpaquePass.hpp"
#include "engine/graphics/PresentPass.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
#include "engine/graphics/RayTracePass.hpp"
#include "engine/graphics/RenderFeatures.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/SkyEnvironmentPass.hpp"
#include "engine/graphics/SkyPass.hpp"
#include "engine/graphics/SsaoPass.hpp"
#include "engine/graphics/TaaPass.hpp"
#include "engine/graphics/TlasPass.hpp"
#include "engine/graphics/TonemapPass.hpp"
#include "engine/graphics/UiPass.hpp"
#include "engine/graphics/UpscalePass.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryeditor {

namespace {

// Размер панели приходит из скрипта. Свёрнутый или слишком узкий док отдаёт неположительный
// content region; приведение отрицательного float к uint32_t заворачивалось в ~4e9, граф
// пытался выделить гигантские текстуры, а пассы падали следом. Держим настоящий небольшой
// экстент: 1 для мусора и потолок, который заведомо больше любого монитора.
uint32_t SanitizeViewportExtent(float value) {
    constexpr float kMaxViewportExtent = 8192.0f;
    if (!(value >= 1.0f))  // also rejects NaN
        return 1;
    return static_cast<uint32_t>(value > kMaxViewportExtent ? kMaxViewportExtent : value);
}

}  // namespace

// TODO: Задержка инвалидации (Debouncing / Resize End)
// Во время взаимодействия с GUI (когда пользователь зажал зажатый края окна и тянет его):
// Во время драга не пересоздавать текстуры сцены каждый кадр, а растягивать имеющуюся текстуру через UV в ImGui.
// Инвалидировать граф и создавать физические ресурсы нового размера только тогда, когда пользователь отпустил мышь

EditorRender::EditorRender(tryengine::core::Engine& engine, tryengine::graphics::VulkanDevice& device,
                           tryengine::graphics::RenderGraph& render_graph,
                           tryengine::graphics::VulkanSwapchain& swapchain, tryengine::graphics::FrameSync& frame_sync)
    : rg_(render_graph), swapchain_(swapchain), frame_sync_(frame_sync) {
    auto deb_shader =
        engine.Get<tryengine::resources::ResourceManager>().Get<tryengine::graphics::Shader>(10245112668937909950ULL);
    TRY_ASSERT(deb_shader.has_value(), "Нет шейдера debug");

    auto pick_shader =
        engine.Get<tryengine::resources::ResourceManager>().Get<tryengine::graphics::Shader>(4250482409988402633ULL);
    TRY_ASSERT(pick_shader.has_value(), "Нет шейдера picking");

    auto grid_shader =
        engine.Get<tryengine::resources::ResourceManager>().Get<tryengine::graphics::Shader>(6143497954727599506ULL);
    TRY_ASSERT(grid_shader.has_value(), "Нет шейдера grid");

    auto gizmo_shader =
        engine.Get<tryengine::resources::ResourceManager>().Get<tryengine::graphics::Shader>(6337896318201644930ULL);
    TRY_ASSERT(gizmo_shader.has_value(), "Нет шейдера gizmo");

    rg_.AddNode<ImGuiPass>(kEditorScope, rg_, device, swapchain);
    // The acceleration structure is built once per frame, before the draws that bind it; it
    // is a node of its own so its price is not folded into `Opaque`.
    rg_.AddNode<tryengine::graphics::TlasPass>(kEditorScope);
    // The sun's cascades go before anything that shades: the material compares against them
    // and the shadow map must be final by then.
    rg_.AddNode<tryengine::graphics::CsmPass>(kEditorScope);
    // Depth and world normals are final before anything is shaded: SSAO needs the
    // pair, and the opaque pass only shades the pixels this pass already owns.
    rg_.AddNode<tryengine::graphics::DepthPrepass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::SsaoPass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::SsaoBlurPass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::SkyEnvironmentPass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::OpaquePass>(kEditorScope);
    // Небо — фон SceneColor/SceneDepth этого scope: сразу после пасса, которому принадлежит
    // эта пара, и до оверлеев.
    rg_.AddNode<tryengine::graphics::CloudPass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::SkyPass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::CloudCompositePass>(kEditorScope);
    // TAA resolves the HDR scene before the tone map; without it the pass is a no-op and
    // `TonemapPass` reads `SceneColor` directly. The node is always here so the graph order
    // (and the `TaaResolved` flag it publishes) does not depend on the menu.
    rg_.AddNode<tryengine::graphics::TaaPass>(kEditorScope);
    // Сияние читает уже разрешённый HDR и добавляется тонмаппингом: кривая должна видеть кадр
    // вместе с ореолом, иначе пересвет обрезается до того, как успел растенься.
    rg_.AddNode<tryengine::graphics::BloomDownsamplePass>(kEditorScope);
    rg_.AddNode<tryengine::graphics::BloomPass>(kEditorScope);
    // Сцена HDR-ная: тонмаппинг сводит её к дисплею до апскейла и оверлеев — те пишут
    // авторские цвета и не должны проходить через кривую.
    rg_.AddNode<tryengine::graphics::TonemapPass>(kEditorScope);
    // Вьюпорт редактора — тоже временной scope: непрозрачный проход и небо пишут векторы
    // движения, а модель DLSS применяется к нему так же, как к игровому кадру. Оверлеи
    // регистрируются ниже и пишут уже `ForwardColor`: они векторов не оставляют и прошли бы
    // через историю размазанными. Порядок `AddNode` здесь и есть порядок записи.
    rg_.AddNode<tryengine::graphics::UpscalePass>(kEditorScope, 1);
    // Сетка живёт в целевом разрешении и проверяет окклюзию по `SceneDepth` сцены сама:
    // depth-тест на аттачменте здесь невозможен, глубина нарисована в разрешении рендера.
    rg_.AddNode<GridPass>(kEditorScope, *grid_shader);
    rg_.AddNode<tryengine::graphics::TlasPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::CsmPass>(kGameScope);
    // Depth and world normals are final before anything is shaded: SSAO needs the
    // pair, and the opaque pass only shades the pixels this pass already owns.
    rg_.AddNode<tryengine::graphics::DepthPrepass>(kGameScope);
    rg_.AddNode<tryengine::graphics::SsaoPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::SsaoBlurPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::SkyEnvironmentPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::OpaquePass>(kGameScope);
    rg_.AddNode<tryengine::graphics::CloudPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::SkyPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::CloudCompositePass>(kGameScope);
    // Тот же проход и в игровом scope: вьюпорт и игра обязаны показывать одну картинку.
    rg_.AddNode<tryengine::graphics::TaaPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::BloomDownsamplePass>(kGameScope);
    rg_.AddNode<tryengine::graphics::BloomPass>(kGameScope);
    rg_.AddNode<tryengine::graphics::TonemapPass>(kGameScope);
    // The game view is the temporal scope too; its own NGX feature keeps the history apart
    // from the scene view's.
    rg_.AddNode<tryengine::graphics::UpscalePass>(kGameScope);
    // The game UI composites into the game-scope scene colour: the SceneGameView image shows it,
    // and ImGuiPass reads ForwardColor after this node. Register it right after its producer.
    rg_.AddNode<tryengine::graphics::UiPass>(kGameScope, kGameScope);
    rg_.AddNode<DebugPass>(kEditorScope, *deb_shader);
    // The gizmo is an overlay over the finished image: it ignores depth, so it goes after the
    // grid and debug lines and before the picking readback.
    rg_.AddNode<GizmoPass>(kEditorScope, *gizmo_shader);
    // The tracer (View -> Ray tracing) overwrites everything drawn before it, so it runs after
    // every other writer of the scene colour and before the picking readback.
    rg_.AddNode<tryengine::graphics::RayTracePass>(kEditorScope, kEditorScope);
    rg_.AddNode<PickingPass>(kEditorScope, device, *pick_shader);
    rg_.AddNode<tryengine::graphics::PresentPass>(kEditorScope);
}

EditorRender::~EditorRender() {
    rg_.GetDevice().WaitIdle();
}

void EditorRender::RecreateSwapchain(int w, int h, const tryengine::graphics::VulkanDevice& device) const {
    device.WaitIdle();

    if (w == 0 || h == 0)
        return;

    swapchain_.Recreate(static_cast<uint32_t>(w), static_cast<uint32_t>(h), swapchain_.IsVsync());
}

bool EditorRender::ApplyPendingVSync(const int width, const int height) {
    if (!vsync_pending_)
        return false;
    vsync_pending_ = false;
    if (swapchain_.IsVsync() == requested_vsync_)
        return false;
    swapchain_.Recreate(static_cast<uint32_t>(width), static_cast<uint32_t>(height), requested_vsync_);
    // Образы swapchain сменились: импорт в граф и все проходы надо пересобрать.
    rg_.Invalidate();
    return true;
}

void EditorRender::Render(tryengine::core::Engine& engine, tryengine::graphics::VulkanDevice& device,
                          PlayModeState& state) {
    int w = 0, h = 0;
    SDL_GetWindowSizeInPixels(device.GetWindow(), &w, &h);

    if (w == 0 || h == 0)
        return;

    // Переключение VSync из панели: до BeginFrame, пока ни один command buffer не пишется.
    ApplyPendingVSync(w, h);

    const VkExtent2D current_extent = swapchain_.GetExtent();
    if (static_cast<uint32_t>(w) != current_extent.width || static_cast<uint32_t>(h) != current_extent.height) {
        RecreateSwapchain(w, h, device);
        return;
    }

    uint32_t image_index = 0;
    if (!frame_sync_.BeginFrame(device, swapchain_, image_index)) {
        RecreateSwapchain(w, h, device);
        return;
    }

    const uint32_t frame_index = frame_sync_.GetCurrentFrameIndex();
    VkCommandBuffer cmd = frame_sync_.GetCurrentFrame().command_buffer;

    rg_.BeginFrame(frame_index);
    // Generated geometry staged during this update joins the frame command buffer before the
    // graph, so its copies and BLAS builds do not each submit and wait on their own.
    if (auto* procedural = engine.TryGet<tryengine::graphics::ProceduralMeshCache>())
        procedural->RecordPendingUploads(cmd);

    ImportSwapchain(image_index);

    auto& script = engine.Get<tryengine::core::ScriptSystem>();
    auto size_res = script.SimpleReturnUnsafe<"GetEditorViewportSize", das::float2>();
    VkExtent2D scene_viewport{1, 1};
    if (size_res.has_value())
        scene_viewport = {SanitizeViewportExtent(size_res->x), SanitizeViewportExtent(size_res->y)};

    if (scene_viewport.width != last_viewport_size_.width || scene_viewport.height != last_viewport_size_.height) {
        rg_.Invalidate();
        last_viewport_size_ = scene_viewport;
    }

    auto size_game_res = script.SimpleReturnUnsafe<"GetGameViewportSize", das::float2>();
    VkExtent2D scene_game_viewport{1, 1};
    if (size_game_res.has_value())
        scene_game_viewport = {SanitizeViewportExtent(size_game_res->x), SanitizeViewportExtent(size_game_res->y)};

    if (scene_game_viewport.width != last_game_viewport_size_.width ||
        scene_game_viewport.height != last_game_viewport_size_.height) {
        rg_.Invalidate();
        last_game_viewport_size_ = scene_game_viewport;
    }

    auto editor_camera_res = script.SimpleReturnUnsafe<"GetEditorCamera", tryengine::graphics::CameraData*>(
        size_res.value_or(das::float2(1, 1)));
    tryengine::graphics::CameraData cam_data{};
    if (editor_camera_res.has_value() && *editor_camera_res != nullptr)
        cam_data = *(*editor_camera_res);

    // LogInfo("x = {}, y = {}, z = {}",cam_data.position.x, cam_data.position.y, cam_data.position.z);

    auto game_camera_res = script.SimpleReturnUnsafe<"GetGameCamera", tryengine::graphics::CameraData*>(
        size_game_res.value_or(das::float2(1, 1)));
    tryengine::graphics::CameraData game_cam_data{};
    if (game_camera_res.has_value() && *game_camera_res != nullptr)
        game_cam_data = *(*game_camera_res);

    // Разрешение рендера отдельно от целевого: сцена рисуется меньше, апскейл растягивает её
    // в вьюпорт. Смена режима или качества меняет размер, а граф собран под старый, поэтому
    // версия настроек сбрасывает граф.
    auto& render_settings = engine.Get<tryengine::graphics::RenderSettings>();
    // Экспозиция — свойство сцены (компонент `SceneSettings`), а поле в настройках только
    // транспорт для тонмаппинга. Без компонента ничего не трогаем: остаётся умолчание 1.
    auto look_res = script.SimpleReturnUnsafe<"GetSceneSettings", tryengine::graphics::SceneSettingsData*>();
    if (look_res.has_value() && *look_res != nullptr) {
        render_settings.exposure = (*look_res)->exposure;
        render_settings.ssao = (*look_res)->ssao != 0;
        render_settings.ssao_radius = (*look_res)->ssao_radius;
        render_settings.ssao_intensity = (*look_res)->ssao_intensity;
        // Без ray query у материала нет трассированной тени: на такой машине карта — не
        // выбор пользователя, а единственный путь, поэтому авторский луч становится картой.
        const auto* features = engine.TryGet<tryengine::graphics::RenderFeatures>();
        const bool can_trace = features != nullptr && features->ray_tracing;
        render_settings.csm = (*look_res)->csm != 0 || !can_trace;
        render_settings.csm_distance = (*look_res)->shadow_distance;
        render_settings.bloom = (*look_res)->bloom != 0;
        render_settings.bloom_intensity = (*look_res)->bloom_intensity;
        render_settings.bloom_threshold = (*look_res)->bloom_threshold;
        render_settings.afterimage = (*look_res)->afterimage;
        render_settings.lens_flare = (*look_res)->lens_flare;
        render_settings.volumetric_light = (*look_res)->volumetric_light;
    }
    // Небо, погода и сияние: блок `Sky` сцены. Он же приносит время для анимации сияния из
    // корневого клока, поэтому читается каждый кадр и без компонента (тогда — умолчания).
    auto sky_res = script.SimpleReturnUnsafe<"GetSkySettings", tryengine::graphics::SkySettings*>();
    if (sky_res.has_value() && *sky_res != nullptr)
        render_settings.sky = *(*sky_res);
    if (render_settings.version != last_settings_version_) {
        last_settings_version_ = render_settings.version;
        rg_.Invalidate();
    }
    // Вьюпорт редактора видит выбранный апскейл так же, как игровой кадр: сцена рисуется в
    // `RenderExtent`, модель поднимает её до размера панели. Оверлеи при этом идут после
    // апскейла, поэтому остаются резкими (см. порядок пассов в конструкторе).
    const VkExtent2D render_viewport = tryengine::graphics::RenderExtent(scene_viewport, render_settings);
    const VkExtent2D render_game_viewport = tryengine::graphics::RenderExtent(scene_game_viewport, render_settings);

    rg_.GetCPUBlackboard().Put(kEditorScope, tryengine::graphics::RGTag_v<"ViewportSize">, scene_viewport);
    rg_.GetCPUBlackboard().Put(kEditorScope, tryengine::graphics::RGTag_v<"RenderSize">, render_viewport);
    rg_.GetCPUBlackboard().Put(kEditorScope, tryengine::graphics::RGTag_v<"Camera">, cam_data);

    rg_.GetCPUBlackboard().Put(kGameScope, tryengine::graphics::RGTag_v<"Camera">, game_cam_data);
    rg_.GetCPUBlackboard().Put(kGameScope, tryengine::graphics::RGTag_v<"ViewportSize">, scene_game_viewport);
    rg_.GetCPUBlackboard().Put(kGameScope, tryengine::graphics::RGTag_v<"RenderSize">, render_game_viewport);

    // Сборка, компиляция и запись графа — это та часть кадра, которая идёт между ожиданиями.
    // Внутри Execute редактор вызывает скрипт, который строит интерфейс (DrawEditor и панели),
    // поэтому дерево кадра честно показывает UI как часть записи команд.
    {
        TRY_PROFILE_SCOPE("Render.Graph");
        rg_.Collect(engine);
        rg_.Compile();
        rg_.Execute(cmd);
    }

    if (!frame_sync_.EndFrameAndPresent(device, swapchain_, image_index))
        RecreateSwapchain(w, h, device);
}

void EditorRender::ImportSwapchain(uint32_t image_index) const {
    const VkExtent2D swap_extent = swapchain_.GetExtent();
    const tryengine::graphics::RGTextureDesc swap_desc{.width = swap_extent.width,
                                                       .height = swap_extent.height,
                                                       .layers = 1,
                                                       .mips = 1,
                                                       .format = swapchain_.GetImageFormat(),
                                                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                                                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                                                       .debug_name = "SwapchainTexture"};

    rg_.ImportExternalTexture(kEditorScope, tryengine::graphics::RGTag_v<"Swapchain">,
                              swapchain_.GetImages()[image_index], swapchain_.GetImageViews()[image_index], swap_desc,
                              VK_IMAGE_LAYOUT_UNDEFINED);
}

}  // namespace tryeditor