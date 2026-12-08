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
require daslib/strings_boost

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning
require tryengine/animation/Anim
require tryeditor/panels/debug/SkeletonDebug
require tryeditor/panels/scene/Hierarchy
require tryeditor/core/EditorWindows

//! The rig the panel drives; `INVALID_ENTITY_ID` when the selection has no skeleton.
var private g_rig : EntityId = INVALID_ENTITY_ID
//! Rig the user stopped by hand. The preview follows the selection, so without this the next
//! frame would engage the same rig again and the authored pose could never be restored.
var private g_stopped : EntityId = INVALID_ENTITY_ID
//! What `Anim::EnsureClips` last said about the rig; the panel reports it instead of retrying.
var private g_clips_state : AnimClipsState = AnimClipsState.None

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
    g_clips_state = AnimClipsState.None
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

//! Asks the engine for the rig's clips. `Anim::EnsureClips` reads once and keeps the state on
//! the rig, so polling it every frame is what "load the clips" means here.
def private PollClips() {
    g_clips_state = Anim::EnsureClips(g_rig)
    if (g_clips_state == AnimClipsState.Ready) {
        EnsurePlayer()
    }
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
    g_clips_state = AnimClipsState.None
    g_synced_rig = INVALID_ENTITY_ID
}

//! Advances the preview. Called once per editor frame, before the frame is drawn, so the joints
//! the camera shows are the ones written here.
def public Update(dt : float) {
    FollowSelection()
    if (g_rig == INVALID_ENTITY_ID || g_rig == g_stopped || !EcsIsAlive(g_rig)) {
        return
    }
    PollClips()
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
    // The clip writes the joints' local transforms only. The world pass at the end of this
    // frame's loop composes them, so there is nothing to recompose here.
    Anim::AdvancePlayer(g_rig, dt)
}

//! Stops the preview and gives the rig its authored pose back. The button behind it.
def public StopPreview() {
    RestorePose()
    DetachPreview(g_rig)
    g_stopped = g_rig
    g_synced_rig = INVALID_ENTITY_ID
}

//! Engages the preview on the current rig again after `StopPreview`.
def public StartPreview() {
    g_stopped = INVALID_ENTITY_ID
}

//! Label in the clip list. Exports from Blender/FBX prefix every clip with the armature name
//! ("PW_armature|pig_idle"), which is the same for the whole file, so a narrow combo made four
//! different clips look like one entry repeated. The list shows the segment after the last '|',
//! the authored name is in the tooltip.
def private ClipLabel(name : string) : string {
    let parts <- split(name, "|")
    if (length(parts) <= 1) {
        return name
    }
    return parts[length(parts) - 1]
}

def private DrawPlayer(clips : AnimSet&) {
    var player := AnimPlayer()
    if (!EcsTryGet(g_rig, type<AnimPlayer>, player)) {
        return
    }

    var names : array<string>
    for (i in range(length(clips.clips))) {
        names |> push(ClipLabel(clips.clips[i].name))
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
    set_item_tooltip(ANIMATION_CLIP_NAME, (text = clips.clips[index].name))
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
    if (g_clips_state == AnimClipsState.None) {
        text(ANIMATION_STATUS, (text = "This model was imported without clips."))
        return
    }
    if (g_clips_state == AnimClipsState.Loading) {
        text(ANIMATION_STATUS, (text = "Loading clips..."))
        return
    }
    if (g_clips_state == AnimClipsState.Failed) {
        text(ANIMATION_STATUS, (text = "Clips failed to load, see the Log."))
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
    EditorWindows::BeforeWindow(ANIMATION_WINDOW, "Animation")
    window(ANIMATION_WINDOW, (text = "Animation", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Animation")
        if (g_rig == INVALID_ENTITY_ID) {
            text(ANIMATION_HINT, (text = "Select an entity of a rigged model."))
        } else {
            DrawRig()
        }
    }
}
