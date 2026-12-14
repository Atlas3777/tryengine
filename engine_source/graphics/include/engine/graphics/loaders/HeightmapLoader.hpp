#pragma once

#include <EASTL/span.h>
#include <atomic>
#include <cstring>

#include "engine/async/Task.hpp"
#include "engine/core/MakeError.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "engine/resources/binary/TextureBinary.hpp"

namespace tryengine::graphics {

//! Достаёт CPU-поле высот из текстурного артефакта. Ассет остаётся обычной текстурой
//! (исходное изображение + .meta с форматом r16 или r32), поэтому импорт, переимпорт,
//! превью и упаковка в пак — текстурные; отличается только потребитель. Vulkan-образ здесь
//! не создаётся, поэтому загрузчик лежит рядом с мешами, а не в `tryResources`.
class HeightmapLoader {
public:
    async::Task<Heightmap> Parse(eastl::span<const uint8_t> raw_bytes) const {
        auto unpacked = resources::TextureBinary::UnpackFull(raw_bytes);
        if (!unpacked.has_value())
            co_return LogAndMakeError("Heightmap unpack failed: {}", unpacked.error().Message());
        const auto& [header, mips] = *unpacked;

        const bool r16 = header.format == resources::TextureFormat::VK_FORMAT_R16_UNORM;
        const bool r32 = header.format == resources::TextureFormat::VK_FORMAT_R32_SFLOAT;
        if (!r16 && !r32)
            co_return LogAndMakeError("Heightmap must be imported as r16 or r32, not format {}",
                                      static_cast<int>(header.format));
        if (header.width == 0 || header.height == 0 || mips.empty())
            co_return LogAndMakeError("Heightmap has no pixels");

        const uint32_t bytes_per_sample = r16 ? 2u : 4u;
        const uint64_t expected = static_cast<uint64_t>(header.width) * header.height * bytes_per_sample;
        const auto& mip = mips.front();
        if (mip.size < expected)
            co_return LogAndMakeError("Heightmap is truncated: {} of {} bytes", mip.size, expected);

        static std::atomic<uint64_t> next_revision{1};
        Heightmap heightmap;
        heightmap.revision = next_revision.fetch_add(1, std::memory_order_relaxed);
        heightmap.width = header.width;
        heightmap.height = header.height;
        heightmap.heights.resize(static_cast<size_t>(header.width) * header.height);
        const uint8_t* src = mip.data.data();
        if (r16) {
            for (size_t i = 0; i < heightmap.heights.size(); ++i) {
                // Артефакт little-endian на всех платформах движка; два байта читаем явно,
                // чтобы значение не зависело от выравнивания указателя.
                const uint16_t value = static_cast<uint16_t>(src[i * 2]) | static_cast<uint16_t>(src[i * 2 + 1]) << 8;
                heightmap.heights[i] = static_cast<float>(value) / 65535.0f;
            }
        } else {
            for (size_t i = 0; i < heightmap.heights.size(); ++i) {
                float value = 0.0f;
                std::memcpy(&value, src + i * 4, sizeof(value));
                heightmap.heights[i] = value;
            }
        }
        co_return heightmap;
    }
};

}  // namespace tryengine::graphics
