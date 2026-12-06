#include "../include/engine/resources/binary/AssetPakBinary.hpp"

#include <EASTL/hash_set.h>
#include <cstring>

#include "engine/core/MakeError.hpp"

namespace tryengine::resources {
namespace {

// Проверка, что диапазон [off, off + size) полностью лежит внутри буфера
// без риска переполнения uint64_t.
inline bool FitsInBuffer(uint64_t off, uint64_t size, size_t buffer_size) {
    const auto buf = static_cast<uint64_t>(buffer_size);
    return off <= buf && size <= buf - off;
}

// Курсор по одной секции манифеста с проверкой границ на каждом шаге.
struct SectionReader {
    const uint8_t* base = nullptr;
    size_t size = 0;
    size_t off = 0;

    bool U32(uint32_t& value) {
        if (off + sizeof(uint32_t) > size)
            return false;
        std::memcpy(&value, base + off, sizeof(value));
        off += sizeof(value);
        return true;
    }

    bool U64(uint64_t& value) {
        if (off + sizeof(uint64_t) > size)
            return false;
        std::memcpy(&value, base + off, sizeof(value));
        off += sizeof(value);
        return true;
    }

    bool Str(eastl::string& value) {
        uint32_t len = 0;
        if (!U32(len))
            return false;
        if (len > size - off)
            return false;
        value.assign(reinterpret_cast<const char*>(base + off), len);
        off += len;
        return true;
    }
};

eastl::vector<uint8_t> PackStrings(eastl::span<const eastl::string> strings) {
    eastl::vector<uint8_t> bytes;
    if (strings.empty())
        return bytes;

    const uint32_t count = static_cast<uint32_t>(strings.size());
    bytes.insert(bytes.end(), reinterpret_cast<const uint8_t*>(&count),
                 reinterpret_cast<const uint8_t*>(&count) + sizeof(count));
    for (const auto& text : strings) {
        const uint32_t len = static_cast<uint32_t>(text.size());
        bytes.insert(bytes.end(), reinterpret_cast<const uint8_t*>(&len),
                     reinterpret_cast<const uint8_t*>(&len) + sizeof(len));
        bytes.insert(bytes.end(), reinterpret_cast<const uint8_t*>(text.data()),
                     reinterpret_cast<const uint8_t*>(text.data()) + len);
    }
    return bytes;
}

}  // namespace

Result<AssetPakHeader> AssetPakBinary::ReadHeader(eastl::span<const uint8_t> buffer) {
    if (buffer.size() < sizeof(AssetPakHeader))
        return LogAndMakeError("Buffer too small for AssetPakHeader");

    AssetPakHeader header;
    std::memcpy(&header, buffer.data(), sizeof(header));

    if (header.magic != PAK_MAGIC)
        return LogAndMakeError("Invalid PAK magic header");

    if (header.version != PAK_VERSION)
        return LogAndMakeError("Unsupported PAK version {} (expected {})", header.version, PAK_VERSION);

    return header;
}

Result<AssetPakManifest> AssetPakBinary::UnpackManifest(eastl::span<const uint8_t> buffer) {
    auto header_res = ReadHeader(buffer);
    if (!header_res.has_value())
        return eastl::move(header_res.error());

    AssetPakManifest meta;
    meta.header = *header_res;

    if (!FitsInBuffer(meta.header.name_offset, meta.header.name_size, buffer.size()) ||
        !FitsInBuffer(meta.header.requires_offset, meta.header.requires_size, buffer.size()) ||
        !FitsInBuffer(meta.header.catalog_offset, meta.header.catalog_size, buffer.size()) ||
        !FitsInBuffer(meta.header.resource_layout_offset, meta.header.resource_layout_size, buffer.size()) ||
        !FitsInBuffer(meta.header.content_paths_offset, meta.header.content_paths_size, buffer.size())) {
        return LogAndMakeError("PAK metadata offsets out of buffer bounds");
    }

    if (meta.header.resource_layout_size % sizeof(ResourceLayout) != 0)
        return LogAndMakeError("PAK resource layout size is not a multiple of ResourceLayout");

    // 1. Имя бандла.
    {
        SectionReader reader{buffer.data() + meta.header.name_offset, static_cast<size_t>(meta.header.name_size)};
        if (meta.header.name_size > 0 && !reader.Str(meta.name))
            return LogAndMakeError("PAK bundle name is out of bounds");
        if (meta.name.empty())
            return LogAndMakeError("PAK bundle name is empty");
    }

    // 2. Родительские бандлы.
    if (meta.header.requires_size > 0) {
        SectionReader reader{buffer.data() + meta.header.requires_offset,
                             static_cast<size_t>(meta.header.requires_size)};
        uint32_t count = 0;
        if (!reader.U32(count))
            return LogAndMakeError("PAK requires section too small for count");
        if (static_cast<size_t>(count) * sizeof(uint32_t) > reader.size - reader.off)
            return LogAndMakeError("PAK requires count exceeds section size");

        meta.requires_bundles.reserve(count);
        for (uint32_t i = 0; i < count; ++i) {
            eastl::string required;
            if (!reader.Str(required))
                return LogAndMakeError("PAK requires entry is out of bounds");
            meta.requires_bundles.push_back(eastl::move(required));
        }
    }

    // 3. Каталог бандла.
    if (meta.header.catalog_size > 0) {
        SectionReader reader{buffer.data() + meta.header.catalog_offset, static_cast<size_t>(meta.header.catalog_size)};
        uint32_t count = 0;
        if (!reader.U32(count))
            return LogAndMakeError("PAK catalog section too small for count");
        // Минимум 12 байт на запись (три пустые строки + id), чтобы count не обогнал секцию.
        if (static_cast<size_t>(count) * (3 * sizeof(uint32_t) + sizeof(uint64_t)) > reader.size - reader.off)
            return LogAndMakeError("PAK catalog count exceeds section size");

        meta.catalog.reserve(count);
        for (uint32_t i = 0; i < count; ++i) {
            AssetCatalogEntry entry;
            if (!reader.Str(entry.key) || !reader.Str(entry.kind) || !reader.Str(entry.path) || !reader.U64(entry.id))
                return LogAndMakeError("PAK catalog entry is out of bounds");
            meta.catalog.push_back(eastl::move(entry));
        }
    }

    // 4. ResourceLayout (после проверки кратности размеру записи).
    if (meta.header.resource_layout_size > 0) {
        const uint32_t layout_count = static_cast<uint32_t>(meta.header.resource_layout_size / sizeof(ResourceLayout));
        meta.layout.resize(layout_count);
        std::memcpy(meta.layout.data(), buffer.data() + meta.header.resource_layout_offset,
                    static_cast<size_t>(meta.header.resource_layout_size));
    }

    // 5. Таблица uid -> авторский путь content-файлов (метаданные).
    if (meta.header.content_paths_size > 0) {
        SectionReader reader{buffer.data() + meta.header.content_paths_offset,
                             static_cast<size_t>(meta.header.content_paths_size)};
        uint32_t count = 0;
        if (!reader.U32(count))
            return LogAndMakeError("PAK content paths section too small for count");
        if (static_cast<size_t>(count) * (sizeof(uint64_t) + sizeof(uint32_t)) > reader.size - reader.off)
            return LogAndMakeError("PAK content path count exceeds section size");

        meta.content_paths.reserve(count);
        for (uint32_t i = 0; i < count; ++i) {
            AssetPakContentPath entry;
            if (!reader.U64(entry.uid) || !reader.Str(entry.path))
                return LogAndMakeError("PAK content path entry is out of bounds");
            meta.content_paths.push_back(eastl::move(entry));
        }
    }

    return meta;
}

eastl::vector<uint8_t> AssetPakBinary::Pack(AssetPak& pak) {
    // 1. Имя и родители.
    eastl::vector<uint8_t> name_bytes = PackStrings(eastl::span<const eastl::string>(&pak.name, 1));
    eastl::vector<uint8_t> requires_bytes = PackStrings(eastl::span<const eastl::string>(pak.requires_bundles));

    // 2. Каталог: ключ, вид, авторский путь, uid.
    eastl::vector<uint8_t> catalog_bytes;
    if (!pak.catalog.empty()) {
        const uint32_t count = static_cast<uint32_t>(pak.catalog.size());
        catalog_bytes.insert(catalog_bytes.end(), reinterpret_cast<const uint8_t*>(&count),
                             reinterpret_cast<const uint8_t*>(&count) + sizeof(count));
        for (const auto& entry : pak.catalog) {
            auto append_string = [&](const eastl::string& text) {
                const uint32_t len = static_cast<uint32_t>(text.size());
                catalog_bytes.insert(catalog_bytes.end(), reinterpret_cast<const uint8_t*>(&len),
                                     reinterpret_cast<const uint8_t*>(&len) + sizeof(len));
                catalog_bytes.insert(catalog_bytes.end(), reinterpret_cast<const uint8_t*>(text.data()),
                                     reinterpret_cast<const uint8_t*>(text.data()) + len);
            };
            append_string(entry.key);
            append_string(entry.kind);
            append_string(entry.path);
            const auto* id_bytes = reinterpret_cast<const uint8_t*>(&entry.id);
            catalog_bytes.insert(catalog_bytes.end(), id_bytes, id_bytes + sizeof(entry.id));
        }
    }

    // 3. Строим таблицу ResourceLayout и склеенный буфер данных.
    eastl::vector<ResourceLayout> layout;
    // Резервируем место под все типы ресурсов
    layout.reserve(pak.meshes.size() + pak.mats.size() + pak.shaders.size() + pak.textures.size() + pak.fonts.size() +
                   pak.clips.size() + pak.contents.size());
    eastl::vector<uint8_t> data_buffer;
    // Один id не может лежать в паке дважды: материал, запечённый в mats, и тот же файл
    // из data — это один ресурс.
    eastl::hash_set<uint64_t> appended_ids;

    auto append_bytes = [&](uint64_t guid, const void* bytes, size_t size) {
        if (!appended_ids.insert(guid).second)
            return;
        ResourceLayout entry;
        entry.guid = guid;
        entry.offset = static_cast<uint64_t>(data_buffer.size());
        entry.size = static_cast<uint64_t>(size);
        const auto* first = static_cast<const uint8_t*>(bytes);
        data_buffer.insert(data_buffer.end(), first, first + size);
        layout.push_back(entry);
    };

    auto append_resource = [&](uint64_t guid, const eastl::vector<uint8_t>& bytes) {
        append_bytes(guid, bytes.data(), bytes.size());
    };

    const size_t mesh_count = pak.meshes.size() < pak.meshes_data.size() ? pak.meshes.size() : pak.meshes_data.size();
    for (size_t i = 0; i < mesh_count; ++i)
        append_resource(pak.meshes[i], pak.meshes_data[i]);

    const size_t mat_count = pak.mats.size() < pak.mats_data.size() ? pak.mats.size() : pak.mats_data.size();
    for (size_t i = 0; i < mat_count; ++i)
        append_resource(pak.mats[i], pak.mats_data[i]);

    const size_t shader_count =
        pak.shaders.size() < pak.shaders_data.size() ? pak.shaders.size() : pak.shaders_data.size();
    for (size_t i = 0; i < shader_count; ++i)
        append_resource(pak.shaders[i], pak.shaders_data[i]);

    const size_t texture_count =
        pak.textures.size() < pak.textures_data.size() ? pak.textures.size() : pak.textures_data.size();
    for (size_t i = 0; i < texture_count; ++i)
        append_resource(pak.textures[i], pak.textures_data[i]);

    const size_t clip_count = pak.clips.size() < pak.clips_data.size() ? pak.clips.size() : pak.clips_data.size();
    for (size_t i = 0; i < clip_count; ++i)
        append_resource(pak.clips[i], pak.clips_data[i]);

    // Baked fonts (FontBinary artifacts), addressed by the asset guid like any other artifact.
    const size_t font_count = pak.fonts.size() < pak.fonts_data.size() ? pak.fonts.size() : pak.fonts_data.size();
    for (size_t i = 0; i < font_count; ++i)
        append_resource(pak.fonts[i], pak.fonts_data[i]);

    // Content-файлы: идентичность — uid, данные — текст.
    const size_t content_count =
        pak.contents.size() < pak.contents_data.size() ? pak.contents.size() : pak.contents_data.size();
    for (size_t i = 0; i < content_count; ++i) {
        const uint64_t uid = pak.contents[i];
        if (!appended_ids.insert(uid).second)
            continue;

        ResourceLayout entry;
        entry.guid = uid;
        entry.offset = static_cast<uint64_t>(data_buffer.size());
        entry.size = static_cast<uint64_t>(pak.contents_data[i].size());
        data_buffer.insert(data_buffer.end(), pak.contents_data[i].begin(), pak.contents_data[i].end());
        layout.push_back(entry);
    }

    // Таблица uid -> авторский путь: метаданные для диагностики и для кода, который всё ещё
    // называет файл путём.
    eastl::vector<uint8_t> paths_bytes;
    {
        const uint32_t count = static_cast<uint32_t>(pak.paths.size());
        const auto* count_bytes = reinterpret_cast<const uint8_t*>(&count);
        paths_bytes.insert(paths_bytes.end(), count_bytes, count_bytes + sizeof(count));

        for (const auto& content : pak.paths) {
            const uint64_t uid = content.uid;
            const uint32_t len = static_cast<uint32_t>(content.path.size());

            const auto* uid_bytes = reinterpret_cast<const uint8_t*>(&uid);
            paths_bytes.insert(paths_bytes.end(), uid_bytes, uid_bytes + sizeof(uid));
            const auto* len_bytes = reinterpret_cast<const uint8_t*>(&len);
            paths_bytes.insert(paths_bytes.end(), len_bytes, len_bytes + sizeof(len));
            const auto* path_bytes = reinterpret_cast<const uint8_t*>(content.path.data());
            paths_bytes.insert(paths_bytes.end(), path_bytes, path_bytes + len);
        }
    }

    // 4. Формируем заголовок.
    AssetPakHeader header{};
    header.magic = PAK_MAGIC;
    header.version = PAK_VERSION;

    header.name_offset = sizeof(AssetPakHeader);
    header.name_size = static_cast<uint64_t>(name_bytes.size());

    header.requires_offset = header.name_offset + header.name_size;
    header.requires_size = static_cast<uint64_t>(requires_bytes.size());

    header.catalog_offset = header.requires_offset + header.requires_size;
    header.catalog_size = static_cast<uint64_t>(catalog_bytes.size());

    header.resource_layout_offset = header.catalog_offset + header.catalog_size;
    header.resource_layout_size = static_cast<uint64_t>(layout.size() * sizeof(ResourceLayout));

    header.content_paths_offset = header.resource_layout_offset + header.resource_layout_size;
    header.content_paths_size = static_cast<uint64_t>(paths_bytes.size());

    header.data_offset = header.content_paths_offset + header.content_paths_size;
    header.data_size = static_cast<uint64_t>(data_buffer.size());

    // 5. Собираем итоговый буфер.
    eastl::vector<uint8_t> result(static_cast<size_t>(header.data_offset + header.data_size));
    std::memcpy(result.data(), &header, sizeof(header));

    auto copy_section = [&](uint64_t offset, const eastl::vector<uint8_t>& bytes) {
        if (!bytes.empty())
            std::memcpy(result.data() + offset, bytes.data(), bytes.size());
    };
    copy_section(header.name_offset, name_bytes);
    copy_section(header.requires_offset, requires_bytes);
    copy_section(header.catalog_offset, catalog_bytes);
    if (!layout.empty()) {
        std::memcpy(result.data() + header.resource_layout_offset, layout.data(),
                    static_cast<size_t>(header.resource_layout_size));
    }
    copy_section(header.content_paths_offset, paths_bytes);
    copy_section(header.data_offset, data_buffer);

    return result;
}

}  // namespace tryengine::resources
