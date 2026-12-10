#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <daScript/misc/vectypes.h>

//! CPU packing of the GPU attribute stream defined by `MeshAttributeFlags`.
//!
//! The importer and the runtime mesh generators must produce the same bytes: the vertex stage
//! decodes the stream by flag and stride, so a second packing implementation would drift.
//! Positions stay in their own stream and need no packing.
namespace tryengine::graphics {

//! Normal as the SNorm8x4 attribute: xyz scaled to [-127, 127], w unused.
inline void PackNormalSNorm8x4(const float normal[3], int8_t out[4]) {
    auto clamp_snorm8 = [](float value) -> int8_t {
        const float clamped = std::clamp(value, -1.0f, 1.0f);
        return static_cast<int8_t>(std::round(clamped * 127.0f));
    };
    out[0] = clamp_snorm8(normal[0]);
    out[1] = clamp_snorm8(normal[1]);
    out[2] = clamp_snorm8(normal[2]);
    out[3] = 0;
}

//! UV as the Half2 attribute.
inline void PackUVHalf2(const float uv[2], uint16_t out[2]) {
    out[0] = das::das_float_to_float16(uv[0]);
    out[1] = das::das_float_to_float16(uv[1]);
}

}  // namespace tryengine::graphics
