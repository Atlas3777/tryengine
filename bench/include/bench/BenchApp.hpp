#pragma once

#include <EASTL/string.h>
#include <chrono>
#include <memory>

#include "bench/OffscreenRender.hpp"
#include "bench/OffscreenTarget.hpp"
#include "bench/VideoSink.hpp"
#include "engine/core/Engine.hpp"
#include "engine/graphics/FrameContext.hpp"
#include "engine/graphics/VulkanDevice.hpp"

namespace trybench {

//! Один прогон бенчмарка: скрипт сцены, размер кадра и куда рисовать.
//!
//! Скрипт читается с диска — как в редакторе, — а системы регистрируются те же, что у игры,
//! поэтому кадр бенчмарка это кадр игры, только без загрузчика, ввода и UI: их объявляет сам
//! скрипт сцены.
struct BenchOptions {
    eastl::string script = "tools/bench/EntryPoint.das";
    uint32_t width = 1280;
    uint32_t height = 720;
    //! Окно видно по умолчанию: прогон должен мерить ту же презентацию, что видит человек.
    bool show_window = true;
    //! Borderless fullscreen: без рамок и без смены режима дисплея.
    bool fullscreen = false;
    //! Рисовать в свою картинку, без swapchain: кадр перестаёт ждать композитора, и меряется
    //! работа GPU. Окно при этом пустое — картинку отдаёт только запись видео.
    bool offscreen = false;
    //! FIFO, в который ffmpeg читает кадры замера (BGRA8). Пусто — без записи.
    eastl::string video_path;
    //! Файл, в который пишется последний кадр замера (PPM, без кодировщика). Пусто — без дампа.
    //! Ровно те байты, что видит игрок: сравнивать качество апскейла можно только по ним.
    eastl::string dump_path;
};

class BenchApp {
public:
    BenchApp() = default;
    void Init(const BenchOptions& options);
    void Run();
    void Shutdown();

private:
    //! Потолок кадров **замера**: страховка от сцены, которая дошла до записи, но не дошла до
    //! `RequestQuit`. Считается от старта кадр-лога, поэтому кадры загрузки сцены в него не
    //! входят: иначе на быстрой GPU потолок выбирался бы ещё до первого измеренного кадра.
    uint32_t frame_limit_ = 0;
    //! Потолок в секундах от готовности скриптов: ловит сцену, которая не собралась вовсе.
    //! Оба потолка — страховка, а не измерение. 0 — без потолка.
    uint32_t timeout_seconds_ = 0;
    uint32_t measured_frames_ = 0;
    bool running_ = false;
    bool scripts_started_ = false;
    std::chrono::steady_clock::time_point startup_begin_;
    std::chrono::steady_clock::time_point ready_at_{};

    BenchOptions options_;
    std::unique_ptr<tryengine::graphics::VulkanDevice> vulkan_device_;
    std::unique_ptr<tryengine::graphics::VulkanSwapchain> swapchain_;
    std::unique_ptr<tryengine::graphics::FrameSync> frame_sync_;
    std::unique_ptr<tryengine::core::Engine> engine_;
    OffscreenTarget offscreen_target_;
    VideoSink video_;
    std::unique_ptr<OffscreenRender> offscreen_render_;
};

}  // namespace trybench
