#include <string_view>

#include "GameApp.hpp"
#include "engine/core/Log.hpp"

int main(int argc, char** argv) {
    for (int i = 1; i < argc; ++i)
        if (std::string_view(argv[i]) == "--log-trace")
            tryengine::core::Logger::instance().set_trace_enabled(true);

    trygame::GameApp game_app;
    game_app.Init();
    game_app.Run();
    game_app.Shutdown();
}
