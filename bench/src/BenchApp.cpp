#include "bench/BenchApp.hpp"

#include <cstdlib>
#include <string_view>

#include "Artifacts.hpp"
#include "GameRender.hpp"
#include "bench/BenchScriptSetup.hpp"
#include "bench/OffscreenRender.hpp"
#include "bench/OffscreenTarget.hpp"
#include "bench/VideoSink.hpp"
#include "engine/async/PollHandle.hpp"
#include "engine/core/LogFileSink.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/Dlss.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RenderFeatures.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/UiSystem.hpp"
#include "engine/graphics/loaders/FontLoader.hpp"
#include "engine/graphics/loaders/HeightmapLoader.hpp"
#include "engine/graphics/loaders/MaterialLoader.hpp"
#include "engine/graphics/loaders/MeshLoader.hpp"
#include "engine/graphics/loaders/ShaderLoader.hpp"
#include "engine/graphics/loaders/TextureLoader.hpp"
#include "engine/physics/PhysicsWorld.hpp"
#include "engine/platform/InputService.hpp"
#include "engine/resources/AssetRegistry.hpp"
#include "engine/resources/PendingLoadQueue.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace trybench {

using namespace tryengine::core;
using namespace tryengine::graphics;
using namespace tryengine::resources;
using namespace tryengine::async;
using namespace tryengine::platform;

namespace {

//! Целое из окружения: fallback, если переменной нет или она не число.
uint32_t EnvUint(const char* name, const uint32_t fallback) {
    const char* text = std::getenv(name);
    if (text == nullptr || *text == '\0')
        return fallback;
    char* end = nullptr;
    const unsigned long value = std::strtoul(text, &end, 10);
    return end != text ? static_cast<uint32_t>(value) : fallback;
}

}  // namespace

void BenchApp::Init(const BenchOptions& options) {
    InstallLogFileSink();
    startup_begin_ = std::chrono::steady_clock::now();
    options_ = options;

    vulkan_device_ = std::make_unique<VulkanDevice>(options.width, options.height, "trybench");
    SDL_Window* window = vulkan_device_->GetWindow();
    if (options.fullscreen) {
        // Режим не меняем: borderless на рабочем столе, иначе драйвер переключает разрешение
        // и прогон начинает мерить не только кадр.
        SDL_SetWindowFullscreenMode(window, nullptr);
        SDL_SetWindowFullscreen(window, true);
    }
    if (!options.show_window)
        SDL_HideWindow(window);
    frame_sync_ = std::make_unique<FrameSync>(*vulkan_device_);
    if (options.offscreen) {
        // Своей картинке окно не нужно: размер кадра задаётся `--size` и только им. Поэтому
        // прогон в offscreen-режиме не зависит от того, влез ли он на рабочий стол.
        offscreen_target_.Recreate(*vulkan_device_, options.width, options.height);
        LogInfo(LogCategory::Script, "benchmark offscreen target {}x{}", options.width, options.height);
    } else {
        // Swapchain — по фактическому размеру окна: во fullscreen он равен рабочему столу.
        int width = static_cast<int>(options.width);
        int height = static_cast<int>(options.height);
        SDL_GetWindowSizeInPixels(window, &width, &height);
        if (width <= 0 || height <= 0) {
            width = static_cast<int>(options.width);
            height = static_cast<int>(options.height);
        }
        // vsync выключен: прогон меряет кадр, а не частоту монитора.
        swapchain_ = std::make_unique<VulkanSwapchain>(*vulkan_device_, static_cast<uint32_t>(width),
                                                       static_cast<uint32_t>(height), /*vsync=*/false);
    }

    frame_limit_ = EnvUint("TRY_BENCH_LIMIT", 0);
    timeout_seconds_ = EnvUint("TRY_BENCH_TIMEOUT", 0);

    engine_ = std::make_unique<Engine>();
    engine_->RegisterSystem<tryengine::physics::PhysicsWorld>();
    // TLAS кадра для лучевых теней солнца; меши приносят свой BLAS из загрузчика.
    engine_->RegisterSystem<tryengine::graphics::RayTracingScene>(*vulkan_device_);
    engine_->RegisterSystem<ProceduralMeshCache>(*vulkan_device_);
    // Режим апскейла для сравнительных прогонов: TRY_UPSCALER=taa|quality|balanced|performance|ultra|dlaa.
    // Флагом CLI это было бы частью интерфейса бенчмарка, а он пока меряет одну сцену; переменная
    // окружения не перегружает разбор аргументов, но даёт тот же замер без UI.
    {
        auto& settings = engine_->RegisterSystem<RenderSettings>();
        if (const char* upscaler = std::getenv("TRY_UPSCALER")) {
            eastl::string_view mode(upscaler);
            // `dlss-quality` — путь называет префикс, качество хвост. Без снятия префикса
            // `dlss-performance` остался бы в режиме Quality, то есть не тем, что просили.
            // `taa` — отдельный нативный resolve, а не пара «модель + качество».
            if (mode == "taa") {
                settings.upscaler = Upscaler::Taa;
            } else {
                settings.upscaler = mode.starts_with("dlss") ? Upscaler::Dlss : Upscaler::Spatial;
                if (mode == "dlss")
                    mode = "quality";
                else if (mode.starts_with("dlss-"))
                    mode.remove_prefix(5);
                if (mode == "quality")
                    settings.upscale_quality = UpscaleQuality::Quality;
                else if (mode == "balanced")
                    settings.upscale_quality = UpscaleQuality::Balanced;
                else if (mode == "performance")
                    settings.upscale_quality = UpscaleQuality::Performance;
                else if (mode == "ultra")
                    settings.upscale_quality = UpscaleQuality::UltraPerformance;
                else if (mode == "dlaa")
                    settings.upscale_quality = UpscaleQuality::Dlaa;
                else
                    settings.upscaler = Upscaler::Off;
            }
            settings.version++;
        }
        // Модель DLSS для того же замера: у трансформера и свёрточной модели вдвое разная
        // цена кадра, и без этой переменной сравнивать `--upscaler dlss-*` можно только с
        // тем пресетом, который драйвер выбрал сам.
        if (const char* preset = std::getenv("TRY_DLSS_PRESET")) {
            eastl::string_view mode(preset);
            if (mode == "transformer" || mode == "k")
                settings.upscale_preset = UpscalePreset::TransformerK;
            else if (mode == "j")
                settings.upscale_preset = UpscalePreset::TransformerJ;
            else if (mode == "m")
                settings.upscale_preset = UpscalePreset::TransformerM;
            else if (mode == "convolutional" || mode == "e")
                settings.upscale_preset = UpscalePreset::Convolutional;
            else
                settings.upscale_preset = UpscalePreset::Default;
            settings.version++;
        }
        // Каскадов теней: сравнение «3 против 4» и «один каскад вместо четырёх» — тот же
        // замер, что и остальные ручки сцены, поэтому через окружение, как апскейл.
        // Four is the size of the shader's cascade array (`kMaxShadowCascades`).
        settings.csm_cascades = std::clamp(EnvUint("TRY_CSM_CASCADES", settings.csm_cascades), 1u, 4u);
        if (const char* distance = std::getenv("TRY_CSM_DISTANCE")) {
            char* end = nullptr;
            const float parsed = std::strtof(distance, &end);
            if (end != distance && parsed > 0.0f)
                settings.csm_distance = parsed;
        }
        // The traced preview is a viewing mode, not a quality knob. It is here because it
        // reads the same sky block the raster path does, and a layout mistake in `TraceScene`
        // would otherwise only show up in the editor's View menu.
        if (const char* ray_trace = std::getenv("TRY_RAY_TRACE")) {
            settings.ray_trace = eastl::string_view(ray_trace) != "0";
            settings.version++;
        }
    }
    // DLSS и потолок MSAA спрашиваются у устройства один раз, до компиляции скриптов: меню
    // читает готовый ответ и не предлагает то, чего на этой машине нет.
    auto& dlss = engine_->RegisterSystem<tryengine::graphics::Dlss>(*vulkan_device_);
    engine_->RegisterSystem<tryengine::graphics::RenderFeatures>(
        tryengine::graphics::ProbeRenderFeatures(*vulkan_device_, dlss));
    engine_->RegisterSystem<RenderGraph>(*vulkan_device_);
    if (options.offscreen) {
        // `PresentPass` перевёл бы образ в PRESENT_SRC, а презентовать в offscreen-режиме нечего,
        // поэтому рендер-путь здесь свой — с тем же набором проходов, кроме него.
        offscreen_render_ = std::make_unique<OffscreenRender>(engine_->Get<RenderGraph>(), *frame_sync_,
                                                              offscreen_target_, video_, options.dump_path);
    } else {
        engine_->RegisterSystem<trygame::GameRender>(*vulkan_device_, engine_->Get<RenderGraph>(), *swapchain_,
                                                     *frame_sync_);
    }
    engine_->RegisterSystem<InputService>();

    auto& fm = engine_->RegisterSystem<AsyncFileManager>();
    auto& registry = engine_->RegisterSystem<AssetRegistry>();
    engine_->RegisterSystem<PendingLoadQueue>(registry);
    auto& rm = engine_->RegisterSystem<ResourceManager>(fm, registry);

    rm.RegisterType<Material>(MaterialLoader(*vulkan_device_, rm));
    rm.RegisterType<Mesh>(MeshLoader(*vulkan_device_));
    rm.RegisterType<Shader>(ShaderLoader(vulkan_device_->GetDevice(), vulkan_device_->SupportsRayTracing()));
    rm.RegisterType<TextureSampler>(TextureLoader(*vulkan_device_));
    rm.RegisterType<Font>(FontLoader(*vulkan_device_));
    rm.RegisterType<Heightmap>(HeightmapLoader());

    // Базовый материал UI сцене бенчмарка не нужен: UiPass рисует только то, что объявил
    // скрипт, а скрипт сцены UI не объявляет.
    engine_->RegisterSystem<UiSystem>(UiConfig{}, *vulkan_device_, rm);

    // Артефакты на диске: шейдеры движка и испечённое из game/. В игре карту uid -> путь
    // приносит пак, здесь её строит обход каталогов. Прогрева шейдеров нет и не нужно:
    // `MaterialLoader` ждёт свой шейдер через `GetAsync`, так что грузится ровно то, что
    // просит сцена.
    RegisterArtifactDir(registry, "engine_content/artifacts");
    RegisterArtifactDir(registry, "game/artifacts");
    // The scene is authored in the editor, so its documents and loose materials are addressed
    // by uids exactly as the editor addresses them: register the same authoritative roots.
    RegisterAuthoritativeDir(registry, "game/content");
    RegisterAuthoritativeDir(registry, "game/data");
    RegisterAuthoritativeDir(registry, "editor/assets");

    auto script_config = GetBenchScriptConfig(*engine_);
    // JIT идёт на пуле потоков: главный поток продолжает кадры, а EngineStart/GameStart
    // вызываются первым кадром после установки контекста.
    script_config.post_background = [](eastl::function<void()> work) {
        ThreadPool().Post([work = eastl::move(work)]() mutable { work(); });
    };
    engine_->RegisterSystem<ScriptSystem>(eastl::move(script_config));
    engine_->Get<ScriptSystem>().LoadMainScriptAsync(options.script);

    // Запись кадр-лога включает сам скрипт (`ProfileStartCapture` после прогрева), поэтому
    // автостарта из TRY_PROFILE_CAPTURE здесь нет: он захватил бы загрузку сцены.
}

void BenchApp::Run() {
    running_ = true;
    auto& script_system = engine_->Get<ScriptSystem>();
    auto* render = options_.offscreen ? nullptr : &engine_->Get<trygame::GameRender>();
    auto& input = engine_->Get<InputService>();
    auto& async_file_manager = engine_->Get<AsyncFileManager>();

    while (running_ && !input.IsQuitRequested()) {
        TRY_PROFILE_BEGIN_FRAME("BenchApp::Run");

        {
            TRY_PROFILE_SCOPE("Input.PollEvents");
            input.PollEvents();
        }
        {
            TRY_PROFILE_SCOPE("Async.Pull");
            async_file_manager.Pull();
            MainThread().Pull();
        }
        {
            TRY_PROFILE_SCOPE("Script.Poll");
            script_system.PollAsync();
        }

        if (!scripts_started_ && script_system.IsReady()) {
            TRY_PROFILE_SCOPE("Script.Start");
            script_system.InvokeFunctionFast<"EngineStart">();
            // The bench host's own entry points: the game's GameStart/GameUpdate belong to the
            // game application, and the bench program only compiles the game's content types.
            script_system.InvokeFunctionFast<"BenchStart">();
            scripts_started_ = true;
            ready_at_ = std::chrono::steady_clock::now();
            const double startup_ms =
                std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - startup_begin_).count();
            LogInfo(LogCategory::Script, "benchmark ready in {:.1f} ms; scripts ready in {:.1f} ms", startup_ms,
                    script_system.LastCompileMs());
        }

        if (scripts_started_ && script_system.IsReady()) {
            script_system.InvokeFunctionSafe<"EngineUpdate">();
            script_system.InvokeFunctionSafe<"BenchUpdate">();
        }

        {
            TRY_PROFILE_SCOPE("Async.Submit");
            async_file_manager.Submit();
        }
        // Запись открывается на первом кадре замера: на другом конце FIFO уже ждёт ffmpeg, а
        // прогревочные кадры в клип не попадают.
        if (!video_.IsOpen() && !options_.video_path.empty() && Profiler::Instance().IsCapturing())
            video_.Open(options_.video_path.c_str());

        {
            TRY_PROFILE_SCOPE("Render");
            if (offscreen_render_ != nullptr)
                offscreen_render_->Render(*engine_, *vulkan_device_);
            else
                render->Render(*engine_, *vulkan_device_);
        }
        TRY_PROFILE_END_FRAME();

        // Сцена сама считает кадры и просит выход; потолки ниже — страховка. Кадры считаются
        // по кадр-логу, то есть с первого кадра замера: кадры загрузки сцены в них не входят
        // (на быстрой GPU их больше, чем весь прогон), а сцену, которая не собралась вовсе,
        // ловит таймаут.
        if (frame_limit_ != 0 && Profiler::Instance().IsCapturing() && ++measured_frames_ >= frame_limit_) {
            LogInfo(LogCategory::Script, "benchmark frame limit reached ({}), stopping", frame_limit_);
            running_ = false;
        }
        if (timeout_seconds_ != 0 && ready_at_ != std::chrono::steady_clock::time_point{} &&
            std::chrono::steady_clock::now() - ready_at_ > std::chrono::seconds(timeout_seconds_)) {
            LogError(LogCategory::Script, "benchmark timeout after {} s, stopping: the scene never reached its frames",
                     timeout_seconds_);
            running_ = false;
        }
    }
}

void BenchApp::Shutdown() {
    Profiler::Instance().StopCapture();
    video_.Close();
    // Дамп берётся до WaitIdle/Destroy: он читает буфер выгрузки последнего измеренного кадра.
    if (offscreen_render_ != nullptr)
        offscreen_render_->WriteDump(*vulkan_device_);
    vulkan_device_->WaitIdle();
    offscreen_target_.Destroy(*vulkan_device_);
    LogInfo("BenchApp shutting down...");
}

}  // namespace trybench
