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

//! Inverse of `LinearToSrgbByte`: the linear value an sRGB byte stands for.
//!
//! The shader decodes packed colours itself (`engine/color.slang`), but a colour that is the
//! same for the whole frame — a light's — is better decoded once here than per fragment. In a
//! loop over 24 lights the three `pow` calls of the sRGB curve were the loop's dominant cost:
//! they are six transcendental instructions per light per pixel, and they do not depend on
//! the pixel at all.
inline float SrgbByteToLinear(uint8_t byte) {
    const float s = static_cast<float>(byte) * (1.0f / 255.0f);
    return s <= 0.04045f ? s / 12.92f : std::pow((s + 0.055f) / 1.055f, 2.4f);
}

//! The four channels of a packed colour word, linear. Matches `UnpackColor` in
//! engine/color.slang bit for bit; alpha is opacity and stays linear.
inline eastl::array<float, 4> UnpackColorSrgb(uint32_t rgba) {
    return {SrgbByteToLinear(static_cast<uint8_t>(rgba & 0xFFu)),
            SrgbByteToLinear(static_cast<uint8_t>((rgba >> 8u) & 0xFFu)),
            SrgbByteToLinear(static_cast<uint8_t>((rgba >> 16u) & 0xFFu)),
            static_cast<float>((rgba >> 24u) & 0xFFu) * (1.0f / 255.0f)};
}

}  // namespace tryengine::graphics
