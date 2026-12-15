#pragma once

#include <cstdint>

#include "engine/graphics/RuntimeTypes.hpp"

namespace tryengine::graphics {

class Heightmap;
class ProceduralMeshCache;

//! Строит сетку одного чанка террейна из CPU-карты высот и отдаёт её в кэш процедурных
//! мешей под `key`. Перенос всех вершин и нормалей в C++ делает перестройку чанка на
//! порядок дешевле: в скрипте на каждую вершину приходился бы вызов привязки и запись в
//! GC-массивы. Геометрия уже в мировых координатах, начало координат чанка — `origin`.
Mesh* BuildTerrainChunkMesh(ProceduralMeshCache& cache, const Heightmap& heightmap, uint64_t key, float origin_x,
                            float origin_y, float size_x, float size_y, float height_scale, float height_offset,
                            float chunk_size, uint32_t chunk_cells, int32_t cx, int32_t cy, int32_t lod, float skirt);

}  // namespace tryengine::graphics
