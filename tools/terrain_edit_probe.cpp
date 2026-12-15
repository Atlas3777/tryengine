// Checks the editor terrain layer without launching the editor: the brush touches only its
// radius, a stroke record restores before/after bit-exactly, the PNG encoder writes 16-bit
// samples, and the CPU raycast finds the height field. Built on demand into tools/agent/.tmp.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "editor/terrain/TerrainEditing.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "lodepng.h"

namespace {

using tryeditor::terrain::ApplyBrushToHeightmap;
using tryeditor::terrain::ApplyHeightmapPatch;
using tryeditor::terrain::BrushDab;
using tryeditor::terrain::BrushMode;
using tryeditor::terrain::EncodeHeightmapPatch;
using tryeditor::terrain::EncodeHeightmapPng;
using tryeditor::terrain::RaycastHeightmap;
using tryeditor::terrain::StrokeBefore;
using tryengine::graphics::Heightmap;

int g_failures = 0;

void Check(bool ok, const char* what) {
    if (!ok) {
        ++g_failures;
        std::printf("FAIL: %s\n", what);
    }
}

Heightmap MakeHeightmap(uint32_t width, uint32_t height, float value) {
    Heightmap map;
    map.width = width;
    map.height = height;
    map.revision = 1;
    map.heights.assign(static_cast<size_t>(width) * height, value);
    return map;
}

bool SameBits(float a, float b) {
    return std::memcmp(&a, &b, sizeof(float)) == 0;
}

}  // namespace

int main() {
    Heightmap heightmap = MakeHeightmap(16, 16, 0.5f);
    const float original = 0.5f;
    StrokeBefore before;

    BrushDab dab;
    dab.mode = BrushMode::Raise;
    dab.size_x = 16.0f;
    dab.size_y = 16.0f;
    dab.height_scale = 10.0f;
    dab.radius = 4.0f;
    dab.strength = 0.5f;
    dab.falloff = 0.5f;
    dab.delta_seconds = 0.25f;
    Check(ApplyBrushToHeightmap(heightmap, dab, before), "raise changes the touched samples");
    Check(heightmap.revision > 1, "a changed heightmap bumps its revision");
    Check(!before.empty(), "the stroke records the touched samples");
    Check(heightmap.heights[0] == original, "a sample outside the radius stays untouched");
    float maximum = 0.0f;
    for (const float value : heightmap.heights)
        maximum = std::max(maximum, value);
    Check(maximum > original, "the centre of the brush rises");

    const std::string patch = EncodeHeightmapPatch(heightmap, before).c_str();
    Check(!patch.empty(), "the stroke encodes a patch");
    Check(ApplyHeightmapPatch(heightmap, eastl::string_view(patch.data(), patch.size()), false),
          "the patch applies its before half");
    Check(SameBits(heightmap.heights[8 * 16 + 8], original), "undo restores the exact sample value");
    Check(ApplyHeightmapPatch(heightmap, eastl::string_view(patch.data(), patch.size()), true),
          "the patch applies its after half");
    Check(heightmap.heights[8 * 16 + 8] > original, "redo restores the raised sample");

    Heightmap mismatch = MakeHeightmap(8, 8, 0.0f);
    Check(!ApplyHeightmapPatch(mismatch, eastl::string_view(patch.data(), patch.size()), false),
          "a patch does not apply to another resolution");

    eastl::string png;
    Check(EncodeHeightmapPng(heightmap, png), "the heightmap encodes to PNG");
    Check(
        png.size() > 8 && static_cast<unsigned char>(png[0]) == 0x89 && png[1] == 'P' && png[2] == 'N' && png[3] == 'G',
        "the encoded bytes start with the PNG signature");
    unsigned char* decoded = nullptr;
    unsigned decoded_width = 0;
    unsigned decoded_height = 0;
    const unsigned decode_error =
        lodepng_decode_memory(&decoded, &decoded_width, &decoded_height,
                              reinterpret_cast<const unsigned char*>(png.data()), png.size(), LCT_GREY, 16);
    Check(decode_error == 0 && decoded_width == 16 && decoded_height == 16, "the PNG decodes back as 16-bit grey");
    if (decoded != nullptr) {
        const float sample = heightmap.heights[8 * 16 + 8];
        const uint16_t expected = static_cast<uint16_t>(sample * 65535.0f + 0.5f);
        const uint16_t decoded_value = static_cast<uint16_t>(decoded[(8 * 16 + 8) * 2] << 8) |
                                       static_cast<uint16_t>(decoded[(8 * 16 + 8) * 2 + 1]);
        Check(decoded_value == expected, "the 16-bit value survives the PNG round trip");
    }
    std::free(decoded);

    Heightmap flat = MakeHeightmap(8, 8, 0.25f);
    const auto hit = RaycastHeightmap(flat, 0.0f, 0.0f, 16.0f, 16.0f, 4.0f, 0.0f, 0.0f, 0.0f, 10.0f, 0.0f, 0.0f, -1.0f);
    Check(hit.hit, "a vertical ray hits a flat terrain");
    Check(std::fabs(hit.z - 1.0f) < 0.02f, "the hit lies on the terrain surface");
    Check(std::fabs(hit.distance - 9.0f) < 0.02f, "the hit distance matches the surface");
    const auto miss =
        RaycastHeightmap(flat, 0.0f, 0.0f, 16.0f, 16.0f, 4.0f, 0.0f, 100.0f, 0.0f, 10.0f, 0.0f, 0.0f, -1.0f);
    Check(!miss.hit, "a ray outside the terrain misses");

    if (g_failures == 0) {
        std::printf("terrain-edit-probe: ok\n");
        return 0;
    }
    std::printf("terrain-edit-probe: %d failure(s)\n", g_failures);
    return 1;
}
