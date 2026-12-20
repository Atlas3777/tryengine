options gen2
options relaxed_assign = false

module BenchRunner shared public

//! The benchmark trigger and its measurement window.
//!
//! Attach `Benchmark` to any entity of a scene in the editor. Its `[on_attach]` registers the
//! run with the `bench` application; the scene itself supplies geometry, lights, camera and
//! physics, so a benchmark scene is authored like any other scene instead of being rebuilt in
//! code. The fields below are the scene's defaults and can be overridden from the command line
//! through `TRY_BENCH_*` variables.
//!
//! The measurement window is the same as in the old code-built benchmark: real time by
//! default (wall-clock seconds, unlimited frames, physics on its own 60 Hz clock), or the
//! fixed mode (`frames > 0`) where one rendered frame is `steps` simulation ticks and the
//! window is counted in frames. Warmup runs before the capture; terrain waits until every
//! chunk has been built so a capture never includes generation work.
//!
//! An editor Play session compiles this module too, so the component can be added and saved
//! there. `EnableHost` is called only by the `bench` application's entry point: without it
//! `[on_attach]` is a no-op and pressing Play in the editor never starts a capture or quits
//! the editor.

require daslib/env_registry
require math
require strings
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/world/Terrain

//! Starts the benchmark when the scene is loaded in the bench application.
[Script]
struct Benchmark {
    //! Wall-clock seconds of the measured window in real-time mode.
    seconds : float = 20.0
    //! Wall-clock seconds before the window: shaders, caches, settling physics.
    warmup_s : float = 2.0
    //! Measured frames in the fixed mode; `0` selects real time.
    frames : int = 0
    //! Warmup frames in the fixed mode (real time uses `warmup_s`).
    warmup_frames : int = 60
    //! Physics steps per rendered frame in the fixed mode.
    steps : int = 1
    //! Capture budget in megabytes; the frame log is capped by it.
    capture_mb : int = 64

    [on_attach]
    def OnAttach() {
        BenchRunner::Begin(entity.seconds, entity.warmup_s, entity.frames, entity.warmup_frames, entity.steps,
                           entity.capture_mb)
    }
}

var private g_host_enabled : bool
var private g_attached : bool
var private g_started : bool
var private g_finished : bool
var private g_capturing : bool
var private g_seconds : float = 20.0
var private g_warmup_s : float = 2.0
var private g_frames : int
var private g_warmup_frames : int = 60
var private g_steps : int = 1
var private g_capture_mb : int = 64
var private g_started_at : double
var private g_capture_at : double
var private g_frame : int
var private g_measured : int

def private EnvText(name : string) : string {
    return env_value_of(name)
}

def private EnvInt(name : string; fallback : int) : int {
    let text = EnvText(name)
    return empty(text) ? fallback : to_int(text)
}

def private EnvFloat(name : string; fallback : float) : float {
    let text = EnvText(name)
    return empty(text) ? fallback : to_float(text)
}

//! Called once by the bench application before it loads the scene. The editor never calls it,
//! which is what keeps a `Benchmark` component harmless in Play mode.
def public EnableHost() {
    g_host_enabled = true
    g_attached = false
    g_started = false
    g_finished = false
    g_capturing = false
    g_frame = 0
    g_measured = 0
}

def public Begin(seconds : float; warmup_s : float; frames : int; warmup_frames : int; steps : int;
                 capture_mb : int) {
    if (!g_host_enabled) {
        return
    }
    if (g_attached) {
        LogWarn(LogCategory.Script, "benchmark: the scene has more than one Benchmark script; keeping the first");
        return
    }
    g_attached = true
    g_seconds = max(0.1f, EnvFloat("TRY_BENCH_SECONDS", seconds))
    g_warmup_s = max(0.0f, EnvFloat("TRY_BENCH_WARMUP_S", warmup_s))
    g_frames = max(0, EnvInt("TRY_BENCH_FRAMES", frames))
    g_warmup_frames = max(0, EnvInt("TRY_BENCH_WARMUP", warmup_frames))
    g_steps = max(1, EnvInt("TRY_BENCH_STEPS", steps))
    g_capture_mb = max(1, EnvInt("TRY_BENCH_CAPTURE_MB", capture_mb))
    g_started = true
    g_finished = false
    g_capturing = false
    g_frame = 0
    g_measured = 0
    g_started_at = TimeTotal(root_clock)
    LogInfo(LogCategory.Script, "benchmark settings: {Describe()}")
}

//! The benchmark script is present and the host enabled it. The scene loader uses it to catch
//! a scene that was never given the component instead of timing out later.
def public IsAttached() : bool {
    return g_attached
}

//! One line for the log: the resolved values, after the environment overrides.
def public Describe() : string {
    return "seconds={g_seconds} warmup_s={g_warmup_s} frames={g_frames} warmup_frames={g_warmup_frames} steps={g_steps} capture_mb={g_capture_mb}"
}

//! Simulation ticks per rendered frame: `steps` in the fixed mode, `0` in real time where the
//! physics clock decides.
def public StepsPerFrame() : int {
    if (!g_started || g_finished) {
        return 0
    }
    return g_frames > 0 ? g_steps : 0
}

//! Opens or closes the measurement window for this frame. `true` means the run is over: the
//! host skips the frame's work and the application is already asked to quit.
def public FrameBegin() : bool {
    if (!g_started || g_finished) {
        return true
    }
    let now = TimeTotal(root_clock)
    if (!g_capturing) {
        var warmed = false
        if (g_frames > 0) {
            warmed = g_frame >= g_warmup_frames
        } else {
            warmed = float(now - g_started_at) >= g_warmup_s
        }
        if (!Terrain::IsSettled()) {
            warmed = false
        }
        if (warmed) {
            ProfileStartCapture(uint64(g_capture_mb) * 1024ul * 1024ul)
            g_capturing = true
            g_capture_at = now
            LogInfo(LogCategory.Script, "benchmark capture started at frame {g_frame}")
        }
        return false
    }

    var over = false
    if (g_frames > 0) {
        over = g_measured >= g_frames
    } else {
        over = float(now - g_capture_at) >= g_seconds
    }
    if (over) {
        ProfileStopCapture()
        LogInfo(LogCategory.Script, "benchmark done: {g_measured} frames in {float(now - g_capture_at)} s")
        g_finished = true
        g_started = false
        RequestQuit()
        return true
    }
    return false
}

//! Accounts one rendered frame after its simulation and render transforms were updated.
def public FrameEnd() {
    if (!g_started || g_finished) {
        return
    }
    g_frame += 1
    if (g_capturing) {
        g_measured += 1
    }
}
