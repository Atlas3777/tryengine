// Checks the committed editor primitive meshes without launching the editor: every
// `editor/assets/meshes/*.mesh` goes through the real `MeshBinary::Unpack`, its bounds are
// recomputed from the positions, every index is in range, and every triangle is wound so its
// geometric normal points the same way as its vertex normals (the renderer's back-face
// culling relies on this).
//
//   tools/agent/mesh-probe.sh
//
// Built on demand into tools/agent/.tmp; never part of the game or the editor.
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "engine/resources/binary/MeshBinary.hpp"

namespace {

using tryengine::resources::MeshAttributeFlags;
using tryengine::resources::MeshBinary;
using tryengine::resources::MeshHeader;

int failures = 0;

void Check(bool ok, const char* what, const char* file) {
    if (!ok) {
        std::printf("FAIL: %s: %s\n", file, what);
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

float Position(const uint8_t* data, uint32_t vertex, int axis) {
    float value = 0.0f;
    std::memcpy(&value, data + static_cast<size_t>(vertex) * 12 + static_cast<size_t>(axis) * 4, sizeof(float));
    return value;
}

struct Vec3 {
    float x;
    float y;
    float z;
};

Vec3 Sub(Vec3 a, Vec3 b) {
    return Vec3{a.x - b.x, a.y - b.y, a.z - b.z};
}

Vec3 Cross(Vec3 a, Vec3 b) {
    return Vec3{a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}

float Dot(Vec3 a, Vec3 b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

void CheckMesh(const char* path) {
    const std::vector<uint8_t> bytes = ReadFile(path);
    if (bytes.empty()) {
        std::printf("FAIL: %s cannot be read\n", path);
        ++failures;
        return;
    }

    auto unpacked = MeshBinary::Unpack(eastl::span<const uint8_t>(bytes.data(), bytes.size()));
    if (!unpacked.has_value()) {
        std::printf("FAIL: %s does not unpack\n", path);
        ++failures;
        return;
    }
    const auto& view = *unpacked;
    const MeshHeader& header = view.header;

    Check(header.vertex_count > 0, "has vertices", path);
    Check(header.index_count > 0, "has indices", path);
    const uint32_t flags = static_cast<uint32_t>(header.attribute_flags);
    Check((flags & static_cast<uint32_t>(MeshAttributeFlags::Normal)) != 0, "has per-vertex normals", path);
    Check((flags & static_cast<uint32_t>(MeshAttributeFlags::TexCoord0)) != 0, "has texcoord0", path);
    Check(header.attribute_stride == 8, "packs normal + texcoord0 into 8 bytes", path);

    const uint8_t* positions = view.position_data.data();
    const uint8_t* attributes = view.attribute_data.data();

    // Bounds in the header are what the editor's placement raycasts and prefab culling use.
    float bmin[3] = {1e30f, 1e30f, 1e30f};
    float bmax[3] = {-1e30f, -1e30f, -1e30f};
    for (uint32_t v = 0; v < header.vertex_count; ++v) {
        for (int axis = 0; axis < 3; ++axis) {
            const float value = Position(positions, v, axis);
            if (value < bmin[axis])
                bmin[axis] = value;
            if (value > bmax[axis])
                bmax[axis] = value;
        }
    }
    for (int axis = 0; axis < 3; ++axis) {
        Check(std::fabs(bmin[axis] - header.bbox_min[axis]) < 1e-4f, "bbox_min matches the positions", path);
        Check(std::fabs(bmax[axis] - header.bbox_max[axis]) < 1e-4f, "bbox_max matches the positions", path);
    }

    auto position_at = [&](uint32_t index) {
        return Vec3{Position(positions, index, 0), Position(positions, index, 1), Position(positions, index, 2)};
    };
    auto normal_at = [&](uint32_t index) {
        const int8_t* packed = reinterpret_cast<const int8_t*>(attributes + static_cast<size_t>(index) * 8);
        return Vec3{packed[0] / 127.0f, packed[1] / 127.0f, packed[2] / 127.0f};
    };

    auto index_at = [&](uint32_t i) -> uint32_t {
        if (header.index_format == tryengine::resources::IndexFormat::UInt16) {
            uint16_t value = 0;
            std::memcpy(&value, view.index_data.data() + static_cast<size_t>(i) * 2, sizeof(value));
            return value;
        }
        if (header.index_format == tryengine::resources::IndexFormat::UInt32) {
            uint32_t value = 0;
            std::memcpy(&value, view.index_data.data() + static_cast<size_t>(i) * 4, sizeof(value));
            return value;
        }
        uint8_t value = 0;
        std::memcpy(&value, view.index_data.data() + static_cast<size_t>(i), sizeof(value));
        return value;
    };

    uint32_t degenerate = 0;
    for (uint32_t t = 0; t + 2 < header.index_count; t += 3) {
        const uint32_t i0 = index_at(t);
        const uint32_t i1 = index_at(t + 1);
        const uint32_t i2 = index_at(t + 2);
        Check(i0 < header.vertex_count && i1 < header.vertex_count && i2 < header.vertex_count,
              "index is inside the vertex buffer", path);
        if (i0 >= header.vertex_count || i1 >= header.vertex_count || i2 >= header.vertex_count)
            continue;

        const Vec3 face = Cross(Sub(position_at(i1), position_at(i0)), Sub(position_at(i2), position_at(i0)));
        if (Dot(face, face) < 1e-12f) {
            ++degenerate;
            continue;
        }
        const Vec3 n0 = normal_at(i0);
        const Vec3 n1 = normal_at(i1);
        const Vec3 n2 = normal_at(i2);
        const Vec3 average{(n0.x + n1.x + n2.x) / 3.0f, (n0.y + n1.y + n2.y) / 3.0f, (n0.z + n1.z + n2.z) / 3.0f};
        Check(Dot(face, average) > 0.0f, "triangle winding matches its normals", path);
    }

    std::printf("mesh: %s  %u vertices, %u indices, %u degenerate triangle(s), radius %.3f\n", path,
                header.vertex_count, header.index_count, degenerate, header.radius);
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::printf("usage: mesh-probe <file.mesh>...\n");
        return 2;
    }
    for (int i = 1; i < argc; ++i)
        CheckMesh(argv[i]);

    if (failures != 0)
        std::printf("-- %d check(s) failed --\n", failures);
    return failures == 0 ? 0 : 1;
}
