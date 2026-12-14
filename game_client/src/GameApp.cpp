#include "GameApp.hpp"

#include <cstdlib>
#include <string_view>

#include "GameRender.hpp"
#include "engine/async/PollHandle.hpp"
#include "engine/core/GameScriptSetup.hpp"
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
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/graphics/loaders/FontLoader.hpp"
#include "engine/graphics/loaders/HeightmapLoader.hpp"
#include "engine/graphics/loaders/MaterialLoader.hpp"
#include "engine/graphics/loaders/MeshLoader.hpp"
#include "engine/graphics/loaders/ShaderLoader.hpp"
#include "engine/graphics/loaders/TextureLoader.hpp"
#include "engine/physics/PhysicsWorld.hpp"
#include "engine/platform/InputService.hpp"
#include "engine/resources/PakManager.hpp"
#include "engine/resources/PendingLoadQueue.hpp"
#include "engine/resources/ReadFullFile.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace trygame {

using namespace tryengine::core;
using namespace tryengine::graphics;
using namespace tryengine::resources;
using namespace tryengine::async;
using namespace tryengine::platform;

namespace {

Task<eastl::vector<uint8_t>> LoadScriptPak(AsyncFileManager& fm) {
    tryengine::Result<eastl::vector<uint8_t>> r = co_await ReadFullFileNonCopy(fm, "script_pak");
    if (!r.has_value())
        co_return LogAndMakeError("Failed to read script_pak");

    co_return eastl::move(*r);
}

}  // namespace

void GameApp::Init() {
    // У игры нет окна журнала: файл — единственное место, где её лог остаётся после
    // закрытия. Пишут и C++, и скрипты через один Logger.
    InstallLogFileSink();
    startup_begin_ = std::chrono::steady_clock::now();

    vulkan_device_ = std::make_unique<VulkanDevice>(1280, 720, "trygame");
    frame_sync_ = std::make_unique<FrameSync>(*vulkan_device_);
    swapchain_ = std::make_unique<VulkanSwapchain>(*vulkan_device_, 1280, 720, /*vsync=*/false);

    engine_ = std::make_unique<Engine>();
    engine_->RegisterSystem<tryengine::physics::PhysicsWorld>();
    // TLAS of the frame for the ray-query shadows; meshes bring their own BLAS from the loader.
    engine_->RegisterSystem<tryengine::graphics::RayTracingScene>(*vulkan_device_);
    // Runtime-generated geometry (editor shapes, cables, later terrain chunks) owns its meshes.
    engine_->RegisterSystem<tryengine::graphics::ProceduralMeshCache>(*vulkan_device_);
    engine_->RegisterSystem<tryengine::graphics::RenderSettings>();
    // DLSS и потолок MSAA спрашиваются у устройства один раз, до компиляции скриптов: меню
    // читает готовый ответ и не предлагает то, чего на этой машине нет.
    auto& dlss = engine_->RegisterSystem<tryengine::graphics::Dlss>(*vulkan_device_);
    engine_->RegisterSystem<tryengine::graphics::RenderFeatures>(
        tryengine::graphics::ProbeRenderFeatures(*vulkan_device_, dlss));
    engine_->RegisterSystem<RenderGraph>(*vulkan_device_);
    engine_->RegisterSystem<GameRender>(*vulkan_device_, engine_->Get<RenderGraph>(), *swapchain_, *frame_sync_);
    engine_->RegisterSystem<InputService>();

    auto& fm = engine_->RegisterSystem<AsyncFileManager>();
    auto& registry = engine_->RegisterSystem<AssetRegistry>();
    engine_->RegisterSystem<PendingLoadQueue>(registry);

    auto& pak_manager = engine_->RegisterSystem<PakManager>(fm, registry);

    auto& rm = engine_->RegisterSystem<ResourceManager>(fm, registry);

    rm.RegisterType<Material>(MaterialLoader(*vulkan_device_, rm));
    rm.RegisterType<Mesh>(MeshLoader(*vulkan_device_));
    rm.RegisterType<Shader>(ShaderLoader(vulkan_device_->GetDevice(), vulkan_device_->SupportsRayTracing()));
    rm.RegisterType<TextureSampler>(TextureLoader(*vulkan_device_));
    rm.RegisterType<Font>(FontLoader(*vulkan_device_));
    rm.RegisterType<Heightmap>(HeightmapLoader());

    // Game UI: the game bundle brings the base material, fonts and textures; the UI only reads
    // ready resources. UiPass draws nothing until the base material is resident.
    engine_->RegisterSystem<UiSystem>(UiConfig{}, *vulkan_device_, rm);

    // Паки монтируются до старта скриптов: тексты читаются через тот же API, что и в
    // редакторе. GameStart собирает LoaderRequest и запускает задачу Loader::Load.
    auto paks_task = RunPollable(ThreadPool(), pak_manager.LoadAllAsync());
    while (!paks_task.IsReady()) {
        fm.Pull();
        MainThread().Pull();
        fm.Submit();
        std::this_thread::yield();
    }
    TRY_ASSERT(paks_task.GetResult().has_value(), "Не удалось смонтировать паки из bundles/");

    auto pak_task = RunPollable(ThreadPool(), LoadScriptPak(fm));
    while (!pak_task.IsReady()) {
        fm.Pull();
        MainThread().Pull();
        fm.Submit();
        std::this_thread::yield();
    };
    TRY_ASSERT(pak_task.GetResult().has_value(), "Не удалось загрузить script_pak");

    auto script_config = GetGameScriptConfig(*engine_, eastl::move(*pak_task.GetResult()));
    // JIT-компиляция идёт на пуле потоков: главный поток продолжает кадры, а
    // EngineStart/GameStart вызываются первым кадром после установки контекста. Fallback-
    // оверлей UiPass включается только после boot-загрузки бандла с базовым материалом UI, а она
    // идёт уже после компиляции: на время JIT окно показывает цвет очистки.
    script_config.post_background = [](eastl::function<void()> work) {
        ThreadPool().Post([work = eastl::move(work)]() mutable { work(); });
    };
    engine_->RegisterSystem<ScriptSystem>(eastl::move(script_config));

    // Прогрева контента здесь нет: GameStart запускает задачу Loader::Load, а она
    // читает тексты и запрашивает меши/материалы; GameUpdate не знает про загрузку.
    engine_->Get<ScriptSystem>().LoadMainScriptAsync("./game/scripts/Game.das");

    // У игры нет ImGui: смотреть на её кадры можно только по файлам в logs/. Каптион пишет
    // компактный поток кадров и строку статуса раз в секунду прямо из кадра, так что
    // `tail -f logs/profiler-*.txt` показывает fps и главных едоков времени на ходу.
    // TRY_PROFILE_CAPTURE=0 выключает запись.
    const char* capture = std::getenv("TRY_PROFILE_CAPTURE");
    if (capture == nullptr || std::string_view(capture) != "0")
        Profiler::Instance().StartCapture();
}

void GameApp::Run() {
    running_ = true;
    auto& script_system = engine_->Get<ScriptSystem>();
    auto& render = engine_->Get<GameRender>();
    auto& input = engine_->Get<InputService>();
    auto& async_file_manager = engine_->Get<AsyncFileManager>();

    while (running_ && !input.IsQuitRequested()) {
        // Корень кадра ставит профайлер: время кадра — это длительность корня, поэтому его
        // полоса на таймлайне всегда в точности равна кадру.
        TRY_PROFILE_BEGIN_FRAME("GameApp::Run");

        {
            TRY_PROFILE_SCOPE("Input.PollEvents");
            input.PollEvents();
        }
        // Borderless fullscreen without a frame; the swapchain follows the window size.
        if (input.GetState().Pressed(Key::F11)) {
            SDL_Window* window = vulkan_device_->GetWindow();
            SDL_SetWindowFullscreen(window, (SDL_GetWindowFlags(window) & SDL_WINDOW_FULLSCREEN) == 0);
        }
        {
            TRY_PROFILE_SCOPE("Async.Pull");
            async_file_manager.Pull();
            MainThread().Pull();
        }

        // Готовое поколение устанавливается только здесь. Пока компиляция идёт или
        // провалилась, скриптовые точки входа не вызываются: кадр рисует C++-экран
        // загрузки/ошибки, а движок остаётся запертым.
        {
            TRY_PROFILE_SCOPE("Script.Poll");
            script_system.PollAsync();
        }

        if (!scripts_started_ && script_system.IsReady()) {
            TRY_PROFILE_SCOPE("Script.Start");
            script_system.InvokeFunctionFast<"EngineStart">();
            script_system.InvokeFunctionFast<"GameStart">();
            scripts_started_ = true;
            const double startup_ms =
                std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - startup_begin_).count();
            LogInfo(LogCategory::Script, "Game ready in {:.1f} ms; scripts ready in {:.1f} ms", startup_ms,
                    script_system.LastCompileMs());
        }

        if (scripts_started_ && script_system.IsReady()) {
            script_system.InvokeFunctionSafe<"EngineUpdate">();
            // Один игровой вход: GameUpdate объявляет UI и запускает fixed-цикл; C++ не знает
            // про GameUiFrame и не решает, когда UI кадр.
            script_system.InvokeFunctionSafe<"GameUpdate">();
        }

        {
            TRY_PROFILE_SCOPE("Async.Submit");
            async_file_manager.Submit();
        }
        {
            TRY_PROFILE_SCOPE("Render");
            render.Render(*engine_, *vulkan_device_);
        }

        TRY_PROFILE_END_FRAME();
    }
}

void GameApp::Shutdown() const {
    Profiler::Instance().StopCapture();
    vulkan_device_->WaitIdle();
}

}  // namespace trygame