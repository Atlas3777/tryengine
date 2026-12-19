#pragma once

#include <cstdint>

#include "engine/graphics/RuntimeTypes.hpp"

namespace tryengine::graphics {

class Heightmap;
class ProceduralMeshCache;

//! Параметры снежного покрова, который строится поверх карты высот. Карта высот остаётся
//! нетронутой: генератор только прибавляет к ней толщину снега. `depth` — средняя толщина в
//! метрах, ноль выключает слой. `wind` задаёт господствующее направление ветра в мире (важна
//! только длина вектора), `wind_strength` — насколько сильно рельеф отклоняет ветер и строит
//! наносы; ноль даёт ровный снежный слой без волн и гребней. С `wind_generated` к покрову
//! добавляется самоорганизующееся поле барханов, выращенное из `wind_seed`; поле не хранится
//! в карте высот и кэшируется построителем.
struct TerrainSnowLayer {
    float depth = 0.0f;
    float wind_x = 1.0f;
    float wind_y = 0.0f;
    float wind_strength = 1.0f;
    uint32_t wind_seed = 1u;
    bool wind_generated = false;
};

//! Строит сетку одного чанка террейна с ветровым снежным покровом поверх голой карты высот:
//! толщина зависит от уклона, высоты и завихрений, а нормали берутся у итоговой поверхности.
Mesh* BuildTerrainSnowChunkMesh(ProceduralMeshCache& cache, const Heightmap& heightmap, uint64_t key, float origin_x,
                                float origin_y, float size_x, float size_y, float height_scale, float height_offset,
                                float chunk_size, uint32_t chunk_cells, int32_t cx, int32_t cy, int32_t lod,
                                float skirt, const TerrainSnowLayer& snow);

}  // namespace tryengine::graphics
