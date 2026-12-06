options gen2
options relaxed_assign = false

module AnimBinary shared public

//! Decoder for the baked animation artifact (`engine/resources/binary/AnimBinary.hpp` is the
//! writer's side, the glTF importer is the writer).
//!
//! One artifact holds every clip of one model and is addressed by `Skeleton.clips`. Channels are
//! indexed by `Joint.index`, so the runtime never maps glTF nodes to entities. Decoding happens
//! once per model and unpacks the keys into `AnimClip`; sampling is `Anim::SampleChannel`.
//!
//! Layout (little endian, tightly packed):
//!
//!     AnimHeader: magic:u32 version:u32 clip_count:u32 pad:u32
//!     clip_count × { name_len:u32, name bytes, duration:f32, channel_count:u32,
//!                    channel_count × { joint:u32 key_count:u32 path:u8 components:u8 pad:u16 },
//!                    channel by channel: times f32[key_count], then values f32[key_count × components] }
//!
//! A corrupt or truncated buffer decodes to nothing: the caller reports a model without
//! animation instead of the editor dying on a bad artifact.

require tryengine/animation/Anim
require strings
require math

let public ANIM_MAGIC : uint = 0x4D494E41u
let public ANIM_VERSION : uint = 1u

let private HEADER_BYTES : int = 16
//! `joint`, `key_count`, `path`(u8), `components`(u8), `pad`(u16).
let private CHANNEL_HEADER_BYTES : int = 12
let private FLOAT_BYTES : int = 4

def private ReadU32(bytes : array<uint8>&; at : int) : uint {
    return uint(bytes[at]) + (uint(bytes[at + 1]) << 8) + (uint(bytes[at + 2]) << 16) + (uint(bytes[at + 3]) << 24)
}

def private ReadF32(bytes : array<uint8>&; at : int) : float {
    return unsafe(reinterpret<float>(ReadU32(bytes, at)))
}

def private ReadName(bytes : array<uint8>&; at : int; count : int) : string {
    var raw : array<uint8>
    for (i in range(count)) {
        raw |> push(bytes[at + i])
    }
    return string(raw)
}

//! The path byte of a channel header. An unknown value keeps the clip usable as a translation.
def private PathOf(value : int) : uint8 {
    if (value == 1) {
        return ANIM_PATH_ROTATION
    }
    if (value == 2) {
        return ANIM_PATH_SCALE
    }
    return ANIM_PATH_TRANSLATION
}

def private DecodeClip(bytes : array<uint8>&; var at : int; var clip : AnimClip&) : bool {
    let size = length(bytes)
    if (at + 4 > size) {
        return false
    }
    let name_len = int(ReadU32(bytes, at))
    at += 4
    if (name_len < 0 || at + name_len + 8 > size) {
        return false
    }
    clip.name = ReadName(bytes, at, name_len)
    at += name_len

    clip.duration = ReadF32(bytes, at)
    at += 4

    let channel_count = int(ReadU32(bytes, at))
    at += 4
    if (channel_count < 0 || at + channel_count * CHANNEL_HEADER_BYTES > size) {
        return false
    }

    var key_counts : array<int>
    resize(key_counts, channel_count)
    resize(clip.channels, channel_count)
    for (ch in range(channel_count)) {
        let header = at + ch * CHANNEL_HEADER_BYTES
        clip.channels[ch].joint = ReadU32(bytes, header)
        key_counts[ch] = int(ReadU32(bytes, header + 4))
        clip.channels[ch].path = PathOf(int(bytes[header + 8]))
        clip.channels[ch].components = bytes[header + 9]
    }
    at += channel_count * CHANNEL_HEADER_BYTES

    // Times and values follow the headers, one channel after another.
    for (ch in range(channel_count)) {
        let keys = key_counts[ch]
        let components = int(clip.channels[ch].components)
        let times_bytes = keys * FLOAT_BYTES
        let values_bytes = times_bytes * components
        if (keys < 0 || components < 0 || at + times_bytes + values_bytes > size) {
            return false
        }

        resize(clip.channels[ch].times, keys)
        for (k in range(keys)) {
            clip.channels[ch].times[k] = ReadF32(bytes, at + k * FLOAT_BYTES)
        }
        at += times_bytes

        resize(clip.channels[ch].values, keys * components)
        for (v in range(keys * components)) {
            clip.channels[ch].values[v] = ReadF32(bytes, at + v * FLOAT_BYTES)
        }
        at += values_bytes
    }
    return true
}

//! Every clip of an artifact, in file order. False means the buffer was not an animation
//! artifact (bad magic, bad version, or truncated), and `out` is left empty.
def public DecodeClips(bytes : array<uint8>&; var out : array<AnimClip>&) : bool {
    out.clear()
    let size = length(bytes)
    if (size < HEADER_BYTES) {
        return false
    }
    if (ReadU32(bytes, 0) != ANIM_MAGIC || ReadU32(bytes, 4) != ANIM_VERSION) {
        return false
    }

    let clip_count = int(ReadU32(bytes, 8))
    if (clip_count < 0) {
        return false
    }

    var at = HEADER_BYTES
    resize(out, clip_count)
    for (ci in range(clip_count)) {
        if (!DecodeClip(bytes, at, out[ci])) {
            out.clear()
            return false
        }
    }
    return true
}
