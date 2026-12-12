#pragma once

#include <daScript/daScript.h>

#include "engine/core/Engine.hpp"
#include "engine/core/FsFileAccessFactory.hpp"
#include "engine/core/ScriptPolicies.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/core/TryengineContext.hpp"

// Модули-биндинги, которые видит скрипт бенчмарка: тот же набор, что у game_client.
// Live-хоста здесь нет, как и в игре: сцене бенчмарка нечего переживать перезагрузку.
DECLARE_MODULE(Module_Renderer);
DECLARE_MODULE(Module_Resources);
DECLARE_MODULE(Module_Input);
DECLARE_MODULE(Module_AsyncFileManager);
DECLARE_MODULE(Module_Physics);
DECLARE_MODULE(Module_Ui);
DECLARE_MODULE(Module_Log);

// Функция регистрации ДОЛЖНА БЫТЬ в глобальном namespace ::
inline void RegisterBenchScriptModules() {
    // Скрипты читаются с диска, поэтому корень daslang — SDK, а не "./": в паке своя копия
    // `daslib`, у свободной сборки её даёт `project.das_project` и этот корень.
    das::setDasRoot(DAS_ROOT_DIR);

    NEED_ALL_DEFAULT_MODULES;
    PULL_MODULE(Module_Renderer);
    PULL_MODULE(Module_Resources);
    PULL_MODULE(Module_Input);
    PULL_MODULE(Module_AsyncFileManager);
    PULL_MODULE(Module_Physics);
    PULL_MODULE(Module_Ui);
    PULL_MODULE(Module_Log);
}

//! Конфиг скриптов бенчмарка: файлы с диска через `project.das_project`, системы и модули —
//! как у игры. JIT на пуле потоков, чтобы окно жило во время первой компиляции.
inline tryengine::core::ScriptSystemConfig GetBenchScriptConfig(tryengine::core::Engine& engine) {
    return tryengine::core::ScriptSystemConfig{
        .register_modules = &::RegisterBenchScriptModules,
        .create_file_access = []() -> das::smart_ptr<das::FileAccess> {
            return tryengine::core::MakeFsFileAccess("project.das_project");
        },
        .create_context = [&engine](uint32_t stack_size) -> das::Context* {
            return new tryengine::core::TryengineContext(engine, stack_size);
        },
        .policies = tryengine::core::CreateHeavyJitPolicies(),
    };
}
