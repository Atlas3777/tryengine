#pragma once

#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <cstdint>

namespace tryengine::resources {

// Имя ресурса внутри бандла — виртуальный путь (`props/sword.prefab`, `ui/logo.png`).
// Идентичность по-прежнему `uint64`: ключ существует только для поиска в каталоге и
// никогда не превращается в id сам по себе.
struct AssetCatalogEntry {
    eastl::string key;
    eastl::string kind;  // scene / prefab / texture / font / material / mesh / shader
    uint64_t id = 0;
    // Авторский путь источника. В резолве не участвует: нужен для диагностики и для
    // редактора, который показывает, откуда пришёл ресурс.
    eastl::string path;
};

// Один бандл: имя, родители и записи каталога. Собранный пак и loose-бандл редактора
// описываются одинаково; различие только в том, кто их регистрирует.
//
// `requires` — имена других бандлов, а не пути: имя — единственный адрес бандла, и
// собранный пак ищется по нему (`bundles/<имя>.pak`).
struct AssetBundle {
    eastl::string name;
    eastl::vector<eastl::string> requires_bundles;
    eastl::vector<AssetCatalogEntry> entries;
};

}  // namespace tryengine::resources
