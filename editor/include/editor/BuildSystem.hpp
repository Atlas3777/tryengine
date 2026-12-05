#pragma once

#include "engine/resources/AssetPak.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryeditor {

// Сборка бандлов: один `.bundle` -> один `.pak` в `<build>/bundles/`.
//
// Сборка не знает про сцены в настройках редактора: единственный вход — документы
// `game/bundles/*.bundle`. Документ перечисляет свои сцены/префабы, именованные ассеты и
// родительские бандлы; всё остальное (меши, материалы, шейдеры, текстуры, вложенные
// префабы) выводится из документов и раскладывается по общим предкам.
class BuildSystem {
public:
    BuildSystem(tryengine::resources::ResourceManager& resource_m, tryengine::resources::AsyncFileManager& file_m)
        : res_m_(resource_m), file_m_(file_m) {}

    // `build_directory` — корень сборки; паки пишутся в `<build_directory>/bundles/`.
    tryengine::async::Task<void> Build(const char* build_directory);

    // Редактор не монтирует паки: он разбирает `game/bundles/*.bundle` и регистрирует их
    // как loose-бандлы, чтобы Play шёл тем же путём, что игра. Имена становятся видимыми
    // только после `Loader`, который зовёт `MountBundle`, как и в игре.
    void RegisterLooseBundles();

private:
    tryengine::resources::ResourceManager& res_m_;
    tryengine::resources::AsyncFileManager& file_m_;
};

}  // namespace tryeditor
