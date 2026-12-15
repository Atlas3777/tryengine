#include "editor/terrain/TerrainEditing.hpp"

#include <EASTL/algorithm.h>
#include <EASTL/vector.h>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <utility>

#include "engine/core/FormatUtils.h"
#include "engine/core/Log.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "engine/resources/ResourceManager.hpp"
#include "lodepng.h"

namespace tryeditor::terrain {

using tryengine::graphics::Heightmap;

namespace {

struct PendingSample {
    uint32_t index = 0;
    float value = 0.0f;
};

uint32_t FloatBits(float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    return bits;
}

float BitsFloat(uint32_t bits) {
    float value = 0.0f;
    std::memcpy(&value, &bits, sizeof(value));
    return value;
}

float Clamp01(float value) {
    return eastl::max(0.0f, eastl::min(1.0f, value));
}

float BrushWeight(float distance_ratio, float falloff) {
    const float clamped = eastl::max(0.0f, eastl::min(1.0f, distance_ratio));
    return std::pow(1.0f - clamped, 1.0f + 4.0f * Clamp01(falloff));
}

bool NextToken(eastl::string_view text, size_t& at, eastl::string_view& token) {
    while (at < text.size() && (text[at] == ' ' || text[at] == '\n' || text[at] == '\r' || text[at] == '\t'))
        ++at;
    if (at >= text.size())
        return false;
    const size_t start = at;
    while (at < text.size() && text[at] != ' ' && text[at] != '\n' && text[at] != '\r' && text[at] != '\t')
        ++at;
    token = text.substr(start, at - start);
    return true;
}

bool ParseUnsigned(eastl::string_view token, int base, uint32_t& out) {
    if (token.empty())
        return false;
    uint32_t value = 0;
    const auto result = std::from_chars(token.data(), token.data() + token.size(), value, base);
    if (result.ec != std::errc{} || result.ptr != token.data() + token.size())
        return false;
    out = value;
    return true;
}

void InvalidateHeightmap(Heightmap& heightmap) {
    ++heightmap.revision;
    if (heightmap.revision == 0)
        heightmap.revision = 1;
}

//! Луч против AABB. Возвращает отрезок параметра, на котором луч внутри коробки.
bool IntersectAabb(float ox, float oy, float oz, float dx, float dy, float dz, float min_x, float min_y, float min_z,
                   float max_x, float max_y, float max_z, float& t0, float& t1) {
    float enter = 0.0f;
    float exit = 1.0e30f;
    const float origins[3] = {ox, oy, oz};
    const float directions[3] = {dx, dy, dz};
    const float lows[3] = {min_x, min_y, min_z};
    const float highs[3] = {max_x, max_y, max_z};
    for (int axis = 0; axis < 3; ++axis) {
        const float o = origins[axis];
        const float d = directions[axis];
        if (std::fabs(d) < 1.0e-8f) {
            if (o < lows[axis] || o > highs[axis])
                return false;
            continue;
        }
        float near = (lows[axis] - o) / d;
        float far = (highs[axis] - o) / d;
        if (near > far)
            std::swap(near, far);
        enter = eastl::max(enter, near);
        exit = eastl::min(exit, far);
        if (enter > exit)
            return false;
    }
    if (exit <= 0.0f)
        return false;
    t0 = enter;
    t1 = exit;
    return true;
}

}  // namespace

bool ApplyBrushToHeightmap(Heightmap& heightmap, const BrushDab& dab, StrokeBefore& before) {
    if (!heightmap.Valid() || heightmap.width < 2 || heightmap.height < 2)
        return false;
    if (dab.delta_seconds <= 0.0f || dab.radius <= 0.0f || dab.strength <= 0.0f)
        return false;
    if (dab.size_x <= 0.0f || dab.size_y <= 0.0f)
        return false;

    const float step_x = dab.size_x / static_cast<float>(heightmap.width - 1);
    const float step_y = dab.size_y / static_cast<float>(heightmap.height - 1);
    const float local_x = dab.center_x - dab.origin_x + dab.size_x * 0.5f;
    const float local_y = dab.center_y - dab.origin_y + dab.size_y * 0.5f;

    const float min_x = local_x - dab.radius;
    const float max_x = local_x + dab.radius;
    const float min_y = local_y - dab.radius;
    const float max_y = local_y + dab.radius;

    const int first_x = eastl::max(0, static_cast<int>(std::floor(min_x / step_x)));
    const int last_x = eastl::min(static_cast<int>(heightmap.width) - 1, static_cast<int>(std::ceil(max_x / step_x)));
    const int first_y = eastl::max(0, static_cast<int>(std::floor(min_y / step_y)));
    const int last_y = eastl::min(static_cast<int>(heightmap.height) - 1, static_cast<int>(std::ceil(max_y / step_y)));
    if (first_x > last_x || first_y > last_y)
        return false;

    const float flatten_scale = std::fabs(dab.height_scale) > 1.0e-6f ? dab.height_scale : 1.0f;
    const float flatten_target = Clamp01((dab.target_height - dab.height_offset) / flatten_scale);
    const float rate = Clamp01(dab.strength) * dab.delta_seconds;

    eastl::vector<PendingSample> pending;
    pending.reserve(static_cast<size_t>(last_x - first_x + 1) * static_cast<size_t>(last_y - first_y + 1));

    for (int y = first_y; y <= last_y; ++y) {
        const float sample_y = static_cast<float>(y) * step_y;
        for (int x = first_x; x <= last_x; ++x) {
            const float sample_x = static_cast<float>(x) * step_x;
            const float dx = sample_x - local_x;
            const float dy = sample_y - local_y;
            const float distance = std::sqrt(dx * dx + dy * dy);
            if (distance > dab.radius)
                continue;

            const float weight = BrushWeight(distance / dab.radius, dab.falloff);
            if (weight <= 0.0f)
                continue;

            const uint32_t index = static_cast<uint32_t>(y) * heightmap.width + static_cast<uint32_t>(x);
            const float current = heightmap.heights[index];
            float value = current;

            switch (dab.mode) {
                case BrushMode::Raise:
                    value = current + rate * weight;
                    break;
                case BrushMode::Lower:
                    value = current - rate * weight;
                    break;
                case BrushMode::Smooth: {
                    float sum = 0.0f;
                    float count = 0.0f;
                    for (int oy = -1; oy <= 1; ++oy) {
                        const int ny = eastl::max(0, eastl::min(static_cast<int>(heightmap.height) - 1, y + oy));
                        for (int ox = -1; ox <= 1; ++ox) {
                            const int nx = eastl::max(0, eastl::min(static_cast<int>(heightmap.width) - 1, x + ox));
                            sum += heightmap.heights[static_cast<uint32_t>(ny) * heightmap.width + nx];
                            count += 1.0f;
                        }
                    }
                    const float average = sum / count;
                    const float blend = eastl::min(1.0f, rate * 4.0f * weight);
                    value = current + (average - current) * blend;
                    break;
                }
                case BrushMode::Flatten: {
                    const float blend = eastl::min(1.0f, rate * 2.0f * weight);
                    value = current + (flatten_target - current) * blend;
                    break;
                }
            }

            value = Clamp01(value);
            if (FloatBits(value) == FloatBits(current))
                continue;

            if (before.find(index) == before.end())
                before[index] = current;
            pending.push_back(PendingSample{index, value});
        }
    }

    if (pending.empty())
        return false;
    for (const PendingSample& sample : pending)
        heightmap.heights[sample.index] = sample.value;
    InvalidateHeightmap(heightmap);
    return true;
}

eastl::string EncodeHeightmapPatch(const Heightmap& heightmap, const StrokeBefore& before) {
    if (!heightmap.Valid() || before.empty())
        return {};

    eastl::vector<eastl::string> lines;
    lines.reserve(before.size());
    for (const auto& [index, original] : before) {
        if (index >= heightmap.heights.size())
            continue;
        const float current = heightmap.heights[index];
        if (FloatBits(current) == FloatBits(original))
            continue;
        lines.push_back(tryengine::fmt::format("{:08x} {:08x} {:08x}", index, FloatBits(original), FloatBits(current)));
    }
    if (lines.empty())
        return {};

    eastl::string patch;
    patch.reserve(64 + lines.size() * 27);
    tryengine::fmt::format_append(patch, "HMP1 {} {} {}\n", heightmap.width, heightmap.height, lines.size());
    for (const eastl::string& line : lines) {
        patch += line;
        patch += '\n';
    }
    return patch;
}

bool ApplyHeightmapPatch(Heightmap& heightmap, eastl::string_view patch, bool redo) {
    if (!heightmap.Valid() || patch.empty())
        return false;

    struct Entry {
        uint32_t index = 0;
        float before = 0.0f;
        float after = 0.0f;
    };

    eastl::vector<Entry> entries;

    size_t at = 0;
    eastl::string_view token;
    if (!NextToken(patch, at, token) || token != "HMP1")
        return false;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t count = 0;
    if (!NextToken(patch, at, token) || !ParseUnsigned(token, 10, width) || !NextToken(patch, at, token) ||
        !ParseUnsigned(token, 10, height) || !NextToken(patch, at, token) || !ParseUnsigned(token, 10, count))
        return false;
    if (width != heightmap.width || height != heightmap.height || count > heightmap.heights.size())
        return false;

    entries.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t index = 0;
        uint32_t before_bits = 0;
        uint32_t after_bits = 0;
        if (!NextToken(patch, at, token) || !ParseUnsigned(token, 16, index) || !NextToken(patch, at, token) ||
            !ParseUnsigned(token, 16, before_bits) || !NextToken(patch, at, token) ||
            !ParseUnsigned(token, 16, after_bits))
            return false;
        if (index >= heightmap.heights.size())
            return false;
        entries.push_back(Entry{index, BitsFloat(before_bits), BitsFloat(after_bits)});
    }

    bool changed = false;
    for (const Entry& entry : entries) {
        const float value = redo ? entry.after : entry.before;
        if (FloatBits(heightmap.heights[entry.index]) != FloatBits(value)) {
            heightmap.heights[entry.index] = value;
            changed = true;
        }
    }
    if (changed)
        InvalidateHeightmap(heightmap);
    return true;
}

bool EncodeHeightmapPng(const Heightmap& heightmap, eastl::string& png) {
    if (!heightmap.Valid())
        return false;
    eastl::vector<uint8_t> image(static_cast<size_t>(heightmap.width) * heightmap.height * 2);
    for (size_t i = 0; i < heightmap.heights.size(); ++i) {
        const float normalized = Clamp01(heightmap.heights[i]);
        const uint16_t value = static_cast<uint16_t>(normalized * 65535.0f + 0.5f);
        image[i * 2] = static_cast<uint8_t>(value >> 8);
        image[i * 2 + 1] = static_cast<uint8_t>(value & 0xffu);
    }

    unsigned char* encoded = nullptr;
    size_t encoded_size = 0;
    const unsigned error =
        lodepng_encode_memory(&encoded, &encoded_size, image.data(), heightmap.width, heightmap.height, LCT_GREY, 16);
    if (error != 0) {
        LogError("Heightmap PNG encode failed: {}", lodepng_error_text(error));
        return false;
    }
    png.assign(reinterpret_cast<const char*>(encoded), encoded_size);
    free(encoded);
    return true;
}

RayHit RaycastHeightmap(const Heightmap& heightmap, float origin_x, float origin_y, float size_x, float size_y,
                        float height_scale, float height_offset, float ray_ox, float ray_oy, float ray_oz, float ray_dx,
                        float ray_dy, float ray_dz) {
    RayHit hit;
    if (!heightmap.Valid() || size_x <= 0.0f || size_y <= 0.0f)
        return hit;

    const float min_x = origin_x - size_x * 0.5f;
    const float max_x = origin_x + size_x * 0.5f;
    const float min_y = origin_y - size_y * 0.5f;
    const float max_y = origin_y + size_y * 0.5f;
    const float height_end = height_offset + height_scale;
    const float min_z = eastl::min(height_offset, height_end);
    const float max_z = eastl::max(height_offset, height_end);

    float t0 = 0.0f;
    float t1 = 0.0f;
    if (!IntersectAabb(ray_ox, ray_oy, ray_oz, ray_dx, ray_dy, ray_dz, min_x, min_y, min_z, max_x, max_y, max_z, t0,
                       t1))
        return hit;

    const auto sample_height = [&](float x, float y) {
        const float u = (x - origin_x + size_x * 0.5f) / size_x;
        const float v = (y - origin_y + size_y * 0.5f) / size_y;
        return heightmap.Sample(u, v) * height_scale + height_offset;
    };
    const auto surface_gap = [&](float t) {
        const float x = ray_ox + ray_dx * t;
        const float y = ray_oy + ray_dy * t;
        const float z = ray_oz + ray_dz * t;
        return z - sample_height(x, y);
    };

    const float texel_x = size_x / static_cast<float>(eastl::max(1u, heightmap.width - 1u));
    const float texel_y = size_y / static_cast<float>(eastl::max(1u, heightmap.height - 1u));
    const float step = eastl::max(0.05f, eastl::min(texel_x, texel_y) * 0.5f);

    float previous_t = t0;
    float previous_gap = surface_gap(previous_t);
    if (previous_gap == 0.0f) {
        hit.hit = true;
        hit.x = ray_ox + ray_dx * previous_t;
        hit.y = ray_oy + ray_dy * previous_t;
        hit.z = ray_oz + ray_dz * previous_t;
        hit.distance = previous_t;
        return hit;
    }
    if (previous_gap < 0.0f)
        return hit;

    float t = previous_t;
    while (t < t1) {
        t = eastl::min(t1, t + step);
        const float gap = surface_gap(t);
        if (gap <= 0.0f) {
            float low = previous_t;
            float high = t;
            for (int i = 0; i < 24; ++i) {
                const float middle = (low + high) * 0.5f;
                if (surface_gap(middle) > 0.0f)
                    low = middle;
                else
                    high = middle;
            }
            const float root = (low + high) * 0.5f;
            hit.hit = true;
            hit.x = ray_ox + ray_dx * root;
            hit.y = ray_oy + ray_dy * root;
            hit.z = ray_oz + ray_dz * root;
            hit.distance = root;
            return hit;
        }
        previous_t = t;
        previous_gap = gap;
        if (t >= t1)
            break;
    }
    return hit;
}

TerrainEditing::TerrainEditing(tryengine::resources::ResourceManager& resources) : resources_(resources) {}

Heightmap* TerrainEditing::GetHeightmap(uint64_t heightmap_guid) {
    if (heightmap_guid == 0)
        return nullptr;
    return resources_.GetPointerExplicit<Heightmap>(heightmap_guid);
}

bool TerrainEditing::BeginStroke(uint64_t heightmap_guid) {
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    if (heightmap == nullptr || !heightmap->Valid()) {
        LogWarn("TerrainEditing: heightmap {} is not resident", heightmap_guid);
        return false;
    }
    State& state = states_[heightmap_guid];
    if (state.stroke_active) {
        LogWarn("TerrainEditing: heightmap {} already has an unfinished stroke", heightmap_guid);
        return false;
    }
    state.stroke_active = true;
    state.before.clear();
    return true;
}

bool TerrainEditing::ApplyBrush(uint64_t heightmap_guid, const BrushDab& dab) {
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    if (heightmap == nullptr)
        return false;
    auto it = states_.find(heightmap_guid);
    if (it == states_.end() || !it->second.stroke_active)
        return false;
    if (!ApplyBrushToHeightmap(*heightmap, dab, it->second.before))
        return false;
    it->second.dirty = true;
    return true;
}

eastl::string TerrainEditing::EndStroke(uint64_t heightmap_guid) {
    auto it = states_.find(heightmap_guid);
    if (it == states_.end() || !it->second.stroke_active)
        return {};
    it->second.stroke_active = false;
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    eastl::string patch;
    if (heightmap != nullptr)
        patch = EncodeHeightmapPatch(*heightmap, it->second.before);
    it->second.before.clear();
    return patch;
}

bool TerrainEditing::ApplyPatch(uint64_t heightmap_guid, eastl::string_view patch, bool redo) {
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    if (heightmap == nullptr)
        return false;
    if (!ApplyHeightmapPatch(*heightmap, patch, redo))
        return false;
    states_[heightmap_guid].dirty = true;
    return true;
}

bool TerrainEditing::IsDirty(uint64_t heightmap_guid) const {
    auto it = states_.find(heightmap_guid);
    return it != states_.end() && it->second.dirty;
}

void TerrainEditing::MarkSaved(uint64_t heightmap_guid) {
    states_[heightmap_guid].dirty = false;
}

bool TerrainEditing::SavePng(uint64_t heightmap_guid, const char* path) {
    if (path == nullptr || !*path)
        return false;
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    if (heightmap == nullptr)
        return false;
    eastl::string png;
    if (!EncodeHeightmapPng(*heightmap, png))
        return false;

    // Пишем во временный файл рядом и подменяем исходник только после успешной записи:
    // оборванная запись не должна оставить пользователя без старой карты высот.
    eastl::string temporary(path);
    temporary += ".terrain-tmp";
    {
        std::ofstream file(temporary.c_str(), std::ios::binary | std::ios::trunc);
        if (!file.is_open()) {
            LogError("TerrainEditing: cannot open '{}' for writing", temporary.c_str());
            return false;
        }
        file.write(png.data(), static_cast<std::streamsize>(png.size()));
        if (!file.good()) {
            LogError("TerrainEditing: write failed for '{}'", temporary.c_str());
            file.close();
            std::remove(temporary.c_str());
            return false;
        }
    }
    if (std::rename(temporary.c_str(), path) != 0) {
        LogError("TerrainEditing: cannot replace '{}'", path);
        std::remove(temporary.c_str());
        return false;
    }
    return true;
}

RayHit TerrainEditing::Raycast(uint64_t heightmap_guid, float origin_x, float origin_y, float size_x, float size_y,
                               float height_scale, float height_offset, float ray_ox, float ray_oy, float ray_oz,
                               float ray_dx, float ray_dy, float ray_dz) {
    Heightmap* heightmap = GetHeightmap(heightmap_guid);
    if (heightmap == nullptr)
        return {};
    return RaycastHeightmap(*heightmap, origin_x, origin_y, size_x, size_y, height_scale, height_offset, ray_ox, ray_oy,
                            ray_oz, ray_dx, ray_dy, ray_dz);
}

}  // namespace tryeditor::terrain
