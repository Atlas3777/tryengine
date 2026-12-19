options gen2
options relaxed_assign = false

module Anim shared public

//! Clip playback for skeletons made of `Joint` entities: decode the model's animation artifact,
//! sample it and write the pose onto the joints.
//!
//! The data is the artifact `engine/resources/binary/AnimBinary.hpp` describes: joint-indexed
//! channels, times and values already in engine units. One artifact holds every clip of one
//! model and is addressed by `Skeleton.clips`; the model's other artifacts are not involved.
//!
//! The Loader reads and decodes the artifact during the Resources phase; `EnsureClips` attaches
//! that cached `AnimSet` to a rig and never starts a read itself. The editor preview and the
//! game use the same path, and the bytes come from the asset layer because the artifact is a
//! *runtime* artifact of the model and travels in the bundle pak.
//!
//! A corrupt or truncated artifact decodes to nothing: a model without animation is reported,
//! and nothing panics on a bad file.

require math
require strings
require daslib/linq
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning
require tryengine/content/AssetCache
require tryengine/content/Content
require tryengine/ecs/EcsIO
require tryengine/core/Log

//! One animated property of one joint.
struct AnimChannel {
    joint      : uint = 0
    path       : uint8 = 0     //!< 0 translation, 1 rotation, 2 scale
    components : uint8 = 3
    times      : array<float>
    values     : array<float>  //!< `times` count × components
}

struct AnimClip {
    name     : string = ""
    duration : float = 0.0f
    channels : array<AnimChannel>
}

let public ANIM_PATH_TRANSLATION : uint8 = 0
let public ANIM_PATH_ROTATION : uint8 = 1
let public ANIM_PATH_SCALE : uint8 = 2

// --- Artifact --------------------------------------------------------------------------
//
// Layout (little endian, tightly packed):
//
//     AnimHeader: magic:u32 version:u32 clip_count:u32 pad:u32
//     clip_count × { name_len:u32, name bytes, duration:f32, channel_count:u32,
//                    channel_count × { joint:u32 key_count:u32 path:u8 components:u8 pad:u16 },
//                    channel by channel: times f32[key_count], then values f32[key_count × components] }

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

def private DecodeClip(bytes : array<uint8>&; var at : int&; var clip : AnimClip&) : bool {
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

//! What a rig is playing right now. One per skeleton root.
//!
//! `paused` holds the pose still without losing `time`: the editor preview scrubs and pauses
//! through it, and a game that pauses a cutscene does the same instead of adding a speed-zero
//! convention that every caller would have to remember.
[Component(hidden, transient)]
struct AnimPlayer {
    clip   : uint = 0
    time   : float = 0.0f
    speed  : float = 1.0f
    loop   : bool = true
    paused : bool = false
}

//! Clips of one skeleton, decoded once. Runtime only: the encoded form is the artifact.
[Component(hidden, transient)]
struct AnimSet {
    clips : array<AnimClip>
}

def private Lerp3(a : float3; b : float3; t : float) : float3 {
    return a + (b - a) * t
}

def private Slerp(a : float4; b : float4; t : float) : float4 {
    var dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
    var to = b
    if (dot < 0.0f) {
        dot = -dot
        to = float4(-b.x, -b.y, -b.z, -b.w)
    }
    if (dot > 0.9995f) {
        return normalize(a + (to - a) * t)
    }
    let theta = acos(clamp(dot, -1.0f, 1.0f))
    let sin_theta = sin(theta)
    let wa = sin((1.0f - t) * theta) / sin_theta
    let wb = sin(t * theta) / sin_theta
    return normalize(a * wa + to * wb)
}

//! Index of the last key with `time <= t`, clamped into the key range.
def private KeyIndex(channel : AnimChannel&; t : float) : int {
    let count = length(channel.times)
    if (count == 0) {
        return 0
    }
    var lo := 0
    var hi := count - 1
    while (lo < hi) {
        let mid = (lo + hi + 1) / 2
        if (channel.times[mid] <= t) {
            lo = mid
        } else {
            hi = mid - 1
        }
    }
    return lo
}

//! Value of a channel at `t`, blended between the two neighbouring keys.
def public SampleChannel(channel : AnimChannel&; t : float) : float4 {
    let count = length(channel.times)
    if (count == 0) {
        return float4(0.0f)
    }
    if (count == 1) {
        let base = 0
        if (channel.path == ANIM_PATH_ROTATION) {
            return float4(channel.values[0], channel.values[1], channel.values[2], channel.values[3])
        }
        return float4(channel.values[0], channel.values[1], channel.values[2], 0.0f)
    }

    let i = KeyIndex(channel, t)
    let i1 = min(i + 1, count - 1)
    let t0 = channel.times[i]
    let t1 = channel.times[i1]
    let span = t1 - t0
    let k = span > 1.0e-6f ? clamp((t - t0) / span, 0.0f, 1.0f) : 0.0f

    let comps = int(channel.components)
    let stride = comps
    let a0 = i * stride
    let a1 = i1 * stride
    if (channel.path == ANIM_PATH_ROTATION) {
        return Slerp(float4(channel.values[a0], channel.values[a0 + 1], channel.values[a0 + 2],
                            channel.values[a0 + 3]),
                     float4(channel.values[a1], channel.values[a1 + 1], channel.values[a1 + 2],
                            channel.values[a1 + 3]),
                     k)
    }
    return float4(Lerp3(float3(channel.values[a0], channel.values[a0 + 1], channel.values[a0 + 2]),
                        float3(channel.values[a1], channel.values[a1 + 1], channel.values[a1 + 2]), k),
                  0.0f)
}

//! Writes one clip pose into the joint entities. `joints` is the skeleton's joint list in
//! `Joint.index` order, which is exactly what the channels index into.
def public ApplyClip(clip : AnimClip&; joints : array<EntityId>; t : float) {
    for (ci in range(length(clip.channels))) {
        let index = int(clip.channels[ci].joint)
        if (index < 0 || index >= length(joints)) {
            continue
        }
        var local := Transform()
        if (!EcsTryGet(joints[index], type<Transform>, local)) {
            continue
        }
        let value = SampleChannel(clip.channels[ci], t)
        let path = clip.channels[ci].path
        if (path == ANIM_PATH_TRANSLATION) {
            local.position = float3(value.x, value.y, value.z)
        } else {
            if (path == ANIM_PATH_ROTATION) {
                local.rotation = value
            } else {
                local.scale = float3(value.x, value.y, value.z)
            }
        }
        EcsSet(joints[index], local)
    }
}

//! Advances one skeleton and writes its pose. A paused player keeps its `time` and re-applies
//! the same pose, which is what the editor preview needs while scrubbing. False means the
//! entity has no player, no clips or no built binding, so there was nothing to write.
def public AdvancePlayer(eid : EntityId; dt : float) : bool {
    var player := AnimPlayer()
    if (!EcsTryGet(eid, type<AnimPlayer>, player)) {
        return false
    }
    var clips := AnimSet()
    if (!EcsTryGet(eid, type<AnimSet>, clips)) {
        return false
    }
    var pose := SkeletonPose()
    if (!EcsTryGet(eid, type<SkeletonPose>, pose)) {
        return false
    }
    let index = int(player.clip)
    if (index < 0 || index >= length(clips.clips)) {
        return false
    }

    let duration = clips.clips[index].duration
    var time := player.time
    if (!player.paused) {
        time += dt * player.speed
        if (player.loop) {
            if (duration > 0.0f) {
                time = time - floor(time / duration) * duration
            }
        } else {
            time = clamp(time, 0.0f, duration)
        }
    }
    time = clamp(time, 0.0f, max(duration, 0.0f))

    ApplyClip(clips.clips[index], pose.joints, time)

    if (time != player.time) {
        var updated := player
        updated.time = time
        EcsSet(eid, updated)
    }
    return true
}

//! Advances every player and writes its pose. Returns the roots whose pose changed, so the
//! caller can recompose those subtrees instead of the whole scene.
def public AdvancePlayers(dt : float; var out_changed : array<EntityId>) {
    out_changed.clear()
    query() $(eid : EntityId; player : AnimPlayer; skel : Skeleton) {
        if (AdvancePlayer(eid, dt)) {
            out_changed |> push(eid)
        }
    }
}

// --- Loading ----------------------------------------------------------------------------

//! What `EnsureClips` found for this rig.
enum public AnimClipsState {
    None,     //!< the model was imported without clips
    Loading,  //!< the Loader's read is still in flight
    Ready,    //!< `AnimSet` is attached and the rig can play
    Failed,   //!< the artifact was not preloaded or did not decode, and was logged
}

// One decoded clip artifact per uid. Written while the Loader polls clip resources, read by
// `EnsureClips` when a rig is spawned. The value stays cached like a compiled scene or prefab.
var private g_clips : table<uint64; AnimSet?>

[unused_argument(deps)]
def private CompileClips(id : uint64; var bytes : array<uint8>;
                         var deps : Content::Dependencies) : AnimSet? {
    var clips : array<AnimClip>
    if (!DecodeClips(bytes, clips) || length(clips) == 0) {
        LogWarn("clip artifact {id:d} did not decode")
        return null
    }
    return new AnimSet(clips <- clips)
}

//! Starts loading one clip artifact by uid. The Loader calls this in its Resources phase.
def public RequestClips(id : uint64) : bool {
    return AssetCache::Request("clip", id)
}

//! One step of the clip resource: bytes are taken and decoded when they land.
def public AdvanceClips(id : uint64) : AssetCache::AssetState {
    return AssetCache::AdvanceBytes(g_clips, id, @@CompileClips)
}

//! Abandons a clip that is still loading; a decoded artifact stays cached.
def public CancelClips(id : uint64) {
    AssetCache::Cancel(g_clips, id)
}

//! Drops every decoded clip artifact, ready or failed.
def public ClearClips() {
    AssetCache::Clear(g_clips, "clip")
}

//! Index of a clip by name, -1 when the rig has no such clip.
def public ClipIndex(clips : AnimSet&; name : string) : int {
    for (i in range(length(clips.clips))) {
        if (clips.clips[i].name == name) {
            return i
        }
    }
    return -1
}

//! Attaches the Loader-preloaded clip set to a rig. Never reads the asset layer itself: a
//! `Loading` answer means the Loader is still working, and `Failed` means the artifact was not
//! preloaded or did not decode. The rig gets the same clips in the editor and in the game.
def public EnsureClips(eid : EntityId) : AnimClipsState {
    if (EcsHas(eid, type<AnimSet>)) {
        return AnimClipsState.Ready
    }
    var skeleton := Skeleton()
    if (!EcsTryGet(eid, type<Skeleton>, skeleton)) {
        return AnimClipsState.None
    }
    if (skeleton.clips == 0ul || skeleton.clip_count == 0u) {
        return AnimClipsState.None
    }

    let state = AssetCache::State(skeleton.clips)
    if (state == AssetCache::AssetState.Loading) {
        return AnimClipsState.Loading
    }
    if (state != AssetCache::AssetState.Ready || !key_exists(g_clips, skeleton.clips) ||
        g_clips[skeleton.clips] == null) {
        LogWarn("rig {eid}: clip artifact {skeleton.clips} is not preloaded or failed to load")
        return AnimClipsState.Failed
    }

    let source = g_clips[skeleton.clips]
    var clips := clone(unsafe(*source).clips)
    EcsSet(eid, AnimSet(clips <- clips))
    return AnimClipsState.Ready
}

//! The text layer learns the animation artifact a scene or prefab names without spawning it.
[init]
def RegisterSkeletonTextDeps() {
    EcsIO::RegisterComponentDeps(Ecs::ecs_hash(type<Skeleton>),
        @(var cfg : ConfigFormat::StructField?; var deps : EcsIO::EcsTemplateDeps) : void {
            if (cfg == null) {
                return
            }
            var skeleton : Skeleton = Skeleton()
            EcsIO::ReadInto(cfg, skeleton)
            if (skeleton.clips != 0ul && !deps.clips.contains(skeleton.clips)) {
                deps.clips |> push(skeleton.clips)
            }
        })
}

// --- Playback ---------------------------------------------------------------------------

//! Starts a clip by name from its first frame. False when the rig has no clips loaded or no
//! clip with that name — a typo is reported, not silently played as clip zero.
def public Play(eid : EntityId; name : string; loop : bool = true; speed : float = 1.0f) : bool {
    var clips := AnimSet()
    if (!EcsTryGet(eid, type<AnimSet>, clips)) {
        return false
    }
    let index = ClipIndex(clips, name)
    if (index < 0) {
        LogWarn("rig {eid}: no clip named '{name}'")
        return false
    }
    EcsSet(eid, AnimPlayer(clip = uint(index), time = 0.0f, speed = speed, loop = loop, paused = false))
    return true
}

//! Same by index, for a caller that already resolved it.
def public PlayIndex(eid : EntityId; index : uint; loop : bool = true; speed : float = 1.0f) {
    EcsSet(eid, AnimPlayer(clip = index, time = 0.0f, speed = speed, loop = loop, paused = false))
}

//! Holds the last written pose and rewinds to the first frame.
def public Stop(eid : EntityId) {
    var player := AnimPlayer()
    if (!EcsTryGet(eid, type<AnimPlayer>, player)) {
        return
    }
    player.time = 0.0f
    player.paused = true
    EcsSet(eid, player)
}

//! True when the rig is playing that clip right now (a paused clip is not playing).
def public IsPlaying(eid : EntityId; name : string) : bool {
    var clips := AnimSet()
    if (!EcsTryGet(eid, type<AnimSet>, clips)) {
        return false
    }
    var player := AnimPlayer()
    if (!EcsTryGet(eid, type<AnimPlayer>, player) || player.paused) {
        return false
    }
    return int(player.clip) == ClipIndex(clips, name)
}
