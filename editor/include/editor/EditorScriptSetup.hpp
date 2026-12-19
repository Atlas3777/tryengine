#pragma once

#include <EASTL/string_view.h>
#include <daScript/daScript.h>

#include "editor/Editor.hpp"
#include "editor/TryEditorContext.hpp"
#include "engine/core/Engine.hpp"
#include "engine/core/FsFileAccessFactory.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/ScriptPolicies.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/platform/Directory.hpp"

// DECLARE_MODULE — на глобальном уровне
DECLARE_MODULE(Module_Renderer);
DECLARE_MODULE(Module_Resources);
DECLARE_MODULE(Module_Input);
DECLARE_MODULE(Module_TryEditor);
DECLARE_MODULE(Module_TryTerrainEditor);
DECLARE_MODULE(Module_AsyncFileManager);
DECLARE_MODULE(Module_Physics);
DECLARE_MODULE(Module_Ui);
DECLARE_MODULE(Module_Log);
DECLARE_MODULE(Module_LiveHost);

// Функция регистрации ДОЛЖНА БЫТЬ в глобальном namespace ::
// Чтобы NEED_ALL_DEFAULT_MODULES не искал символы внутри tryeditor::
inline void RegisterEditorScriptModules() {
    das::setDasRoot(DAS_ROOT_DIR);

    NEED_ALL_DEFAULT_MODULES;
    PULL_MODULE(Module_Renderer);
    PULL_MODULE(Module_Resources);
    PULL_MODULE(Module_Input);
    PULL_MODULE(Module_TryEditor);
    PULL_MODULE(Module_TryTerrainEditor);
    PULL_MODULE(Module_AsyncFileManager);
    PULL_MODULE(Module_Physics);
    PULL_MODULE(Module_Ui);
    PULL_MODULE(Module_Log);
    PULL_MODULE(Module_LiveHost);
}

namespace tryeditor {

// Программа редактора требует игровой проект: EntryPoint.das требует game/Game, а движок
// игру не поставляет (это отдельный репозиторий, шаблон — game.example/). Проверка — часть
// конфигурации этой программы, а не цикла приложения: без проекта в журнале причина, а не
// строка чужого require, на которой упал компилятор.
inline void LoadEditorMainScript(tryengine::core::ScriptSystem& script_system) {
    bool found = false;
    const eastl::string_view target("Game.das");
    tryengine::filesystem::ReadDirectory("game/scripts",
                                         [&](eastl::string_view name, tryengine::filesystem::EntryKind kind) {
                                             if (kind == tryengine::filesystem::EntryKind::File && name == target)
                                                 found = true;
                                         });
    if (!found) {
        tryengine::core::LogCritical(tryengine::core::LogCategory::Script,
                                     "game project not found: 'game/scripts/Game.das' is missing, and the editor "
                                     "cannot build its program without the game entry point. Create one with: "
                                     "cp -r game.example game");
    }
    script_system.LoadMainScriptAsync("./editor/daslang/EntryPoint.das");
}

inline tryengine::core::ScriptSystemConfig GetEditorScriptConfig(tryengine::core::Engine& engine,
                                                                 tryeditor::Editor& editor) {
    return tryengine::core::ScriptSystemConfig{
        .register_modules = &::RegisterEditorScriptModules,
        .create_file_access = []() -> das::smart_ptr<das::FileAccess> {
            return tryengine::core::MakeFsFileAccess("project.das_project");
        },
        .create_context = [&engine, &editor](uint32_t stack_size) -> das::Context* {
            return new TryEditorContext(engine, editor, stack_size);
        },
        .policies = tryengine::core::CreateHeavyJitPolicies(),
    };
}

}  // namespace tryeditor