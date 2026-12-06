options gen2
options relaxed_assign = false

module AnimationPreview shared public

//! Editor preview of a rig's clips: pick a clip, play, pause and scrub it without entering Play.
//!
//! The panel follows the selection exactly like the skeleton overlay: whatever rig the selected
//! entity belongs to is the one it drives. Preview is nothing but the runtime path — the rig gets
//! the same `AnimSet` and `AnimPlayer` a game would attach, and the joints are written by
//! `Anim::AdvancePlayer`, so a clip that plays here plays in the game.
//!
//! Clips are read from the model's animation artifact by path, because an editor artifact is a
//! file on disk. The game will take the same bytes from a pak chunk; the decoder is the same.
//!
//! The pose the rig had before the preview is captured once and restored when the panel moves to
//! another rig or the preview is stopped: the joints are ordinary authored entities, and a
//! preview that leaves them posed would quietly edit the scene.

require math
require strings
require daslib/async_boost
require daslib/coroutines

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2

require TryEditor
require tryengine/core/AsyncTaskManager
require tryengine/core/Log
require tryengine/content/FileReader
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning
require tryengine/animation/Anim
require tryengine/animation/AnimBinary
require tryeditor/panels/debug/SkeletonDebug
require tryeditor/panels/scene/Hierarchy

//! The rig the panel drives; `INVALID_ENTITY_ID` when the selection has no skeleton.
var private g_rig : EntityId = INVALID_ENTITY_ID
//! Rig the user stopped by hand. The preview follows the selection, so without this the next
//! frame would engage the same rig again and the authored pose could never be restored.
var private g_stopped : EntityId = INVALID_ENTITY_ID
//! What the panel shows under the widgets: a load in flight, a decode failure, or nothing.
var private g_status : string = ""
var private g_loading : bool = false

//! Joint entities and their local pose at the moment the preview started.
var private g_restore_joints : array<EntityId>
var private g_restore_local : array<Transform>
var private g_have_restore : bool = false

// Widget states are declared here instead of being generated at the call site: their values
// mirror the `AnimPlayer` component the panel reads every frame, so they must be reachable by
// name. `@safe_when_uninitialized` because `ComboState` holds a scratch buffer and is not
// copy-constructible, so there is no initializer to write.
var private @safe_when_uninitialized g_clip_combo : ComboState
var private @safe_when_uninitialized g_time_slider : SliderStateFloat
var private @safe_when_uninitialized g_speed_slider : SliderStateFloat
var private @safe_when_uninitialized g_loop_toggle : ToggleState
var private @safe_when_uninitialized g_play_button : ClickState
var private @safe_when_uninitialized g_restart_button : ClickState
//! Rig whose player the widget states were last synced from.
var private g_synced_rig : EntityId = INVALID_ENTITY_ID

def private DetachPreview(rig : EntityId) {
    if (rig == INVALID_ENTITY_ID || !EcsIsAlive(rig)) {
        return
    }
    if (EcsHas(rig, type<AnimPlayer>)) {
        EcsRemove(rig, type<AnimPlayer>)
    }
    if (EcsHas(rig, type<AnimSet>)) {
        EcsRemove(rig, type<AnimSet>)
    }
}

//! Drops the preview state without touching entities. The world is replaced by a scene load, so
//! the captured ids belong to a heap that no longer exists and writing the pose back would edit
//! whatever entity recycled the id.
def public Reset() {
    g_rig = INVALID_ENTITY_ID
    g_stopped = INVALID_ENTITY_ID
    g_status = ""
    g_loading = false
    g_synced_rig = INVALID_ENTITY_ID
    g_have_restore = false
    g_restore_joints.clear()
    g_restore_local.clear()
}

//! Puts the joints back where the preview found them.
def private RestorePose() {
    if (!g_have_restore) {
        return
    }
    if (g_rig != INVALID_ENTITY_ID && EcsIsAlive(g_rig)) {
        for (i in range(length(g_restore_joints))) {
            if (EcsIsAlive(g_restore_joints[i])) {
                EcsSet(g_restore_joints[i], g_restore_local[i])
            }
        }
        UpdateWorldTransformsFor(g_rig)
    }
    g_have_restore = false
    g_restore_joints.clear()
    g_restore_local.clear()
}

//! Snapshot of the local pose of every joint, taken before the first clip frame is written.
def private CapturePose() {
    var pose := SkeletonPose()
    if (!EcsTryGet(g_rig, type<SkeletonPose>, pose)) {
        return
    }
    g_restore_joints.clear()
    g_restore_local.clear()
    for (joint in pose.joints) {
        var local := Transform()
        if (!EcsTryGet(joint, type<Transform>, local)) {
            continue
        }
        g_restore_joints |> push(joint)
        g_restore_local |> push(local)
    }
    g_have_restore = true
}

def private EnsurePlayer() {
    if (!EcsHas(g_rig, type<AnimSet>) || EcsHas(g_rig, type<AnimPlayer>)) {
        return
    }
    EcsSet(g_rig, AnimPlayer())
}

[async]
def private LoadClipsTask(rig : EntityId; path : string) : void {
    var failed = false
    let size : uint64 <- await(FileReader::GetFileSize(path))
    var clips : array<AnimClip>
    if (size == 0ul) {
        g_status = "clip artifact not found: {path}"
        failed = true
    } else {
        let bytes : array<uint8> <- await(FileReader::ReadFile(path, 0ul, uint(size)))
        if (!AnimBinary::DecodeClips(bytes, clips) || length(clips) == 0) {
            g_status = "clip artifact did not decode: {path}"
            failed = true
        }
    }

    g_loading = false
    // The entity can be gone by the time the read finishes: a scene load or a delete replaces the
    // world while the file is still in flight.
    if (!failed && rig == g_rig && EcsIsAlive(rig)) {
        EcsSet(rig, AnimSet(clips <- clips))
        EnsurePlayer()
    }
}

//! Reads the artifact of the rig's model, once per rig: the decoded form lives in `AnimSet`.
def private RequestClips() {
    var skeleton := Skeleton()
    if (!EcsTryGet(g_rig, type<Skeleton>, skeleton)) {
        return
    }
    if (skeleton.clips == 0ul || skeleton.clip_count == 0u) {
        g_status = "this model has no baked clips"
        return
    }
    if (EcsHas(g_rig, type<AnimSet>)) {
        EnsurePlayer()
        return
    }

    var source = ""
    if (skeleton.model != 0ul) {
        source = GetAssetSourcePath(skeleton.model)
    }
    if (source == "") {
        g_status = "this rig has no model id: drop the model again after a reimport"
        return
    }
    let path = GetSubArtifactPath(source, skeleton.model, skeleton.clips)
    if (path == "") {
        g_status = "cannot resolve the clip artifact path"
        return
    }

    g_loading = true
    g_status = ""
    StartTask(LoadClipsTask(g_rig, path))
}

//! Follows the selection; switching rig restores the pose of the previous one.
def private FollowSelection() {
    var want := INVALID_ENTITY_ID
    if (selected_eid != INVALID_ENTITY_ID && EcsIsAlive(selected_eid)) {
        want = SkeletonDebug::SkeletonOf(selected_eid)
    }
    if (g_stopped != INVALID_ENTITY_ID && !EcsIsAlive(g_stopped)) {
        g_stopped = INVALID_ENTITY_ID
    }
    if (want == g_rig) {
        return
    }

    RestorePose()
    DetachPreview(g_rig)
    g_rig = want
    g_status = ""
    g_loading = false
    g_synced_rig = INVALID_ENTITY_ID
    // Coming back to a rig the user stopped keeps it stopped; the panel offers to start it.
    if (g_rig != INVALID_ENTITY_ID && g_rig != g_stopped) {
        RequestClips()
    }
}

//! Advances the preview. Called once per editor frame, before the frame is drawn, so the joints
//! the camera shows are the ones written here.
def public Update(dt : float) {
    FollowSelection()
    if (g_rig == INVALID_ENTITY_ID || g_rig == g_stopped || g_loading || !EcsIsAlive(g_rig)) {
        return
    }
    if (!EcsHas(g_rig, type<AnimSet>)) {
        return
    }
    if (!g_have_restore) {
        // The skin binding is built by the frame's render pass, so the first frame after the
        // clips load has nothing to capture yet. Waiting keeps the snapshot the authored pose
        // instead of a pose this preview already wrote.
        CapturePose()
        if (!g_have_restore) {
            return
        }
    }
    if (Anim::AdvancePlayer(g_rig, dt)) {
        // A clip writes the joints, not their world pose: recompose this subtree instead of the
        // whole scene, which runs its own pass anyway.
        UpdateWorldTransformsFor(g_rig)
    }
}

//! Stops the preview and gives the rig its authored pose back. The button behind it.
def public StopPreview() {
    RestorePose()
    DetachPreview(g_rig)
    g_stopped = g_rig
    g_status = ""
    g_synced_rig = INVALID_ENTITY_ID
}

//! Engages the preview on the current rig again after `StopPreview`.
def public StartPreview() {
    g_stopped = INVALID_ENTITY_ID
    if (g_rig != INVALID_ENTITY_ID) {
        RequestClips()
    }
}

def private DrawPlayer(clips : AnimSet&) {
    var player := AnimPlayer()
    if (!EcsTryGet(g_rig, type<AnimPlayer>, player)) {
        return
    }

    var names : array<string>
    for (i in range(length(clips.clips))) {
        names |> push(clips.clips[i].name)
    }

    var updated := player
    var changed := false

    if (g_synced_rig != g_rig) {
        g_clip_combo.value = int(player.clip)
        g_time_slider.value = player.time
        g_speed_slider.value = player.speed
        g_loop_toggle.value = player.loop
        g_synced_rig = g_rig
    }

    if (combo(g_clip_combo, (text = "Clip", items = names))) {
        updated.clip = uint(clamp(g_clip_combo.value, 0, length(names) - 1))
        updated.time = 0.0f
        changed = true
    }

    let index = int(updated.clip)
    if (index < 0 || index >= length(clips.clips)) {
        return
    }
    let duration = clips.clips[index].duration

    if (button(g_play_button, (text = player.paused ? "Play" : "Pause"))) {
        updated.paused = !player.paused
        changed = true
    }
    if (button(g_restart_button, (text = "Restart"))) {
        updated.time = 0.0f
        updated.paused = false
        g_time_slider.value = 0.0f
        changed = true
    }

    // The slider shows the playhead and scrubs it. The widget stores its value in the state, so
    // the clock is copied in before the call and read back when the user moved it; a drag pauses
    // the clip, otherwise the next frame would pull the handle back to the clock.
    g_time_slider.value = updated.time
    g_time_slider.bounds = (0.0f, max(duration, 0.001f))
    if (slider_float(g_time_slider, (text = "Time", format = "%.3f"))) {
        updated.time = clamp(g_time_slider.value, 0.0f, duration)
        updated.paused = true
        changed = true
    }

    g_speed_slider.bounds = (-2.0f, 2.0f)
    if (slider_float(g_speed_slider, (text = "Speed", format = "%.2f"))) {
        updated.speed = g_speed_slider.value
        changed = true
    }

    if (checkbox(g_loop_toggle, (text = "Loop"))) {
        updated.loop = g_loop_toggle.value
        changed = true
    }

    text(ANIMATION_TIME, (text = "{updated.time:.3f} / {duration:.3f} s"))

    if (changed) {
        EcsSet(g_rig, updated)
    }
}

def private DrawRig() {
    if (!EcsIsAlive(g_rig)) {
        return
    }
    var skeleton := Skeleton()
    if (!EcsTryGet(g_rig, type<Skeleton>, skeleton)) {
        return
    }
    text(ANIMATION_RIG, (text = "Rig: {skeleton.joint_count} joints, {skeleton.clip_count} clip(s)"))
    if (g_rig == g_stopped) {
        if (button(ANIMATION_START, (text = "Start preview"))) {
            StartPreview()
        }
        return
    }
    if (g_status != "") {
        text(ANIMATION_STATUS, (text = g_status))
    }
    if (g_loading) {
        return
    }

    var clips := AnimSet()
    if (!EcsTryGet(g_rig, type<AnimSet>, clips)) {
        return
    }
    DrawPlayer(clips)

    if (button(ANIMATION_STOP, (text = "Stop preview"))) {
        StopPreview()
    }
}

def public Draw() {
    window(ANIMATION_WINDOW, (text = "Animation", closable = false, flags = ImGuiWindowFlags.None)) {
        if (g_rig == INVALID_ENTITY_ID) {
            text(ANIMATION_HINT, (text = "Select an entity of a rigged model."))
        } else {
            DrawRig()
        }
    }
}
