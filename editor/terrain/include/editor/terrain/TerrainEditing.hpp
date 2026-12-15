#pragma once

#include <EASTL/hash_map.h>
#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <cstdint>

namespace tryengine::graphics {
struct Heightmap;
}

namespace tryengine::resources {
class ResourceManager;
}

namespace tryeditor::terrain {

//! Форма кисти. Значения совпадают с native-перечислением `TerrainBrush` в daslang.
enum class BrushMode : uint8_t {
    Raise = 0,
    Lower = 1,
    Smooth = 2,
    Flatten = 3,
};

//! Одно касание кисти. Центр и радиус — в мировых метрах; сила — доля нормированного
//! диапазона высоты 0..1 за секунду в центре кисти. `target_height` нужен только Flatten и
//! задан в мировых метрах, как и остальные высоты террейна.
struct BrushDab {
    BrushMode mode = BrushMode::Raise;
    float origin_x = 0.0f;
    float origin_y = 0.0f;
    float size_x = 1.0f;
    float size_y = 1.0f;
    float height_scale = 1.0f;
    float height_offset = 0.0f;
    float center_x = 0.0f;
    float center_y = 0.0f;
    float radius = 1.0f;
    float strength = 1.0f;
    float falloff = 0.5f;
    float target_height = 0.0f;
    float delta_seconds = 0.0f;
};

//! Сэмплы, которых касался один штрих, и их высоты до штриха. Один штрих даёт одну запись
//! истории: Undo/Redo хранит только затронутые тексели, а не всю карту высот.
using StrokeBefore = eastl::hash_map<uint32_t, float>;

//! Применяет одно касание кисти к CPU-карте. Возвращает true, если хотя бы один отсчёт
//! изменился; тогда же поднимается `revision`, чтобы построитель чанков не взял старую сетку.
bool ApplyBrushToHeightmap(tryengine::graphics::Heightmap& heightmap, const BrushDab& dab, StrokeBefore& before);

//! Текстовый снимок изменённых отсчётов: до и после. Формат — ASCII, его хранит UndoRedo.
[[nodiscard]] eastl::string EncodeHeightmapPatch(const tryengine::graphics::Heightmap& heightmap,
                                                 const StrokeBefore& before);

//! Накатывает запись на карту: `redo` выбирает «после», иначе возвращает «до». Размер карты
//! обязан совпасть с записанным: реимпорт с другим разрешением не должен портить данные.
bool ApplyHeightmapPatch(tryengine::graphics::Heightmap& heightmap, eastl::string_view patch, bool redo);

//! Кодирует нормированные высоты в 16-битный PNG в оттенках серого. Сэмплы пишутся
//! big-endian, как требует PNG; именно этот формат читает TextureProcessor при реимпорте.
bool EncodeHeightmapPng(const tryengine::graphics::Heightmap& heightmap, eastl::string& png);

struct RayHit {
    bool hit = false;
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float distance = 0.0f;
};

//! Луч против поверхности высот: сначала AABB террейна, затем шаг по лучу с бинарным
//! уточнением пересечения. Возвращает ближайшую точку входа в рельеф.
RayHit RaycastHeightmap(const tryengine::graphics::Heightmap& heightmap, float origin_x, float origin_y, float size_x,
                        float size_y, float height_scale, float height_offset, float ray_ox, float ray_oy, float ray_oz,
                        float ray_dx, float ray_dy, float ray_dz);

//! Редакторское состояние террейна, отдельное от игрового: штрих, его запись для Undo и
//! признак несохранённых правок. Сама карта высот остаётся ресурсом движка — слой только
//! меняет её CPU-данные и кодирует в исходный PNG.
class TerrainEditing {
public:
    explicit TerrainEditing(tryengine::resources::ResourceManager& resources);

    bool BeginStroke(uint64_t heightmap_guid);
    bool ApplyBrush(uint64_t heightmap_guid, const BrushDab& dab);
    //! Завершает штрих и отдаёт запись для Undo; пустая строка — менять было нечего.
    [[nodiscard]] eastl::string EndStroke(uint64_t heightmap_guid);

    bool ApplyPatch(uint64_t heightmap_guid, eastl::string_view patch, bool redo);
    bool IsDirty(uint64_t heightmap_guid) const;
    void MarkSaved(uint64_t heightmap_guid);

    //! Пишет текущие высоты исходным 16-битным PNG. Загрузка нового артефакта и сброс
    //! номера сохранённого состояния — забота вызывающего: файл сохраняется до реимпорта.
    bool SavePng(uint64_t heightmap_guid, const char* path);

    RayHit Raycast(uint64_t heightmap_guid, float origin_x, float origin_y, float size_x, float size_y,
                   float height_scale, float height_offset, float ray_ox, float ray_oy, float ray_oz, float ray_dx,
                   float ray_dy, float ray_dz);

private:
    tryengine::graphics::Heightmap* GetHeightmap(uint64_t heightmap_guid);

    struct State {
        bool stroke_active = false;
        StrokeBefore before;
        bool dirty = false;
    };

    tryengine::resources::ResourceManager& resources_;
    eastl::hash_map<uint64_t, State> states_;
};

}  // namespace tryeditor::terrain
