#pragma once

#include <EASTL/span.h>
#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <cstdint>

#include "../AssetPak.hpp"
#include "engine/core/Result.hpp"

namespace tryengine::resources {

constexpr uint32_t PAK_MAGIC = 0x4B415054;  // 'TPAK'
constexpr uint32_t PAK_VERSION = 2;

struct ResourceLayout {
    uint64_t guid = 0;
    uint64_t offset = 0;
    uint64_t size = 0;
};

struct AssetPakHeader {
    uint32_t magic = PAK_MAGIC;
    uint32_t version = PAK_VERSION;
    uint64_t dependencies_offset = 0;
    uint64_t dependencies_size = 0;
    uint64_t resource_layout_offset = 0;
    uint64_t resource_layout_size = 0;
    uint64_t content_paths_offset = 0;
    uint64_t content_paths_size = 0;
    uint64_t data_offset = 0;
    uint64_t data_size = 0;
};

static_assert(sizeof(AssetPakHeader) == 72, "AssetPakHeader changed size");

// uid -> авторский путь content-файла. Нужен только для пути, названного кодом или
// документом; идентичность по-прежнему uid.
struct AssetPakContentPath {
    uint64_t uid = 0;
    eastl::string path;
};

struct AssetPakManifest {
    AssetPakHeader header;
    eastl::vector<eastl::string> dependencies;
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