options gen2
options relaxed_assign = false

module Anim shared public

//! Clip playback for skeletons made of `Joint` entities.
//!
//! The data comes from the model's animation artifact (`AnimBinary`: joint-indexed channels,
//! times and values already in engine units). Decoding it into `AnimClip` is the loader's job;
//! this module owns sampling and application, so the same code serves the editor preview and
//! the game.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning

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
