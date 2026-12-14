#pragma once

#include <EASTL/vector.h>
#include <cstdint>

namespace tryengine::graphics {

//! CPU-поле высот, декодированное из текстурного артефакта R16_UNORM или R32_SFLOAT.
//!
//! Значения нормализованы в 0..1; `height_scale` террейна переводит их в метры. Мипы
//! игнорируются: карта высот читается только в исходном разрешении — построителем сетки
//! и всем, кому нужна точная высота. GPU-сторона того же ассета, если материал её
//! привязывает, — обычный `TextureSampler` с тем же guid.
struct Heightmap {
    uint32_t width = 0;
    uint32_t height = 0;
    //! Уникален для каждой загрузки ресурса. Реимпорт создаёт новую карту, и построитель
    //! чанков включает ревизию в ключ меша, чтобы не взять старую сетку из кэша.
    uint64_t revision = 0;
    //! По строкам, сверху вниз, `width * height` отсчётов.
    eastl::vector<float> heights;

    [[nodiscard]] bool Valid() const {
        return width > 0 && height > 0 && heights.size() == static_cast<size_t>(width) * height;
    }

    struct SampleSlope {
        float height = 0.0f;
        //! Производные нормализованной высоты по u и по v.
        float du = 0.0f;
        float dv = 0.0f;
    };

    //! Высота и аналитический градиент по нормализованным координатам от края до края:
    //! u == 0 — центр первого текселя, u == 1 — центр последнего, с билинейной
    //! интерполяцией и зажимом краёв. Градиент делают нормаль сетки независимой от LOD:
    //! она берётся из карты высот, а не из шага вершин, которые сейчас строятся.
    [[nodiscard]] SampleSlope SampleWithSlope(float u, float v) const {
        SampleSlope sample;
        if (!Valid())
            return sample;
        const float fx = (u < 0.0f ? 0.0f : (u > 1.0f ? 1.0f : u)) * static_cast<float>(width - 1);
        const float fy = (v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v)) * static_cast<float>(height - 1);
        const uint32_t x0 = static_cast<uint32_t>(fx);
        const uint32_t y0 = static_cast<uint32_t>(fy);
        const uint32_t x1 = x0 + 1u < width ? x0 + 1u : x0;
        const uint32_t y1 = y0 + 1u < height ? y0 + 1u : y0;
        const float tx = fx - static_cast<float>(x0);
        const float ty = fy - static_cast<float>(y0);
        const float a = heights[static_cast<size_t>(y0) * width + x0];
        const float b = heights[static_cast<size_t>(y0) * width + x1];
        const float c = heights[static_cast<size_t>(y1) * width + x0];
        const float d = heights[static_cast<size_t>(y1) * width + x1];
        const float top = a + (b - a) * tx;
        const float bottom = c + (d - c) * tx;
        sample.height = top + (bottom - top) * ty;
        sample.du = ((b - a) + ((d - c) - (b - a)) * ty) * static_cast<float>(width - 1);
        sample.dv = (bottom - top) * static_cast<float>(height - 1);
        return sample;
    }

    [[nodiscard]] float Sample(float u, float v) const {
        return SampleWithSlope(u, v).height;
    }
};

}  // namespace tryengine::graphics
