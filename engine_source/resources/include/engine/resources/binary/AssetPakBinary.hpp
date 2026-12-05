#pragma once

#include <EASTL/span.h>
#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <cstdint>

#include "../AssetCatalog.hpp"
#include "../AssetPak.hpp"
#include "engine/core/Result.hpp"

namespace tryengine::resources {

constexpr uint32_t PAK_MAGIC = 0x4B415054;  // 'TPAK'
constexpr uint32_t PAK_VERSION = 3;

struct ResourceLayout {
    uint64_t guid = 0;
    uint64_t offset = 0;
    uint64_t size = 0;
};

struct AssetPakHeader {
    uint32_t magic = PAK_MAGIC;
    uint32_t version = PAK_VERSION;
    // Имя бандла. Пак без имени не адресуется: имя — единственный адрес бандла.
    uint64_t name_offset = 0;
    uint64_t name_size = 0;
    // Имена родительских бандлов.
    uint64_t requires_offset = 0;
    uint64_t requires_size = 0;
    // Каталог: виртуальный путь -> (вид, uid) + авторский путь для диагностики.
    uint64_t catalog_offset = 0;
    uint64_t catalog_size = 0;
    uint64_t resource_layout_offset = 0;
    uint64_t resource_layout_size = 0;
    uint64_t content_paths_offset = 0;
    uint64_t content_paths_size = 0;
    uint64_t data_offset = 0;
    uint64_t data_size = 0;
};

static_assert(sizeof(AssetPakHeader) == 104, "AssetPakHeader changed size");

struct AssetPakManifest {
    AssetPakHeader header;
    eastl::string name;
    eastl::vector<eastl::string> requires_bundles;
    eastl::vector<AssetCatalogEntry> catalog;
    eastl::vector<ResourceLayout> layout;
    eastl::vector<AssetPakContentPath> content_paths;
};

class AssetPakBinary {
public:
    static Result<AssetPakHeader> ReadHeader(eastl::span<const uint8_t> buffer);
    static Result<AssetPakManifest> UnpackManifest(eastl::span<const uint8_t> buffer);
    static eastl::vector<uint8_t> Pack(AssetPak& pak);
};

}  // namespace tryengine::resources
