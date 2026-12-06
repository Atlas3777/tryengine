#pragma once

#include <EASTL/span.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>
#include <cstdint>

namespace tryengine::resources {

//! Animation clips of one model, as the importer bakes them out of glTF.
//!
//! A clip is a list of channels; a channel animates one joint along one path (translation,
//! rotation or scale) with evenly spaced keyframes in the sampler's own time array. Only
//! joint channels are kept: a channel that aimed at a plain node has no entity to drive.
//!
//! Layout (little endian, tightly packed):
//!
//!     AnimHeader
//!     clip_count × { name_len:u32, name bytes, duration:f32, channel_count:u32,
//!                    channel_count × AnimChannelHeader,
//!                    times  : f32[key_count]
//!                    values : f32[key_count * components] }
//!
//! Values are per key: 3 floats for translation and scale, 4 for rotation (xyzw).

constexpr uint32_t AnimMagic = 0x4D494E41;  // 'A','N','I','M'
constexpr uint32_t AnimVersion = 1;

enum class AnimPath : uint8_t {
    Translation = 0,
    Rotation = 1,
    Scale = 2,
};

struct AnimHeader {
    uint32_t magic = AnimMagic;
    uint32_t version = AnimVersion;
    uint32_t clip_count = 0;
    uint32_t pad = 0;
};

struct AnimChannelHeader {
    uint32_t joint = 0;      //!< `Joint.index` of the joint this channel drives
    uint32_t key_count = 0;  //!< keys in `times` and (key_count × components) in `values`
    AnimPath path = AnimPath::Translation;
    uint8_t components = 3;
    uint16_t pad = 0;
};

inline uint32_t AnimPathComponents(AnimPath path) {
    return path == AnimPath::Rotation ? 4 : 3;
}

//! One channel, pointing into the artifact buffer.
struct AnimChannelView {
    const AnimChannelHeader* header = nullptr;
    const float* times = nullptr;
    const float* values = nullptr;
};

struct AnimClipView {
    eastl::string_view name;
    float duration = 0.0f;
    eastl::vector<AnimChannelView> channels;
};

//! Parses an artifact. An empty result means the bytes were not an animation artifact.
inline bool UnpackAnimations(eastl::span<const uint8_t> bytes, eastl::vector<AnimClipView>& out) {
    out.clear();
    if (bytes.size() < sizeof(AnimHeader))
        return false;

    const auto* header = reinterpret_cast<const AnimHeader*>(bytes.data());
    if (header->magic != AnimMagic || header->version != AnimVersion)
        return false;

    size_t offset = sizeof(AnimHeader);
    const size_t end = bytes.size();

    const auto read_u32 = [&](uint32_t& value) -> bool {
        if (offset + sizeof(uint32_t) > end)
            return false;
        value = *reinterpret_cast<const uint32_t*>(bytes.data() + offset);
        offset += sizeof(uint32_t);
        return true;
    };
    const auto read_f32 = [&](float& value) -> bool {
        if (offset + sizeof(float) > end)
            return false;
        value = *reinterpret_cast<const float*>(bytes.data() + offset);
        offset += sizeof(float);
        return true;
    };

    for (uint32_t c = 0; c < header->clip_count; ++c) {
        AnimClipView clip;
        uint32_t name_len = 0;
        if (!read_u32(name_len) || offset + name_len > end)
            return false;
        clip.name = eastl::string_view(reinterpret_cast<const char*>(bytes.data() + offset), name_len);
        offset += name_len;
        if (!read_f32(clip.duration))
            return false;

        uint32_t channel_count = 0;
        if (!read_u32(channel_count))
            return false;

        // Headers first, then the key data, so the channel views stay stable while parsing.
        const size_t headers_begin = offset;
        if (offset + channel_count * sizeof(AnimChannelHeader) > end)
            return false;
        offset += channel_count * sizeof(AnimChannelHeader);

        clip.channels.resize(channel_count);
        for (uint32_t ch = 0; ch < channel_count; ++ch) {
            const auto* channel = reinterpret_cast<const AnimChannelHeader*>(bytes.data() + headers_begin +
                                                                             ch * sizeof(AnimChannelHeader));
            const size_t times_bytes = static_cast<size_t>(channel->key_count) * sizeof(float);
            const size_t values_bytes = times_bytes * channel->components;
            if (offset + times_bytes + values_bytes > end)
                return false;
            clip.channels[ch].header = channel;
            clip.channels[ch].times = reinterpret_cast<const float*>(bytes.data() + offset);
            offset += times_bytes;
            clip.channels[ch].values = reinterpret_cast<const float*>(bytes.data() + offset);
            offset += values_bytes;
        }
        out.push_back(eastl::move(clip));
    }
    return true;
}

}  // namespace tryengine::resources
