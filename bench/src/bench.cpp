#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "bench/BenchApp.hpp"
#include "engine/core/Log.hpp"

namespace {

//! `WxH` из окружения: разрешение — одна из настроек прогона.
void ParseSize(const char* text, uint32_t& width, uint32_t& height) {
    const char* cross = text != nullptr ? std::strchr(text, 'x') : nullptr;
    if (cross == nullptr)
        return;
    char* end = nullptr;
    const unsigned long w = std::strtoul(text, &end, 10);
    const unsigned long h = std::strtoul(cross + 1, nullptr, 10);
    if (end == text || w == 0 || h == 0)
        return;
    width = static_cast<uint32_t>(w);
    height = static_cast<uint32_t>(h);
}

}  // namespace

//! `bench [script.das]` — прогон одной сцены бенчмарка. Скрипт читается с диска, системы
//! конфигурируются как у game_client, поэтому кадр тот же, что в игре.
int main(const int argc, char** argv) {
#ifdef SIGPIPE
    // Кадры уходят в FIFO для ffmpeg. Если читатель пропал, запись должна вернуть ошибку и
    // выключиться, а не убить прогон сигналом.
    std::signal(SIGPIPE, SIG_IGN);
#endif

    trybench::BenchOptions options;
    ParseSize(std::getenv("TRY_BENCH_SIZE"), options.width, options.height);
    // Окно видно по умолчанию; TRY_BENCH_SHOW=0 или --hide прячут его.
    const char* show = std::getenv("TRY_BENCH_SHOW");
    options.show_window = show == nullptr || show[0] == '\0' || std::strcmp(show, "0") != 0;
    const char* fullscreen = std::getenv("TRY_BENCH_FULLSCREEN");
    options.fullscreen = fullscreen != nullptr && std::strcmp(fullscreen, "0") != 0 && fullscreen[0] != '\0';
    const char* offscreen = std::getenv("TRY_BENCH_OFFSCREEN");
    options.offscreen = offscreen != nullptr && std::strcmp(offscreen, "0") != 0 && offscreen[0] != '\0';
    if (const char* video = std::getenv("TRY_BENCH_VIDEO"); video != nullptr && *video != '\0')
        options.video_path = video;
    if (const char* dump = std::getenv("TRY_BENCH_SCREENSHOT"); dump != nullptr && *dump != '\0')
        options.dump_path = dump;

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--log-trace") == 0) {
            tryengine::core::Logger::instance().set_trace_enabled(true);
            continue;
        }
        if (std::strcmp(argv[i], "--show") == 0) {
            options.show_window = true;
            continue;
        }
        if (std::strcmp(argv[i], "--hide") == 0) {
            options.show_window = false;
            continue;
        }
        if (std::strcmp(argv[i], "--fullscreen") == 0) {
            options.fullscreen = true;
            continue;
        }
        if (std::strcmp(argv[i], "--size") == 0 && i + 1 < argc) {
            ParseSize(argv[++i], options.width, options.height);
            continue;
        }
        if (std::strcmp(argv[i], "--offscreen") == 0) {
            options.offscreen = true;
            continue;
        }
        if (std::strcmp(argv[i], "--video") == 0 && i + 1 < argc) {
            options.video_path = argv[++i];
            continue;
        }
        if (std::strcmp(argv[i], "--screenshot") == 0 && i + 1 < argc) {
            options.dump_path = argv[++i];
            continue;
        }
        if (argv[i][0] == '-') {
            std::fprintf(stderr,
                         "usage: bench [script.das] [--show|--hide] [--fullscreen] [--size WxH] [--offscreen] "
                         "[--video fifo] [--log-trace]\n");
            return 2;
        }
        options.script = argv[i];
    }

    trybench::BenchApp app;
    app.Init(options);
    app.Run();
    app.Shutdown();

    // Статические деструкторы движка на выходе иногда портят кучу (воспроизводится и на
    // GPU): прогон к этому моменту уже записан, а падение превращало бы успешный бенчмарк в
    // «run failed». Журнал сбрасывается построчно, кадр-лог закрыт в Shutdown.
    std::fflush(nullptr);
    std::_Exit(0);
}
