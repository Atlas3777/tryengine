#include "engine/graphics/TerrainMeshBuilder.hpp"

#include <EASTL/algorithm.h>
#include <cmath>
#include <daScript/misc/vectypes.h>

#include "engine/core/Profiler.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "engine/graphics/ProceduralMesh.hpp"

namespace tryengine::graphics {

namespace {

uint32_t PushVertex(eastl::vector<das::float3>& positions, eastl::vector<das::float3>& normals,
                    eastl::vector<das::float2>& uvs, const das::float3& position, const das::float3& normal,
                    const das::float2& uv) {
    const uint32_t index = static_cast<uint32_t>(positions.size());
    positions.push_back(position);
    normals.push_back(normal);
    uvs.push_back(uv);
    return index;
}

void AddTriangle(eastl::vector<uint32_t>& indices, uint32_t a, uint32_t b, uint32_t c) {
    indices.push_back(a);
    indices.push_back(b);
    indices.push_back(c);
}

das::float3 Cross(const das::float3& a, const das::float3& b) {
    return das::float3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}

float Dot(const das::float3& a, const das::float3& b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

das::float3 Sub(const das::float3& a, const das::float3& b) {
    return das::float3(a.x - b.x, a.y - b.y, a.z - b.z);
}

//! Вертикальная стенка по ребру чанка: верхние вершины `a`/`b` и их копии на `skirt` ниже.
//! Нормаль выбирается по запрошенному внешнему направлению, чтобы все четыре ребра смотрели
//! наружу, а не внутрь чанка.
void AddSkirt(eastl::vector<das::float3>& positions, eastl::vector<das::float3>& normals,
              eastl::vector<das::float2>& uvs, eastl::vector<uint32_t>& indices, uint32_t a, uint32_t b,
              const das::float3& outward, float skirt) {
    const das::float3 pa = positions[a];
    const das::float3 pb = positions[b];
    const uint32_t la = PushVertex(positions, normals, uvs, das::float3(pa.x, pa.y, pa.z - skirt), outward, uvs[a]);
    const uint32_t lb = PushVertex(positions, normals, uvs, das::float3(pb.x, pb.y, pb.z - skirt), outward, uvs[b]);
    const das::float3 normal = Cross(Sub(pb, pa), Sub(positions[lb], pa));
    if (Dot(normal, outward) >= 0.0f) {
        AddTriangle(indices, a, b, lb);
        AddTriangle(indices, a, lb, la);
    } else {
        AddTriangle(indices, a, lb, b);
        AddTriangle(indices, a, la, lb);
    }
}

}  // namespace

Mesh* BuildTerrainChunkMesh(ProceduralMeshCache& cache, const Heightmap& heightmap, uint64_t key, float origin_x,
                            float origin_y, float size_x, float size_y, float height_scale, float height_offset,
                            float chunk_size, uint32_t chunk_cells, int32_t cx, int32_t cy, int32_t lod, float skirt,
                            const TerrainVertexModifier* modifier) {
    if (!heightmap.Valid() || size_x <= 0.0f || size_y <= 0.0f || chunk_cells == 0u)
        return nullptr;

    const int32_t lod_step = lod < 0 ? 0 : lod;
    const uint32_t cells = lod_step >= 32 ? 1u : eastl::max(1u, chunk_cells >> static_cast<uint32_t>(lod_step));
    const uint32_t stride = cells + 1u;
    const float half_x = size_x * 0.5f;
    const float half_y = size_y * 0.5f;
    const float x0 = -half_x + static_cast<float>(cx) * chunk_size;
    const float y0 = -half_y + static_cast<float>(cy) * chunk_size;
    const float x1 = eastl::min(x0 + chunk_size, half_x);
    const float y1 = eastl::min(y0 + chunk_size, half_y);
    if (x1 <= x0 || y1 <= y0)
        return nullptr;

    eastl::vector<das::float3> positions;
    eastl::vector<das::float3> normals;
    eastl::vector<das::float2> uvs;
    eastl::vector<uint32_t> indices;
    {
        TRY_PROFILE_SCOPE("Terrain.Geometry");
        const uint32_t vertex_count = stride * stride;
        positions.reserve(vertex_count + 8u * stride);
        normals.reserve(vertex_count + 8u * stride);
        uvs.reserve(vertex_count + 8u * stride);
        indices.reserve(cells * cells * 6u + cells * 6u * 4u);

        for (uint32_t j = 0; j < stride; ++j) {
            const float fy = static_cast<float>(j) / static_cast<float>(cells);
            const float y = y0 + (y1 - y0) * fy;
            for (uint32_t i = 0; i < stride; ++i) {
                const float fx = static_cast<float>(i) / static_cast<float>(cells);
                const float x = x0 + (x1 - x0) * fx;
                const float u = (x + half_x) / size_x;
                const float v = (y + half_y) / size_y;
                const Heightmap::SampleSlope sample = heightmap.SampleWithSlope(u, v);
                float z = sample.height * height_scale + height_offset;
                float gx = sample.du * height_scale / eastl::max(size_x, 0.0001f);
                float gy = sample.dv * height_scale / eastl::max(size_y, 0.0001f);
                if (modifier != nullptr && modifier->apply != nullptr)
                    modifier->apply(modifier->context, x, y, sample, z, gx, gy);
                const float length = std::sqrt(gx * gx + gy * gy + 1.0f);
                PushVertex(positions, normals, uvs, das::float3(origin_x + x, origin_y + y, z),
                           das::float3(-gx / length, -gy / length, 1.0f / length), das::float2(u, v));
            }
        }

        // Лицевая грань — против часовой стрелки сверху, как у процедурных полос и бенчевой
        // долины: (a, b, d) и (a, d, c) обе смотрят в +z.
        for (uint32_t j = 0; j < cells; ++j) {
            for (uint32_t i = 0; i < cells; ++i) {
                const uint32_t a = j * stride + i;
                const uint32_t b = a + 1u;
                const uint32_t c = a + stride;
                const uint32_t d = c + 1u;
                AddTriangle(indices, a, b, d);
                AddTriangle(indices, a, d, c);
            }
        }

        if (skirt > 0.0f) {
            for (uint32_t i = 0; i < cells; ++i) {
                // Ребро y-min смотрит в -y, ребро y-max — в +y.
                AddSkirt(positions, normals, uvs, indices, i, i + 1u, das::float3(0.0f, -1.0f, 0.0f), skirt);
                const uint32_t top = cells * stride + i;
                AddSkirt(positions, normals, uvs, indices, top, top + 1u, das::float3(0.0f, 1.0f, 0.0f), skirt);
            }
            for (uint32_t j = 0; j < cells; ++j) {
                // Ребро x-min смотрит в -x, ребро x-max — в +x.
                const uint32_t left = j * stride;
                AddSkirt(positions, normals, uvs, indices, left, left + stride, das::float3(-1.0f, 0.0f, 0.0f), skirt);
                const uint32_t right = j * stride + cells;
                AddSkirt(positions, normals, uvs, indices, right, right + stride, das::float3(1.0f, 0.0f, 0.0f), skirt);
            }
        }
    }

    const ProceduralMeshData data{
        .positions = eastl::span<const das::float3>(positions.data(), positions.size()),
        .normals = eastl::span<const das::float3>(normals.data(), normals.size()),
        .uvs = eastl::span<const das::float2>(uvs.data(), uvs.size()),
        .indices = eastl::span<const uint32_t>(indices.data(), indices.size()),
    };
    // The two halves of a chunk rebuild have different fixes: the geometry cost is CPU, the
    // upload cost is the synchronous buffer/BLAS submit. Keep them as separate profiler zones.
    {
        TRY_PROFILE_SCOPE("Terrain.Upload");
        return cache.GetDeferred(key, data);
    }
}

}  // namespace tryengine::graphics
