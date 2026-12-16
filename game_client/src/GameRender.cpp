#include "GameRender.hpp"

#include "engine/core/Engine.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/graphics/BlitPass.hpp"
#include "engine/graphics/BloomPass.hpp"
#include "engine/graphics/CloudCompositePass.hpp"
#include "engine/graphics/CloudPass.hpp"
#include "engine/graphics/CsmPass.hpp"
#include "engine/graphics/DepthPrepass.hpp"
#include "engine/graphics/OpaquePass.hpp"
#include "engine/graphics/PresentPass.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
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

namespace trygame {

constexpr uint32_t kMainScope = 1;

GameRender::GameRender(tryengine::graphics::VulkanDevice& device, tryengine::graphics::RenderGraph& render_graph,
                       tryengine::graphics::VulkanSwapchain& swapchain, tryengine::graphics::FrameSync& frame_sync)
    : rg_(render_graph), swapchain_(swapchain), frame_sync_(frame_sync) {
    rg_.AddNode<tryengine::graphics::TlasPass>(kMainScope);
    // The sun's cascades go before anything that shades: the material compares against them
    // and the shadow map must be final by then.
    rg_.AddNode<tryengine::graphics::CsmPass>(kMainScope);
    // Depth and world normals are final before anything is shaded: SSAO needs the
    // pair, and the opaque pass only shades the pixels this pass already owns.
    rg_.AddNode<tryengine::graphics::DepthPrepass>(kMainScope);
    rg_.AddNode<tryengine::graphics::SsaoPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::SsaoBlurPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::SkyEnvironmentPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::OpaquePass>(kMainScope);
    // The sky is the background of the scene colour: it goes right after the pass that owns
    // that colour/depth pair, and before the UI overlay.
    rg_.AddNode<tryengine::graphics::CloudPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::SkyPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::CloudCompositePass>(kMainScope);
    // TAA resolves the HDR scene before the tone map. With TAA off it is a no-op and the
    // tone map reads `SceneColor` directly, so the off path pays nothing.
    rg_.AddNode<tryengine::graphics::TaaPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::BloomDownsamplePass>(kMainScope);
    rg_.AddNode<tryengine::graphics::BloomPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::TonemapPass>(kMainScope);
    // Everything that writes the scene colour in this scope leaves motion vectors, so the
    // upscaler may keep a history of it.
    rg_.AddNode<tryengine::graphics::UpscalePass>(kMainScope);
    // Overlay over the scene colour; BlitPass copies the composited image to the swapchain.
    rg_.AddNode<tryengine::graphics::UiPass>(kMainScope, kMainScope);
    rg_.AddNode<tryengine::graphics::BlitPass>(kMainScope);
    rg_.AddNode<tryengine::graphics::PresentPass>(kMainScope);
}

GameRender::~GameRender() {
    rg_.GetDevice().WaitIdle();
}

void GameRender::RecreateSwapchain(int w, int h, const tryengine::graphics::VulkanDevice& device) const {
    device.WaitIdle();

    if (w == 0 || h == 0)
        return;

    swapchain_.Recreate(static_cast<uint32_t>(w), static_cast<uint32_t>(h), swapchain_.IsVsync());
}

void GameRender::Render(tryengine::core::Engine& engine, tryengine::graphics::VulkanDevice& device) {
    int w = 0, h = 0;
    SDL_GetWindowSizeInPixels(device.GetWindow(), &w, &h);

    if (w == 0 || h == 0)
        return;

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
    // Terrain chunks and other generated meshes staged during this update are copied on this
    // frame's command buffer: one submit, no fence wait, and the TLAS below sees their BLAS.
    if (auto* procedural = engine.TryGet<tryengine::graphics::ProceduralMeshCache>())
        procedural->RecordPendingUploads(cmd);

    ImportSwapchain(image_index);

    auto& script = engine.Get<tryengine::core::ScriptSystem>();

    VkExtent2D game_viewport{static_cast<uint32_t>(w), static_cast<uint32_t>(h)};

    if (game_viewport.width != last_viewport_size_.width || game_viewport.height != last_viewport_size_.height) {
        rg_.Invalidate();
        last_viewport_size_ = game_viewport;
    }

    auto camera_res = script.SimpleReturnUnsafe<"GetGameCamera", tryengine::graphics::CameraData*>(
        das::float2(game_viewport.width, game_viewport.height));
    tryengine::graphics::CameraData cam_data{};
    if (camera_res.has_value() && *camera_res != nullptr)
        cam_data = *(*camera_res);

    // Апскейл: сцена рисуется в меньшем разрешении, композит растягивает её в вьюпорт.
    auto& render_settings = engine.Get<tryengine::graphics::RenderSettings>();
    // Экспозиция приходит из сцены, поле настроек — транспорт для тонмаппинга.
    auto look_res = script.SimpleReturnUnsafe<"GetSceneSettings", tryengine::graphics::SceneSettingsData*>();
    if (look_res.has_value() && *look_res != nullptr) {
        render_settings.exposure = (*look_res)->exposure;
        render_settings.ssao = (*look_res)->ssao != 0;
        render_settings.ssao_radius = (*look_res)->ssao_radius;
        render_settings.ssao_intensity = (*look_res)->ssao_intensity;
        // The Standard material's traced shadow needs the ray query; without it the map is
        // the only path, so an authored ray becomes a map instead of no shadow at all.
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
    // Sky, weather and aurora of the scene; the same block reaches the sky pass, the
    // material ambient and the ray tracer. It also carries the clock the aurora moves on.
    auto sky_res = script.SimpleReturnUnsafe<"GetSkySettings", tryengine::graphics::SkySettings*>();
    if (sky_res.has_value() && *sky_res != nullptr)
        render_settings.sky = *(*sky_res);
    if (render_settings.version != last_settings_version_) {
        last_settings_version_ = render_settings.version;
        rg_.Invalidate();
    }
    rg_.GetCPUBlackboard().Put(kMainScope, tryengine::graphics::RGTag_v<"ViewportSize">, game_viewport);
    rg_.GetCPUBlackboard().Put(kMainScope, tryengine::graphics::RGTag_v<"RenderSize">,
                               tryengine::graphics::RenderExtent(game_viewport, render_settings));
    rg_.GetCPUBlackboard().Put(kMainScope, tryengine::graphics::RGTag_v<"Camera">, cam_data);

    {
        TRY_PROFILE_SCOPE("Render.Graph");
        rg_.Collect(engine);
        rg_.Compile();
        rg_.Execute(cmd);
    }

    if (!frame_sync_.EndFrameAndPresent(device, swapchain_, image_index))
        RecreateSwapchain(w, h, device);
}

void GameRender::ImportSwapchain(uint32_t image_index) const {
    const VkExtent2D swap_extent = swapchain_.GetExtent();
    const tryengine::graphics::RGTextureDesc swap_desc{.width = swap_extent.width,
                                                       .height = swap_extent.height,
                                                       .layers = 1,
                                                       .mips = 1,
                                                       .format = swapchain_.GetImageFormat(),
                                                       .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                                                       .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                                                       .debug_name = "SwapchainTexture"};

    rg_.ImportExternalTexture(kMainScope, tryengine::graphics::RGTag_v<"Swapchain">,
                              swapchain_.GetImages()[image_index], swapchain_.GetImageViews()[image_index], swap_desc,
                              VK_IMAGE_LAYOUT_UNDEFINED);
}

}  // namespace trygame