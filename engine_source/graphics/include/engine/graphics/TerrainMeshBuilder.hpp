#pragma once

#include <cstdint>

#include "engine/graphics/Heightmap.hpp"
#include "engine/graphics/RuntimeTypes.hpp"

namespace tryengine::graphics {

class ProceduralMeshCache;

//! Optional per-vertex modifier of the terrain surface. The base builder samples the heightmap
//! into position and gradient, then calls `apply`; a layer (the snow cover is one) adjusts
//! `z`, `gx` and `gy` in world metres. The base terrain itself never knows what the layer is.
struct TerrainVertexModifier {
    void* context = nullptr;
    void (*apply)(void* context, float x, float y, const Heightmap::SampleSlope& base, float& z, float& gx,
                  float& gy) = nullptr;
};

//! Строит сетку одного чанка террейна из CPU-карты высот и отдаёт её в кэш процедурных
//! мешей под `key`. Перенос всех вершин и нормалей в C++ делает перестройку чанка на
//! порядок дешевле: в скрипте на каждую вершину приходился бы вызов привязки и запись в
//! GC-массивы. Геометрия уже в мировых координатах, начало координат чанка — `origin`.
//! Необязательный `modifier` накладывает слой поверхности (снег и т.п.) поверх голой карты.
Mesh* BuildTerrainChunkMesh(ProceduralMeshCache& cache, const Heightmap& heightmap, uint64_t key, float origin_x,
                            float origin_y, float size_x, float size_y, float height_scale, float height_offset,
                            float chunk_size, uint32_t chunk_cells, int32_t cx, int32_t cy, int32_t lod, float skirt,
                            const TerrainVertexModifier* modifier = nullptr);

}  // namespace tryengine::graphics
