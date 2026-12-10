#pragma once

#include <EASTL/array.h>
#include <cmath>
#include <cstdint>

namespace tryengine::graphics {

//! One linear channel encoded as an sRGB byte.
//!
//! Colours are stored as `u8x4` everywhere they reach the GPU: four sRGB-encoded bytes in one
//! word, which the shader decodes back to linear (engine/color.slang). The encoding step lives
//! here so the material loader and the glTF importer cannot round differently.
inline uint8_t LinearToSrgbByte(float linear) {
    const float v = linear <= 0.0031308f ? 12.92f * linear : 1.055f * std::pow(linear, 1.0f / 2.4f) - 0.055f;
    const float clamped = v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
    return static_cast<uint8_t>(clamped * 255.0f + 0.5f);
}

//! Alpha is opacity, not a colour channel: it stays linear.
inline uint8_t LinearToByte(float linear) {
    const float clamped = linear < 0.0f ? 0.0f : (linear > 1.0f ? 1.0f : linear);
    return static_cast<uint8_t>(clamped * 255.0f + 0.5f);
}

//! The four bytes of a packed colour, in the order the shader reads them.
inline eastl::array<uint8_t, 4> PackColorSrgb(float r, float g, float b, float a) {
    return {LinearToSrgbByte(r), LinearToSrgbByte(g), LinearToSrgbByte(b), LinearToByte(a)};
}

}  // namespace tryengine::graphics
