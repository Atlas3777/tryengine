#pragma once

#include <EASTL/string_view.h>
#include <EASTL/vector.h>

#include "engine/resources/AssetPak.hpp"
#include "engine/resources/ContentAssets.hpp"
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

    // `build_directory` — корень сборки; паки пишутся в `<build_directory>/bundles/`. The
    // dependency schema is a snapshot exported by the scripts, taken before the worker starts:
    // the worker never calls daslang.
    tryengine::async::Task<void> Build(const char* build_directory,
                                       tryengine::resources::ContentDependencySchema schema);

    // Редактор не монтирует паки: он разбирает `game/bundles/*.bundle` и регистрирует их
    // как loose-бандлы, чтобы Play шёл тем же путём, что игра. Имена становятся видимыми
    // только после `Loader`, который зовёт `MountBundle`, как и в игре.
    void RegisterLooseBundles();

    // Окно бандлов в редакторе пишет `game/bundles/*.bundle` через эти вызовы: у формата
    // один писатель, и проверка имени живёт рядом с разбором.
    //
    // Имена файлов `game/bundles/*.bundle` без расширения, отсортированы. `uid_conflicts`
    // получает пути `.uid`-сайдкаров рядом с бандлами: у бандла нет идентичности, и такой
    // файл означает, что его зарегистрировали как контент.
    static eastl::vector<eastl::string> ListBundles(eastl::vector<eastl::string>* uid_conflicts = nullptr);

    // Имя бандла — это имя файла и имя пака одновременно (`<имя>.bundle` -> `<имя>.pak`),
    // поэтому набор символов узкий: буквы, цифры, `_`, `-`. Всё остальное, включая `/` и
    // `..`, не пишется — иначе скрипт смог бы выйти из каталога.
    static bool ReadBundleText(eastl::string_view name, eastl::string& out);
    static bool WriteBundleText(eastl::string_view name, eastl::string_view text);

private:
    tryengine::resources::ResourceManager& res_m_;
    tryengine::resources::AsyncFileManager& file_m_;
};

}  // namespace tryeditor
