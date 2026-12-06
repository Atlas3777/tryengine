options gen2
options relaxed_assign = false

//! Clip sampling: a channel blends its keys, the player advances and wraps, and the pose lands
//! on the joint entity of the rig.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning
require tryengine/animation/Anim

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Near3(a : float3; b : float3) : bool {
    return abs(a.x - b.x) < 1e-4f && abs(a.y - b.y) < 1e-4f && abs(a.z - b.z) < 1e-4f
}

def private Near4(a : float4; b : float4) : bool {
    return abs(a.x - b.x) < 1e-3f && abs(a.y - b.y) < 1e-3f && abs(a.z - b.z) < 1e-3f && abs(a.w - b.w) < 1e-3f
}

def private MakeClip(var out : AnimClip&) {
    var times : array<float>
    times |> push(0.0f)
    times |> push(1.0f)

    var moved : array<float>
    moved |> push(0.0f)
    moved |> push(0.0f)
    moved |> push(0.0f)
    moved |> push(10.0f)
    moved |> push(0.0f)
    moved |> push(0.0f)

    let half = sqrt(0.5f)
    var turned : array<float>
    turned |> push(0.0f)
    turned |> push(0.0f)
    turned |> push(0.0f)
    turned |> push(1.0f)
    turned |> push(0.0f)
    turned |> push(0.0f)
    turned |> push(half)
    turned |> push(half)

    out.name = "test"
    out.duration = 1.0f
    out.channels |> emplace(AnimChannel(joint = 0u, path = ANIM_PATH_TRANSLATION, components = 3,
                                        times <- times, values <- moved))
    var turn_times : array<float>
    turn_times |> push(0.0f)
    turn_times |> push(1.0f)
    out.channels |> emplace(AnimChannel(joint = 0u, path = ANIM_PATH_ROTATION, components = 4,
                                        times <- turn_times, values <- turned))
}

[export]
def main() : int {
    let root = Spawn()
    ApplyEntityTransform(root, float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(root, Skeleton(joint_count = 1u))
    EcsSet(root, Joint(index = 0u))
    UpdateWorldTransforms()
    EnsureSkins()

    var pose := SkeletonPose()
    Check(EcsTryGet(root, type<SkeletonPose>, pose), "the rig builds its pose")
    Check(length(pose.joints) == 1, "the root is the only joint")

    var clip := AnimClip()
    MakeClip(clip)
    Check(abs(SampleChannel(clip.channels[0], 0.5f).x - 5.0f) < 1e-4f, "a channel blends its two keys")
    let turned = SampleChannel(clip.channels[1], 0.5f)
    let expected = float4(0.0f, 0.0f, sin(radians(45.0f) * 0.5f), cos(radians(45.0f) * 0.5f))
    Check(Near4(turned, expected), "a rotation channel slerps, not lerps")

    ApplyClip(clip, pose.joints, 0.25f)
    var local := Transform()
    EcsTryGet(pose.joints[0], type<Transform>, local)
    Check(Near3(local.position, float3(2.5f, 0.0f, 0.0f)), "a pose lands on the joint entity")
    let quarter = float4(0.0f, 0.0f, sin(radians(22.5f) * 0.5f), cos(radians(22.5f) * 0.5f))
    Check(Near4(local.rotation, quarter), "the rotation channel is applied")

    // Player: advance, wrap, and write the pose.
    var clips : array<AnimClip>
    clips |> emplace(clip)
    EcsSet(root, AnimSet(clips <- clips))
    EcsSet(root, AnimPlayer(clip = 0u, time = 0.0f, speed = 1.0f, loop = true))

    var changed : array<EntityId>
    AdvancePlayers(0.5f, changed)
    Check(length(changed) == 1 && changed[0] == root, "the player reports the rig it moved")
    EcsTryGet(pose.joints[0], type<Transform>, local)
    Check(Near3(local.position, float3(5.0f, 0.0f, 0.0f)), "half a second gives half the move")

    AdvancePlayers(0.75f, changed)
    EcsTryGet(pose.joints[0], type<Transform>, local)
    Check(Near3(local.position, float3(2.5f, 0.0f, 0.0f)), "a looping player wraps at the clip end")

    // Playback verbs: a name finds its clip, a typo is reported and leaves the player alone.
    var playback : array<AnimClip>
    var walk := AnimClip()
    MakeClip(walk)
    playback |> emplace(walk)
    var idle := AnimClip()
    MakeClip(idle)
    idle.name = "idle"
    playback |> emplace(idle)
    EcsSet(root, AnimSet(clips <- playback))

    var loaded := AnimSet()
    Check(EcsTryGet(root, type<AnimSet>, loaded) && length(loaded.clips) == 2, "the rig holds both clips")
    Check(ClipIndex(loaded, "idle") == 1, "a clip is found by name")
    Check(ClipIndex(loaded, "nope") == -1, "an unknown name has no index")

    Check(Play(root, "idle"), "playing a clip by name")
    var player := AnimPlayer()
    EcsTryGet(root, type<AnimPlayer>, player)
    Check(player.clip == 1u, "the named clip is selected, got {player.clip}")
    Check(!player.paused && player.time == 0.0f, "playing starts at the first frame")
    Check(IsPlaying(root, "idle") && !IsPlaying(root, "nope"), "IsPlaying answers for the current clip")

    Check(!Play(root, "nope"), "an unknown clip is refused")
    EcsTryGet(root, type<AnimPlayer>, player)
    Check(player.clip == 1u, "a refused play does not change the player")

    PlayIndex(root, 0u, false, 2.0f)
    EcsTryGet(root, type<AnimPlayer>, player)
    Check(player.clip == 0u && !player.loop && player.speed == 2.0f, "PlayIndex takes the index and the flags")

    Stop(root)
    EcsTryGet(root, type<AnimPlayer>, player)
    Check(player.paused && player.time == 0.0f, "Stop rewinds and holds the pose")
    Check(!IsPlaying(root, "test"), "a stopped rig is not playing")

    if (g_failures == 0) {
        print("animation: ok\n")
        return 0
    }
    return 1
}
