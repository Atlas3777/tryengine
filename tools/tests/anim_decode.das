options gen2
options relaxed_assign = false

//! The animation artifact decoder: an artifact built byte by byte comes back as the clips it
//! describes, and a corrupt or truncated buffer decodes to nothing instead of panicking.
//!
//! The writer lives in C++ (`GltfImporter::ProcessAnimations`) and cannot run here, so the test
//! is the other half of the contract: it pins the layout both sides agree on — the header, the
//! channel headers, times before values channel by channel, and the path/components bytes.

require math
require strings
require tryengine/animation/Anim

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Near(a : float; b : float; eps : float = 1e-4f) : bool {
    return abs(a - b) < eps
}

// --- writer side, the test's own copy of the format -------------------------------------

def private PutU32(var bytes : array<uint8>&; value : uint) {
    bytes |> push(uint8(value & 0xFFu))
    bytes |> push(uint8((value >> 8) & 0xFFu))
    bytes |> push(uint8((value >> 16) & 0xFFu))
    bytes |> push(uint8((value >> 24) & 0xFFu))
}

def private PutF32(var bytes : array<uint8>&; value : float) {
    PutU32(bytes, unsafe(reinterpret<uint>(value)))
}

def private PutChannel(var bytes : array<uint8>&; joint : uint; key_count : uint; path : uint8;
                       components : uint8) {
    PutU32(bytes, joint)
    PutU32(bytes, key_count)
    bytes |> push(path)
    bytes |> push(components)
    bytes |> push(0u8)
    bytes |> push(0u8)
}

//! "Take", 2.5 s, a two-key translation on joint 0 and a single-key rotation on joint 4.
def private PutTakeClip(var bytes : array<uint8>&) {
    let name = "Take"
    PutU32(bytes, uint(length(name)))
    for (i in range(length(name))) {
        bytes |> push(uint8(character_at(name, i)))
    }
    PutF32(bytes, 2.5f)
    PutU32(bytes, 2u)  // channel_count

    PutChannel(bytes, 0u, 2u, ANIM_PATH_TRANSLATION, 3u8)
    PutChannel(bytes, 4u, 1u, ANIM_PATH_ROTATION, 4u8)

    // Channel 0: times, then values.
    PutF32(bytes, 0.0f)
    PutF32(bytes, 2.5f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 10.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)

    // Channel 1: times, then values.
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 0.0f)
    PutF32(bytes, 1.0f)
}

//! "Second", 1 s, one rotation key on joint 7. The artifact holds two clips on purpose: the
//! decoder carries its read offset from clip to clip, and with the offset passed by value every
//! clip came back as a copy of the first one. A single-clip artifact cannot show that.
def private PutSecondClip(var bytes : array<uint8>&) {
    let name = "Second"
    PutU32(bytes, uint(length(name)))
    for (i in range(length(name))) {
        bytes |> push(uint8(character_at(name, i)))
    }
    PutF32(bytes, 1.0f)
    PutU32(bytes, 1u)  // channel_count

    PutChannel(bytes, 7u, 1u, ANIM_PATH_ROTATION, 4u8)

    PutF32(bytes, 0.0f)  // time
    PutF32(bytes, 0.0f)  // value x
    PutF32(bytes, 0.0f)  // y
    PutF32(bytes, 0.0f)  // z
    PutF32(bytes, 1.0f)  // w
}

def private BuildArtifact() : array<uint8> {
    var bytes : array<uint8>
    PutU32(bytes, ANIM_MAGIC)
    PutU32(bytes, ANIM_VERSION)
    PutU32(bytes, 2u)  // clip_count
    PutU32(bytes, 0u)  // pad
    PutTakeClip(bytes)
    PutSecondClip(bytes)
    return <- bytes
}

// --- reader side ------------------------------------------------------------------------

[export]
def main() {
    var bytes := BuildArtifact()

    var clips : array<AnimClip>
    Check(Anim::DecodeClips(bytes, clips), "artifact decodes")
    if (length(clips) != 2) {
        print("FAIL: expected 2 clips, got {length(clips)}\n")
        return 1
    }

    Check(clips[0].name == "Take", "clip name, got '{clips[0].name}'")
    Check(Near(clips[0].duration, 2.5f), "clip duration, got {clips[0].duration}")
    Check(length(clips[0].channels) == 2, "channel count, got {length(clips[0].channels)}")
    if (length(clips[0].channels) != 2) {
        return 1
    }

    Check(clips[0].channels[0].joint == 0u, "first channel joint, got {clips[0].channels[0].joint}")
    Check(clips[0].channels[0].path == ANIM_PATH_TRANSLATION, "first channel path is translation")
    Check(clips[0].channels[0].components == 3u8, "first channel components")
    Check(length(clips[0].channels[0].times) == 2, "first channel keys, got {length(clips[0].channels[0].times)}")
    Check(length(clips[0].channels[0].values) == 6, "first channel values, got {length(clips[0].channels[0].values)}")
    Check(Near(clips[0].channels[0].times[1], 2.5f), "second key time, got {clips[0].channels[0].times[1]}")

    Check(clips[0].channels[1].joint == 4u, "second channel joint, got {clips[0].channels[1].joint}")
    Check(clips[0].channels[1].path == ANIM_PATH_ROTATION, "second channel path is rotation")
    Check(clips[0].channels[1].components == 4u8, "second channel components")
    Check(Near(clips[0].channels[1].values[3], 1.0f), "rotation w, got {clips[0].channels[1].values[3]}")

    // The decoded clip samples like an authored one: halfway between the keys of channel 0.
    let half = Anim::SampleChannel(clips[0].channels[0], 1.25f)
    Check(Near(half.x, 5.0f), "sampled translation x at half time, got {half.x}")
    Check(Near(half.y, 0.0f) && Near(half.z, 0.0f), "sampled translation y/z stay zero")

    // The second clip must start where the first one ended: the read offset travels through the
    // decode loop, and a copy of it makes every clip a copy of the first.
    Check(clips[1].name == "Second", "second clip name, got '{clips[1].name}'")
    Check(Near(clips[1].duration, 1.0f), "second clip duration, got {clips[1].duration}")
    Check(length(clips[1].channels) == 1, "second clip channel count, got {length(clips[1].channels)}")
    if (length(clips[1].channels) == 1) {
        Check(clips[1].channels[0].joint == 7u, "second clip channel joint, got {clips[1].channels[0].joint}")
        Check(clips[1].channels[0].path == ANIM_PATH_ROTATION, "second clip channel path is rotation")
        Check(Near(clips[1].channels[0].values[3], 1.0f), "second clip rotation w")
    }

    // Truncation and a wrong magic are a decode failure, not a panic and not half a clip.
    var truncated := BuildArtifact()
    resize(truncated, length(truncated) - 9)
    var bad : array<AnimClip>
    Check(!Anim::DecodeClips(truncated, bad), "truncated artifact is rejected")
    Check(length(bad) == 0, "truncated artifact decodes to nothing")

    var wrong_magic := BuildArtifact()
    wrong_magic[0] = uint8(0x42u)
    Check(!Anim::DecodeClips(wrong_magic, bad), "wrong magic is rejected")

    var empty : array<uint8>
    Check(!Anim::DecodeClips(empty, bad), "empty buffer is rejected")

    if (g_failures > 0) {
        print("FAILED: {g_failures}\n")
        return 1
    }
    return 0
}
