#include "engine/graphics/SnowMeshBuilder.hpp"

#include <EASTL/algorithm.h>
#include <EASTL/sort.h>
#include <EASTL/vector.h>
#include <cmath>
#include <daScript/misc/vectypes.h>

#include "engine/graphics/Heightmap.hpp"
#include "engine/graphics/TerrainMeshBuilder.hpp"

namespace tryengine::graphics {

namespace {

//! Расстояние, на котором ветер «замечает» рельеф: волны и гребни строятся в координатах
//! потока, поэтому уклоны ниже этого масштаба остаются деталью материала, а не геометрией.
constexpr float kSnowFeatureScale = 0.026f;

das::float2 Rotate2D(const das::float2& p, float angle) {
    const float s = std::sin(angle);
    const float c = std::cos(angle);
    return das::float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

float Saturate(float v) {
    return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
}

float Clamp(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

//! Биты целочисленной решётки: ими выбирается направление градиента. Хеш-смешивание —
//! тот же 32-битный финализатор, что у обычного value-noise, но без выборки значений.
uint32_t LatticeBits(int32_t x, int32_t y) {
    uint32_t h = static_cast<uint32_t>(x) * 1597334677u + static_cast<uint32_t>(y) * 3812015801u + 0x9e3779b9u;
    h = (h ^ (h >> 15u)) * 2246822519u;
    h ^= h >> 13u;
    h *= 3266489917u;
    h ^= h >> 16u;
    return h;
}

//! Градиентный шум Перлина. В отличие от value-noise не даёт плоских ячеек и прямых
//! прямоугольных уступов, поэтому из него получаются мягкие снежные холмы, а не сетка.
//! Диапазон примерно -0.7..0.7; `seed` сдвигает решётку и разводит октавы.
float GradientNoise(float x, float y, int seed = 0) {
    constexpr float kGradientX[16] = {
        1.0f,  0.9238795f,  0.7071068f,  0.3826834f,  0.0f, -0.3826834f, -0.7071068f, -0.9238795f,
        -1.0f, -0.9238795f, -0.7071068f, -0.3826834f, 0.0f, 0.3826834f,  0.7071068f,  0.9238795f,
    };
    constexpr float kGradientY[16] = {
        0.0f, 0.3826834f,  0.7071068f,  0.9238795f,  1.0f,  0.9238795f,  0.7071068f,  0.3826834f,
        0.0f, -0.3826834f, -0.7071068f, -0.9238795f, -1.0f, -0.9238795f, -0.7071068f, -0.3826834f,
    };
    const float sx = x + static_cast<float>(seed * 131);
    const float sy = y + static_cast<float>(seed * 71);
    const float fx = std::floor(sx);
    const float fy = std::floor(sy);
    const int32_t ix = static_cast<int32_t>(fx);
    const int32_t iy = static_cast<int32_t>(fy);
    const float tx = sx - fx;
    const float ty = sy - fy;
    const auto corner = [&](int32_t cx, int32_t cy, float dx, float dy) {
        const uint32_t bits = LatticeBits(cx, cy) & 15u;
        return kGradientX[bits] * dx + kGradientY[bits] * dy;
    };
    const float a = corner(ix, iy, tx, ty);
    const float b = corner(ix + 1, iy, tx - 1.0f, ty);
    const float c = corner(ix, iy + 1, tx, ty - 1.0f);
    const float d = corner(ix + 1, iy + 1, tx - 1.0f, ty - 1.0f);
    const float ux = tx * tx * tx * (tx * (tx * 6.0f - 15.0f) + 10.0f);
    const float uy = ty * ty * ty * (ty * (ty * 6.0f - 15.0f) + 10.0f);
    const float top = a + (b - a) * ux;
    const float bottom = c + (d - c) * ux;
    return top + (bottom - top) * uy;
}

float Fbm(float x, float y, int octaves) {
    float total = 0.0f;
    float magnitude = 0.0f;
    float amplitude = 0.5f;
    float px = x;
    float py = y;
    for (int i = 0; i < octaves; ++i) {
        total += GradientNoise(px, py, i) * amplitude;
        magnitude += amplitude;
        const float angle = 0.63f * static_cast<float>(i) + 0.3f;
        const float rx = px * 2.03f + 17.13f;
        const float ry = py * 2.03f - 9.71f;
        px = rx * std::cos(angle) - ry * std::sin(angle);
        py = rx * std::sin(angle) + ry * std::cos(angle);
        amplitude *= 0.5f;
    }
    return total / magnitude;
}

//! Гребень вдоль нулевой линии градиентного шума: острые линии гребней вместо круглых
//! бугров. 1.7 — эмпирическая нормировка, чтобы гребень занимал примерно 0..1.
float RidgedNoise(float x, float y) {
    return Saturate(1.0f - std::fabs(GradientNoise(x, y)) * 1.7f);
}

//! Вихревое смещение координат: берётся ротор низкочастотного скалярного потенциала. Ветер
//! не просто сдвигает снег вдоль господствующего направления, а закручивает волны вокруг
//! понижений и за препятствиями, поэтому гребни получаются изогнутыми, а не параллельными.
das::float2 CurlWarp(const das::float2& p, float scale, float amplitude) {
    constexpr float epsilon = 0.2f;
    const float qx = p.x * scale;
    const float qy = p.y * scale;
    const float ddx = (GradientNoise(qx + epsilon, qy) - GradientNoise(qx - epsilon, qy)) / (2.0f * epsilon);
    const float ddy = (GradientNoise(qx, qy + epsilon) - GradientNoise(qx, qy - epsilon)) / (2.0f * epsilon);
    return das::float2(p.x + ddy * amplitude, p.y - ddx * amplitude);
}

//! Самоорганизующееся поле барханов. Это не аналитический шум: клетки переносят песок по
//! ветру, пока не соберутся серповидные дюны с крутыми подветренными склонами. Модель —
//! упрощённая версия клеточного автомата Вернера (прыжок песчинки зависит от уклона вдоль
//! ветра, после каждого прохода поле диффундирует и выравнивается). Разрешение фиксировано:
//! поле задаёт форму в нормализованных координатах, а мировой масштаб получается при выборке.
constexpr int kDuneResolution = 128;
constexpr int kDuneIterations = 800;
constexpr float kDuneDiffusion = 0.3f;

uint32_t DuneRandom(uint32_t& state) {
    state ^= state << 13u;
    state ^= state >> 17u;
    state ^= state << 5u;
    return state;
}

float DuneRandomUnit(uint32_t& state) {
    return static_cast<float>(DuneRandom(state) & 0x00ffffffu) / static_cast<float>(0x01000000u);
}

struct DuneField {
    uint32_t seed = 0u;
    //! Нормализованные высоты в [0, 1], построчно, ветер направлен вдоль строки.
    eastl::vector<float> heights;
};

//! Один проход диффузии по периодической решётке: взвешенная сумма восьми соседей. Это
//! «скатывание» крутых склонов, без него клеточный автомат оставляет шахматную рябь.
void DiffuseDuneField(eastl::vector<float>& heights, eastl::vector<float>& scratch) {
    const int n = kDuneResolution;
    const auto at = [&](int x, int y) {
        const int wx = (x + n) % n;
        const int wy = (y + n) % n;
        return heights[static_cast<size_t>(wy) * n + static_cast<size_t>(wx)];
    };
    for (int y = 0; y < n; ++y) {
        for (int x = 0; x < n; ++x) {
            const float adjacent = at(x - 1, y) + at(x + 1, y) + at(x, y - 1) + at(x, y + 1);
            const float diagonal = at(x - 1, y - 1) + at(x + 1, y - 1) + at(x - 1, y + 1) + at(x + 1, y + 1);
            const size_t index = static_cast<size_t>(y) * n + static_cast<size_t>(x);
            scratch[index] =
                (1.0f - kDuneDiffusion) * heights[index] + kDuneDiffusion * (adjacent / 6.0f + diagonal / 12.0f);
        }
    }
    heights.swap(scratch);
}

//! Выращивает поле из случайного тонкого слоя песка. События выбираются по одному, поэтому
//! поле воспроизводимо при одном seed; кэш держит готовые поля, чтобы перестройка чанков не
//! повторяла симуляцию. 800 проходов дают устойчивые барханы при 128 клетках.
DuneField BuildDuneField(uint32_t seed) {
    const int n = kDuneResolution;
    const size_t count = static_cast<size_t>(n) * static_cast<size_t>(n);
    DuneField field;
    field.seed = seed;
    field.heights.resize(count);
    eastl::vector<float> scratch(count);
    uint32_t state = seed == 0u ? 0x9e3779b9u : seed;
    // Начальный слой тоньше одной клетки: мало песка — это условие одиночных барханов.
    for (size_t i = 0; i < count; ++i)
        field.heights[i] = DuneRandomUnit(state) * 0.5f;

    const int events = static_cast<int>(0.2f * static_cast<float>(n * n));
    for (int iteration = 0; iteration < kDuneIterations; ++iteration) {
        for (int event = 0; event < events; ++event) {
            const int x = static_cast<int>(DuneRandom(state) % static_cast<uint32_t>(n));
            const int y = static_cast<int>(DuneRandom(state) % static_cast<uint32_t>(n));
            const size_t index = static_cast<size_t>(y) * n + static_cast<size_t>(x);
            const float height = field.heights[index];
            if (height <= 0.0f)
                continue;
            const int upwind = (x - 1 + n) % n;
            const int downwind = (x + 1) % n;
            const float slope = (field.heights[static_cast<size_t>(y) * n + downwind] -
                                 field.heights[static_cast<size_t>(y) * n + upwind]) *
                                0.5f;
            // Прыжок через препятствие и масса переносимой песчинки зависят от уклона вдоль
            // ветра: на крутом склоне песок катится дальше, на ровном — ложится рядом.
            const int jump = static_cast<int>(11.2f - 8.0f * std::tanh(8.0f * slope));
            const float amount = 0.5f + 0.4f * std::tanh(2.0f * slope);
            field.heights[index] = height - amount;
            const int target = ((x + jump) % n + n) % n;
            field.heights[static_cast<size_t>(y) * n + target] += amount;
        }
        DiffuseDuneField(field.heights, scratch);
    }

    // Нормируем по 95-му процентилю: одиночные экстремумы не должны задавать масштаб всему
    // покрову, а остальная часть поля остаётся в 0..1 и позже плавно сглаживается.
    eastl::vector<float> positive;
    positive.reserve(count);
    for (const float height : field.heights)
        if (height > 0.0f)
            positive.push_back(height);
    float scale = 1.0f;
    if (!positive.empty()) {
        const size_t percentile = static_cast<size_t>(0.95f * static_cast<float>(positive.size() - 1u));
        eastl::nth_element(positive.begin(), positive.begin() + static_cast<ptrdiff_t>(percentile), positive.end());
        scale = eastl::max(positive[percentile], 0.0001f);
    }
    for (float& height : field.heights)
        height = Clamp(height / scale, 0.0f, 1.0f);
    // Два прохода мягкого сглаживания убирают клеточные ступени линейной интерполяции на
    // сетке чанка; форма барханов при этом сохраняется.
    for (int pass = 0; pass < 2; ++pass) {
        const auto at = [&](int x, int y) {
            const int wx = (x + n) % n;
            const int wy = (y + n) % n;
            return field.heights[static_cast<size_t>(wy) * n + static_cast<size_t>(wx)];
        };
        for (int y = 0; y < n; ++y) {
            for (int x = 0; x < n; ++x) {
                const size_t index = static_cast<size_t>(y) * n + static_cast<size_t>(x);
                scratch[index] =
                    (field.heights[index] + at(x - 1, y) + at(x + 1, y) + at(x, y - 1) + at(x, y + 1)) / 5.0f;
            }
        }
        field.heights.swap(scratch);
    }
    return field;
}

//! Поля живут между вызовами построителя: регенерация нужна только при смене seed, а не на
//! каждом чанке. Несколько последних seed оставлены для соседних террейнов и отмены.
const DuneField& GetDuneField(uint32_t seed) {
    static eastl::vector<DuneField> cache;
    for (const DuneField& field : cache)
        if (field.seed == seed)
            return field;
    if (cache.size() >= 8u)
        cache.erase(cache.begin());
    cache.push_back(BuildDuneField(seed));
    return cache.back();
}

//! Ветровая модель первого порядка: господствующий ветер плюс локальный уклон рельефа.
//! Ветер обходит подъём по сторонам, а наветренный склон сдувает снег, подветренный — копит.
//! Объекты в эту итерацию не входят; поле строится только по высотам и их градиентам.
class WindSnowField {
public:
    WindSnowField(const Heightmap& heightmap, float size_x, float size_y, float height_scale, float height_offset,
                  const TerrainSnowLayer& snow)
        : heightmap_(heightmap),
          size_x_(eastl::max(size_x, 0.0001f)),
          size_y_(eastl::max(size_y, 0.0001f)),
          height_scale_(height_scale),
          height_offset_(height_offset),
          depth_(snow.depth),
          strength_(Clamp(snow.wind_strength, 0.0f, 2.0f)),
          wind_(PersistentWind(snow.wind_x, snow.wind_y)),
          wind_generated_(snow.wind_generated),
          diagonal_(std::sqrt(size_x_ * size_x_ + size_y_ * size_y_)) {
        if (wind_generated_ && strength_ > 0.0f && depth_ > 0.0f)
            dunes_ = &GetDuneField(snow.wind_seed);
    }

    //! Ветровая тень рельефа: три высоты вверх по ветру. Если гряда выше точки, поток за ней
    //! отрывается и снег ложится глубже; это крупные ли-наносы, которые локальный уклон не
    //! видит. Дешёвый аналог horizon march, считается один раз на вершину.
    [[nodiscard]] float WindShadow(float x, float y, float base_height) const {
        if (strength_ <= 0.0f)
            return 0.0f;
        constexpr float distances[3] = {12.0f, 30.0f, 55.0f};
        float shelter = 0.0f;
        for (const float distance : distances) {
            const float up_x = x - wind_.x * distance;
            const float up_y = y - wind_.y * distance;
            const float u = (up_x + size_x_ * 0.5f) / size_x_;
            const float v = (up_y + size_y_ * 0.5f) / size_y_;
            const float up_height = heightmap_.Sample(u, v) * height_scale_ + height_offset_;
            shelter = eastl::max(shelter, Saturate((up_height - base_height - 0.5f) / 4.0f));
        }
        return shelter;
    }

    //! Выборка поля барханов в системе координат ветра: вдоль потока и поперёк него.
    //! Домен — квадрат по диагонали террейна, поэтому направление ветра — просто поворот
    //! выборки, а не отдельная симуляция. Периодическая граница поля скрыта за его пределами.
    [[nodiscard]] float Dune(float x, float y) const {
        if (dunes_ == nullptr || diagonal_ <= 0.0001f)
            return 0.0f;
        const float along = x * wind_.x + y * wind_.y;
        const float across = -x * wind_.y + y * wind_.x;
        const float u = along / diagonal_ + 0.5f;
        const float v = across / diagonal_ + 0.5f;
        const int n = kDuneResolution;
        const float fx = (u - std::floor(u)) * static_cast<float>(n);
        const float fy = (v - std::floor(v)) * static_cast<float>(n);
        const int x0 = static_cast<int>(std::floor(fx)) % n;
        const int y0 = static_cast<int>(std::floor(fy)) % n;
        const int x1 = (x0 + 1) % n;
        const int y1 = (y0 + 1) % n;
        const float tx = fx - std::floor(fx);
        const float ty = fy - std::floor(fy);
        const auto sample = [&](int sx, int sy) {
            return dunes_->heights[static_cast<size_t>(sy) * n + static_cast<size_t>(sx)];
        };
        const float top = sample(x0, y0) + (sample(x1, y0) - sample(x0, y0)) * tx;
        const float bottom = sample(x0, y1) + (sample(x1, y1) - sample(x0, y1)) * tx;
        return top + (bottom - top) * ty;
    }

    [[nodiscard]] float Thickness(float x, float y, const Heightmap::SampleSlope& base, float wind_shadow) const {
        // Мировой градиент высоты: dh/du относится к нормированной карте, поэтому переводим
        // его в метры на метр по x/y. Именно он поворачивает поток и задаёт нанос/сдувание.
        const float gx = base.du * height_scale_ / size_x_;
        const float gy = base.dv * height_scale_ / size_y_;
        const float across_slope = wind_.x * gy - wind_.y * gx;
        const float along_slope = wind_.x * gx + wind_.y * gy;

        const float angle = Clamp(-strength_ * 0.65f * across_slope, -0.9f, 0.9f);
        const das::float2 flow_dir = Rotate2D(wind_, angle);
        const das::float2 flow = CurlWarp(das::float2(x, y), kSnowFeatureScale, 2.8f * strength_);

        const float along = flow.x * flow_dir.x + flow.y * flow_dir.y;
        const float across = -flow.x * flow_dir.y + flow.y * flow_dir.x;

        // Крупные снежные холмы, пологие и вытянутые по ветру.
        const float broad = Fbm(along * 0.018f + 3.1f, across * 0.024f - 7.3f, 3);
        // Продольные гряды-сейфы: длинные вдоль ветра, острые по гребню.
        const float seif = RidgedNoise(along * 0.018f + 1.7f, across * 0.125f - 2.1f) * 0.62f +
                           RidgedNoise(along * 0.030f + 9.2f, across * 0.20f + 4.9f) * 0.38f;
        // Поперечные волны-заструги: короткие по ветру и длинные поперёк.
        const float transverse = RidgedNoise(along * 0.16f + 5.3f, across * 0.030f - 8.7f);

        // Завихрения в низких местах: второй, более крупный вихревой сдвиг координат и маска
        // «карманов», где он проявляется. Получаются серповидные гребни вокруг ложбин.
        const das::float2 swirl = CurlWarp(das::float2(x, y), 0.038f, 3.5f * strength_);
        const float swirl_along = swirl.x * flow_dir.x + swirl.y * flow_dir.y;
        const float swirl_across = -swirl.x * flow_dir.y + swirl.y * flow_dir.x;
        const float eddy_mask = Saturate((Fbm(x * 0.015f - 2.2f, y * 0.018f + 5.4f, 2) * 2.0f + 0.35f) * 3.2f);
        const float eddy = RidgedNoise(swirl_along * 0.06f + 2.2f, swirl_across * 0.07f - 1.4f) * eddy_mask;

        // Снег сдувается с подъёма и откладывается на подветренном спуске. Наветренный склон
        // здесь — тот, что растёт по направлению ветра.
        const float windward = Saturate(along_slope * 1.1f);
        const float lee = Saturate(-along_slope * 0.9f);
        const float load = 1.0f - 0.25f * windward + 0.22f * lee + 0.45f * wind_shadow;

        if (dunes_ != nullptr) {
            if (strength_ <= 0.0f)
                return depth_;
            // Барханы задают основной рельеф, локальная ветровая тень и подветренный склон
            // добавляют к нему снег, а мелкие заструги остаются деталью поверхности. База
            // держит покров сплошным между дюнами; потолок не даёт гребням вырасти выше
            // разумной толщины. Мягкий tanh здесь не нужен: поле уже нормировано.
            const float dune = Dune(x, y);
            const float strength = Clamp(strength_, 0.0f, 1.5f);
            const float base = 0.45f + 0.65f * strength * dune;
            const float loading = 0.22f * (load - 1.0f);
            const float ripples = 0.12f * strength * (transverse - 0.5f);
            return depth_ * Clamp(base + loading + ripples, 0.22f, 1.45f);
        }

        const float relief = 0.45f + 0.35f * broad + 0.55f * seif + 0.20f * transverse + 0.15f * eddy;
        // При нулевой силе ветра волны выключаются, остаётся ровный слой. Средний рельеф 0.88,
        // размах даёт примерно 0.45..1.5 толщины при ветре 1; мягкий tanh не даёт выйти за
        // физические пределы и не вырезает плоских плато, как жёсткий clamp.
        const float raw = 1.0f + strength_ * (1.5f * (relief - 0.88f) + 0.35f * (load - 1.0f));
        return depth_ * (1.0f + 0.55f * std::tanh((raw - 1.0f) / 0.55f));
    }

private:
    static das::float2 PersistentWind(float x, float y) {
        const float length = std::sqrt(x * x + y * y);
        if (length < 1.0e-6f)
            return das::float2(1.0f, 0.0f);
        return das::float2(x / length, y / length);
    }

    const Heightmap& heightmap_;
    float size_x_;
    float size_y_;
    float height_scale_;
    float height_offset_;
    float depth_;
    float strength_;
    das::float2 wind_;
    bool wind_generated_;
    float diagonal_;
    const DuneField* dunes_ = nullptr;
};

struct SnowSurface {
    const WindSnowField& field;
};

void ApplySnowVertex(void* context, float x, float y, const Heightmap::SampleSlope& base, float& z, float& gx,
                     float& gy) {
    const auto& field = static_cast<const SnowSurface*>(context)->field;
    const float shelter = field.WindShadow(x, y, z);
    const float thickness = field.Thickness(x, y, base, shelter);
    z += thickness;
    // Высота снега гладкая в мировых координатах, поэтому её уклон берётся аналитически одной
    // и той же конечной разностью на всех LOD. В отличие от разностей самой сетки чанка он не
    // прыгает на границе LOD, и ветровые барханы сохраняют одно освещение на соседних чанках.
    constexpr float step = 0.35f;
    const float snow_gx =
        (field.Thickness(x + step, y, base, shelter) - field.Thickness(x - step, y, base, shelter)) / (2.0f * step);
    const float snow_gy =
        (field.Thickness(x, y + step, base, shelter) - field.Thickness(x, y - step, base, shelter)) / (2.0f * step);
    gx += snow_gx;
    gy += snow_gy;
}

}  // namespace

Mesh* BuildTerrainSnowChunkMesh(ProceduralMeshCache& cache, const Heightmap& heightmap, uint64_t key, float origin_x,
                                float origin_y, float size_x, float size_y, float height_scale, float height_offset,
                                float chunk_size, uint32_t chunk_cells, int32_t cx, int32_t cy, int32_t lod,
                                float skirt, const TerrainSnowLayer& snow) {
    if (snow.depth <= 0.0f) {
        return BuildTerrainChunkMesh(cache, heightmap, key, origin_x, origin_y, size_x, size_y, height_scale,
                                     height_offset, chunk_size, chunk_cells, cx, cy, lod, skirt);
    }
    const WindSnowField field(heightmap, size_x, size_y, height_scale, height_offset, snow);
    SnowSurface surface{field};
    const TerrainVertexModifier modifier{.context = &surface, .apply = ApplySnowVertex};
    return BuildTerrainChunkMesh(cache, heightmap, key, origin_x, origin_y, size_x, size_y, height_scale, height_offset,
                                 chunk_size, chunk_cells, cx, cy, lod, skirt, &modifier);
}

}  // namespace tryengine::graphics
