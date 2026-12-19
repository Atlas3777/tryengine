#include <string_view>

#include "editor/EditorApp.hpp"
#include "engine/core/Log.hpp"

int main(int argc, char** argv) {
    for (int i = 1; i < argc; ++i)
        if (std::string_view(argv[i]) == "--log-trace")
            tryengine::core::Logger::instance().set_trace_enabled(true);

    tryeditor::EditorApp editor_app;
    editor_app.Init();
    editor_app.Run();
    editor_app.Shutdown();
}