// Checks that an encoded image bakes into a valid TextureBinary artifact without launching the
// editor: format coverage (uncompressed and BC), mip policy, size clamp, sampler mapping and a
// round trip through the same Unpack the runtime uses.
//
//   tools/agent/texture-probe.sh                       # synthetic 64x64 PNG, all cases
//   tools/agent/texture-probe.sh game/assets/ui/logo.png
//
// Built on demand into tools/agent/.tmp; never part of the game or the editor.
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

// The probe is the only translation unit here that provides the stb implementations: the baker
// and the processor include the headers for declarations only, exactly like the editor build.
#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STB_IMAGE_RESIZE_IMPLEMENTATION

#include "editor/import/TextureBaker.hpp"
#include "editor/meta/AssetMetaHeader.hpp"
#include "engine/resources/binary/TextureBinary.hpp"
#include "stb_image.h"
#include "stb_image_resize2.h"
#include "stb_image_write.h"

namespace {

using tryengine::resources::MipInfo;
using tryengine::resources::TextureBinary;
using tryengine::resources::TextureFormat;
using tryengine::resources::TextureHeader;
using tryengine::resources::VkFilter;
using tryengine::resources::VkSamplerAddressMode;
using tryengine::resources::VkSamplerMipmapMode;

int failures = 0;

void Check(bool ok, const char* what) {
    if (!ok) {
        std::printf("FAIL: %s\n", what);
        ++failures;
    }
}

std::vector<uint8_t> ReadFile(const char* path) {
    std::vector<uint8_t> bytes;
    FILE* file = std::fopen(path, "rb");
    if (!file)
        return bytes;
    std::fseek(file, 0, SEEK_END);
    const long size = std::ftell(file);
    std::fseek(file, 0, SEEK_SET);
    if (size > 0) {
        bytes.resize(static_cast<size_t>(size));
        if (std::fread(bytes.data(), 1, bytes.size(), file) != bytes.size())
            bytes.clear();
    }
    std::fclose(file);
    return bytes;
}

// A recognizable image: red/green gradient plus a transparent border and a checker patch, so a
// wrong channel order or a lost alpha shows up in the summary numbers.
std::vector<uint8_t> MakeSyntheticRgba(int width, int height) {
    std::vector<uint8_t> rgba(static_cast<size_t>(width) * height * 4);
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            uint8_t* px = &rgba[(static_cast<size_t>(y) * width + x) * 4];
            px[0] = static_cast<uint8_t>(x * 255 / std::max(1, width - 1));
            px[1] = static_cast<uint8_t>(y * 255 / std::max(1, height - 1));
            px[2] = static_cast<uint8_t>(((x / 8) + (y / 8)) % 2 == 0 ? 40 : 200);
            const bool border = x < 2 || y < 2 || x >= width - 2 || y >= height - 2;
            px[3] = static_cast<uint8_t>(border ? 0 : 255);
        }
    }
    return rgba;
}

uint32_t MipCountFor(uint32_t width, uint32_t height) {
    uint32_t count = 1;
    while (width > 1 || height > 1) {
        width = width > 1 ? width / 2 : 1;
        height = height > 1 ? height / 2 : 1;
        ++count;
    }
    return count;
}

// Independent expectation of one mip's payload size, derived from the format only.
uint64_t ExpectedMipSize(TextureFormat format, uint32_t width, uint32_t height) {
    uint32_t block = 1;
    uint32_t bytes_per_block = 4;
    switch (format) {
        case TextureFormat::VK_FORMAT_R8_UNORM:
            bytes_per_block = 1;
            break;
        case TextureFormat::VK_FORMAT_R8G8_UNORM:
            bytes_per_block = 2;
            break;
        case TextureFormat::VK_FORMAT_R16_UNORM:
            bytes_per_block = 2;
            break;
        case TextureFormat::VK_FORMAT_R32_SFLOAT:
            bytes_per_block = 4;
            break;
        case TextureFormat::VK_FORMAT_BC1_RGBA_UNORM_BLOCK:
        case TextureFormat::VK_FORMAT_BC1_RGBA_SRGB_BLOCK:
        case TextureFormat::VK_FORMAT_BC4_UNORM_BLOCK:
            block = 4;
            bytes_per_block = 8;
            break;
        case TextureFormat::VK_FORMAT_BC3_UNORM_BLOCK:
        case TextureFormat::VK_FORMAT_BC3_SRGB_BLOCK:
        case TextureFormat::VK_FORMAT_BC7_UNORM_BLOCK:
        case TextureFormat::VK_FORMAT_BC7_SRGB_BLOCK:
            block = 4;
            bytes_per_block = 16;
            break;
        case TextureFormat::VK_FORMAT_R8G8B8A8_UNORM:
        case TextureFormat::VK_FORMAT_R8G8B8A8_SRGB:
        default:
            bytes_per_block = 4;
            break;
    }
    const uint32_t bx = (width + block - 1) / block;
    const uint32_t by = (height + block - 1) / block;
    return static_cast<uint64_t>(bx) * by * bytes_per_block;
}

struct Case {
    const char* name;
    tryeditor::TextureImportSettings settings;
    uint32_t expected_width;
    uint32_t expected_height;
    TextureFormat expected_format;
};

void RunCase(const Case& test, eastl::span<const uint8_t> encoded) {
    auto baked = tryeditor::BakeTexture(encoded, test.settings);
    if (!baked.has_value()) {
        std::printf("FAIL: %s: %s\n", test.name, baked.error().Message());
        ++failures;
        return;
    }

    auto unpacked = TextureBinary::UnpackFull(eastl::span<const uint8_t>(baked->bytes.data(), baked->bytes.size()));
    if (!unpacked.has_value()) {
        std::printf("FAIL: %s: UnpackFull: %s\n", test.name, unpacked.error().Message());
        ++failures;
        return;
    }

    const TextureHeader& header = unpacked->header;
    std::printf("  %-16s %4ux%-4u mips %u  format %3u  %7zu bytes\n", test.name, header.width, header.height,
                header.mip_count, static_cast<uint32_t>(header.format), baked->bytes.size());

    Check(header.width == test.expected_width && header.height == test.expected_height, "dimensions match settings");
    Check(header.format == test.expected_format, "format matches settings");
    Check(header.mip_count == (test.settings.generate_mips ? MipCountFor(header.width, header.height) : 1),
          "mip count follows the settings");
    Check(unpacked->mips.size() == header.mip_count, "mip table has one entry per level");

    uint64_t sum = 0;
    uint32_t w = header.width;
    uint32_t h = header.height;
    for (const auto& mip : unpacked->mips) {
        sum += mip.size;
        Check(mip.size == ExpectedMipSize(header.format, w, h), "mip payload size matches its format");
        w = w > 1 ? w / 2 : 1;
        h = h > 1 ? h / 2 : 1;
    }
    Check(header.mip_table_offset == sizeof(TextureHeader), "mip table follows the header");
    Check(header.mip_table_size == header.mip_count * sizeof(MipInfo), "mip table size matches the level count");
    Check(header.mip_table_offset + header.mip_table_size + sum == baked->bytes.size(),
          "artifact size is header + mip table + payload");
    Check(baked->stats.width == header.width && baked->stats.height == header.height &&
              baked->stats.mip_count == header.mip_count,
          "reported stats match the artifact");
}

const unsigned char kHeight16Png[] = {
    137, 80,  78,  71,  13,  10,  26,  10,  0,   0,   0,   13,  73,  72,  68,  82,  0,   0,   0,   8,   0,   0,
    0,   8,   16,  0,   0,   0,   0,   177, 244, 61,  20,  0,   0,   0,   134, 73,  68,  65,  84,  120, 156, 45,
    197, 49,  14,  193, 96,  28,  198, 225, 223, 219, 54,  41,  161, 241, 85,  19,  155, 32,  97,  67,  226, 0,
    130, 88,  152, 184, 129, 163, 52,  70,  27,  187, 91,  136, 43,  88,  141, 98,  54,  139, 89,  234, 243, 183,
    120, 150, 7,   64,  4,   132, 152, 144, 28,  114, 202, 250, 73,  117, 117, 145, 230, 235, 209, 187, 114, 14,
    94,  223, 77,  169, 24,  222, 174, 131, 99,  227, 228, 118, 233, 3,   98,  18,  154, 140, 201, 41,  228, 67,
    79,  108, 53,  223, 242, 19,  159, 63,  237, 110, 70,  10,  25,  61,  150, 28,  212, 9,   102, 209, 182, 44,
    234, 234, 106, 161, 189, 218, 50,  111, 31,  43,  64,  68,  56,  166, 255, 248, 1,   147, 175, 36,  210, 66,
    142, 69,  230, 0,   0,   0,   0,   73,  69,  78,  68,  174, 66,  96,  130,
};
const uint16_t kHeight16Values[] = {
    0,     1,     2,     3,     255,   256,   257,   4096,  4097, 9005, 12345, 32767, 32768, 50000, 62537, 65534,
    65535, 33333, 11111, 22222, 44444, 55555, 1234,  4321,  7,    13,   29,    61,    127,   251,   509,   1021,
    2047,  4093,  8189,  16381, 32749, 65497, 65535, 17,    19,   37,   73,    145,   289,   577,   1153,  2305,
    4609,  9217,  18433, 36865, 8193,  65533, 65532, 65531, 1,    4,    16,    64,    256,   1024,  4096,  16384,
};

}  // namespace

int main(int argc, char** argv) {
    // Input: a PNG on the command line, or a synthetic image encoded to PNG in memory so the
    // probe exercises the same decode path as a real import.
    std::vector<uint8_t> encoded;
    const char* meta_path = nullptr;
    for (int i = 1; i < argc; ++i)
        if (std::strcmp(argv[i], "--meta") == 0 && i + 1 < argc)
            meta_path = argv[++i];

    if (argc > 1 && argv[1][0] != '-') {
        encoded = ReadFile(argv[1]);
        if (encoded.empty()) {
            std::printf("FAIL: cannot read '%s'\n", argv[1]);
            return 1;
        }
        std::printf("image: %s (%zu bytes)\n", argv[1], encoded.size());
    } else {
        const int width = 64;
        const int height = 64;
        const auto rgba = MakeSyntheticRgba(width, height);
        int png_size = 0;
        unsigned char* png = stbi_write_png_to_mem(rgba.data(), width * 4, width, height, 4, &png_size);
        if (png == nullptr || png_size <= 0) {
            std::printf("FAIL: stbi_write_png_to_mem\n");
            return 1;
        }
        encoded.assign(png, png + png_size);
        STBIW_FREE(png);
        std::printf("image: synthetic %dx%d PNG (%zu bytes)\n", width, height, encoded.size());
    }

    tryeditor::TextureImportSettings base;
    tryeditor::TextureImportSettings no_mips = base;
    no_mips.generate_mips = false;
    tryeditor::TextureImportSettings clamped = base;
    clamped.max_size = 32;
    tryeditor::TextureImportSettings bc7 = base;
    bc7.format = "bc7_srgb";
    tryeditor::TextureImportSettings r8 = base;
    r8.format = "r8";
    r8.generate_mips = false;
    tryeditor::TextureImportSettings r16 = base;
    r16.format = "r16";
    tryeditor::TextureImportSettings r32 = base;
    r32.format = "r32";
    r32.generate_mips = false;
    tryeditor::TextureImportSettings ui_sprite = base;
    ui_sprite.format = "rgba8_srgb";
    ui_sprite.generate_mips = false;
    ui_sprite.filter = "nearest";
    ui_sprite.wrap = "clamp";

    const Case cases[] = {
        {"rgba8_srgb+mips", base, 64, 64, TextureFormat::VK_FORMAT_R8G8B8A8_SRGB},
        {"no mips", no_mips, 64, 64, TextureFormat::VK_FORMAT_R8G8B8A8_SRGB},
        {"max_size 32", clamped, 32, 32, TextureFormat::VK_FORMAT_R8G8B8A8_SRGB},
        {"bc7_srgb", bc7, 64, 64, TextureFormat::VK_FORMAT_BC7_SRGB_BLOCK},
        {"r8 no mips", r8, 64, 64, TextureFormat::VK_FORMAT_R8_UNORM},
        {"r16+mips", r16, 64, 64, TextureFormat::VK_FORMAT_R16_UNORM},
        {"r32 no mips", r32, 64, 64, TextureFormat::VK_FORMAT_R32_SFLOAT},
        {"ui sprite", ui_sprite, 64, 64, TextureFormat::VK_FORMAT_R8G8B8A8_SRGB},
    };

    for (const auto& test : cases)
        RunCase(test, eastl::span<const uint8_t>(encoded.data(), encoded.size()));

    // The sampler is part of the artifact: an importer that forgets it silently samples wrong.
    auto sprite = tryeditor::BakeTexture(eastl::span<const uint8_t>(encoded.data(), encoded.size()), ui_sprite);
    if (sprite.has_value()) {
        auto unpacked =
            TextureBinary::UnpackFull(eastl::span<const uint8_t>(sprite->bytes.data(), sprite->bytes.size()));
        Check(unpacked.has_value(), "ui sprite unpacks");
        if (unpacked.has_value()) {
            const auto& sampler = unpacked->header.sampler;
            Check(sampler.min_filter == VkFilter::VK_FILTER_NEAREST, "sampler min filter follows the settings");
            Check(sampler.mag_filter == VkFilter::VK_FILTER_NEAREST, "sampler mag filter follows the settings");
            Check(sampler.mipmap_mode == VkSamplerMipmapMode::VK_SAMPLER_MIPMAP_MODE_NEAREST,
                  "a texture without mips samples without mip filtering");
            Check(sampler.address_mode_u == VkSamplerAddressMode::VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                  "sampler wrap follows the settings");
        }
    } else {
        Check(false, "ui sprite bakes");
    }

    // 16-bit source -> r16 must keep the source values, not round them to 8 bits. The PNG is
    // embedded so this runs without a fixture file; r32 must carry the same values as floats.
    for (const char* format : {"r16", "r32"}) {
        tryeditor::TextureImportSettings settings = base;
        settings.format = format;
        settings.generate_mips = false;
        auto baked16 = tryeditor::BakeTexture(eastl::span<const uint8_t>(kHeight16Png, sizeof(kHeight16Png)), settings);
        Check(baked16.has_value(), "a 16-bit PNG bakes");
        if (!baked16.has_value()) {
            baked16.error().Discard();
            continue;
        }
        auto unpacked16 =
            TextureBinary::UnpackFull(eastl::span<const uint8_t>(baked16->bytes.data(), baked16->bytes.size()));
        Check(unpacked16.has_value(), "the 16-bit artifact unpacks");
        if (!unpacked16.has_value()) {
            unpacked16.error().Discard();
            continue;
        }
        Check(unpacked16->header.width == 8 && unpacked16->header.height == 8, "16-bit source dimensions");
        Check(unpacked16->mips.size() == 1, "16-bit source without mips");
        const auto& mip = unpacked16->mips.front();
        if (format[1] == '1') {
            Check(unpacked16->header.format == TextureFormat::VK_FORMAT_R16_UNORM, "r16 format");
            Check(mip.size == sizeof(kHeight16Values), "r16 mip is two bytes per pixel");
            bool exact = mip.size == sizeof(kHeight16Values);
            for (size_t i = 0; exact && i < std::size(kHeight16Values); ++i) {
                const uint16_t value =
                    static_cast<uint16_t>(mip.data[i * 2]) | static_cast<uint16_t>(mip.data[i * 2 + 1]) << 8;
                exact = value == kHeight16Values[i];
            }
            Check(exact, "r16 keeps every source 16-bit value");
        } else {
            Check(unpacked16->header.format == TextureFormat::VK_FORMAT_R32_SFLOAT, "r32 format");
            Check(mip.size == 8 * 8 * sizeof(float), "r32 mip is four bytes per pixel");
            bool close = mip.size == 8 * 8 * sizeof(float);
            for (size_t i = 0; close && i < std::size(kHeight16Values); ++i) {
                float value = 0.0f;
                std::memcpy(&value, mip.data.data() + i * 4, sizeof(value));
                const float expected = static_cast<float>(kHeight16Values[i]) / 65535.0f;
                close = value == expected;
            }
            Check(close, "r32 carries the source 16-bit values as floats");
        }
    }

    // A real .meta from the project: the importer must read exactly these field names, because a
    // parse failure would fall back to defaults and re-bake the asset with a different look.
    if (meta_path != nullptr) {
        const auto meta_file = ReadFile(meta_path);
        auto parsed_meta = tryeditor::ParseAssetMeta<tryeditor::TextureImportSettings>(
            eastl::span<const uint8_t>(meta_file.data(), meta_file.size()));
        Check(parsed_meta.has_value(), "the .meta parses as texture import settings");
        if (parsed_meta.has_value()) {
            const auto& meta = *parsed_meta;
            std::printf("meta: %s\n  importer %s  guid %llu\n  format %s  mips %s  max_size %u  filter %s  wrap %s\n",
                        meta_path, meta.header.importer_type.c_str(), static_cast<unsigned long long>(meta.header.guid),
                        meta.settings.format.c_str(), meta.settings.generate_mips ? "on" : "off",
                        meta.settings.max_size, meta.settings.filter.c_str(), meta.settings.wrap.c_str());
            Check(meta.header.importer_type == "TextureImporter", "the .meta names the texture importer");
            Check(!meta.settings.format.empty(), "the .meta carries a format");
        } else {
            {
                const auto message = parsed_meta.error().Message();
                std::printf("  meta error: %.*s\n", static_cast<int>(message.size()), message.data());
            }
            parsed_meta.error().Discard();
        }
    }

    // Unknown names are an import error, not a silently different texture.
    auto bad_format = tryeditor::TextureImportSettings{};
    bad_format.format = "dxt9";
    Check(!tryeditor::BakeTexture(eastl::span<const uint8_t>(encoded.data(), encoded.size()), bad_format).has_value(),
          "an unknown format is rejected");
    auto bad_wrap = tryeditor::TextureImportSettings{};
    bad_wrap.wrap = "tile";
    Check(!tryeditor::BakeTexture(eastl::span<const uint8_t>(encoded.data(), encoded.size()), bad_wrap).has_value(),
          "an unknown wrap is rejected");
    auto empty = tryeditor::BakeTexture(eastl::span<const uint8_t>(), base);
    Check(!empty.has_value(), "an empty source is rejected");

    // The importer reads the settings back from the .meta with the shared codec, so the field
    // names are a contract: a rename here silently resets every texture to the default settings.
    tryeditor::AssetMeta<tryeditor::TextureImportSettings> meta;
    meta.header.guid = 0xC83E1B7A4D2F9A11ull;
    meta.header.importer_type = "TextureImporter";
    meta.settings = ui_sprite;
    const eastl::vector<uint8_t> meta_bytes = tryeditor::WriteAssetMeta(meta);
    Check(!meta_bytes.empty(), "texture meta serializes");
    if (!meta_bytes.empty()) {
        auto parsed = tryeditor::ParseAssetMeta<tryeditor::TextureImportSettings>(
            eastl::span<const uint8_t>(meta_bytes.data(), meta_bytes.size()));
        Check(parsed.has_value(), "texture meta reads back");
        if (parsed.has_value()) {
            Check(parsed->header.guid == meta.header.guid, "meta keeps the guid");
            Check(parsed->settings.format == "rgba8_srgb", "meta keeps the format");
            Check(!parsed->settings.generate_mips, "meta keeps the mip policy");
            Check(parsed->settings.filter == "nearest" && parsed->settings.wrap == "clamp", "meta keeps the sampler");
        } else {
            {
                const auto message = parsed.error().Message();
                std::printf("  meta error: %.*s\n", static_cast<int>(message.size()), message.data());
            }
            parsed.error().Discard();
        }
    }

    if (failures != 0) {
        std::printf("TEXTURE PROBE FAILED (%d checks)\n", failures);
        return 1;
    }
    std::printf("TEXTURE PROBE OK\n");
    return 0;
}
