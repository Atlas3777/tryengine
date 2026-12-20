options gen2
options relaxed_assign = false

module GameLogic shared public

//! The game's frame: the systems and their order live here so the game host and the benchmark
//! host run the same frame instead of keeping two copies of it.
//!
//! `Update` is the list of systems in order, like `FixedTick`. The helpers hide the gate and
//! the fixed-step cadence: `SetBenchmarkFrame` selects the benchmark host, which runs the same
//! world and UI systems but never samples device input and can run a fixed number of ticks per
//! rendered frame.

require tryengine/content/Loader
require tryengine/core/Input
require tryengine/core/Time
require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/Schedule
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Procedural
require tryengine/ui/Ui
require tryengine/world/Terrain

var private g_benchmark : bool
var private g_fixed_steps : int

//! Marks this process as the benchmark host. `fixed_steps > 0` is the deterministic mode:
//! exactly that many fixed ticks per rendered frame without advancing the wall clock; `0`
//! follows the physics clock. The benchmark has no input source, so device input is skipped.
def public SetBenchmarkFrame(fixed_steps : int) {
    g_benchmark = true
    g_fixed_steps = fixed_steps
}

//! Gameplay runs only when the loader is done, the game clock is live and the game is not
//! paused. The benchmark scene always simulates.
def private CanRun() : bool {
    if (g_benchmark) {
        return true
    }
    if (Loader::IsActive() || Loader::IsFailed()) {
        return false
    }
    return !IsGamePaused() && TimeIsAdvancing(game_world_clock)
}

//! Session controls, above the player loop. The benchmark has no input source, so it skips
//! them along with device sampling.
def private UpdateSession() {
    if (g_benchmark) {
        return
    }
    if (Loader::IsActive()) {
        return
    }
    // The game pause key. It must not react to the editor's frozen clock: only a real game
    // pause may be toggled from here.
    if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || IsGamePaused())) {
        ToggleGamePaused()
    }
    if (!CanRun()) {
        SetMouseCaptured(false)
    }
}

//! The one fixed tick body.
def private FixedTick() {
    // Snapshot before the tick: the previous and current poses then differ by one fixed step.
    SnapshotPrevWorldTransforms()
    Schedule::Tick(Physics::kFixedStep)
    Physics::Step()
    Ecs::DispatchScripts()
}

//! Runs zero or more fixed ticks for this frame and keeps the world pass per tick. The game
//! follows the physics clock; the benchmark fixed mode runs exactly `g_fixed_steps` ticks
//! without advancing it.
def private RunFixedTicks() {
    if (!CanRun()) {
        return
    }
    if (g_fixed_steps > 0) {
        for (i in range(g_fixed_steps)) {
            FixedTick()
            UpdateWorldTransforms()
        }
    } else {
        Physics::BeginFixedFrame()
        while (Physics::NextFixedStep()) {
            FixedTick()
            UpdateWorldTransforms()
        }
        Physics::EndFixedFrame()
    }
}

def private RenderAlpha() : float {
    if (!CanRun()) {
        return 1.0f
    }
    return g_fixed_steps > 0 ? 1.0f : Physics::FixedAlpha()
}

def private UpdateUi() {
    Ui::Frame() {
    }
}

//! One rendered frame: the systems in order. The session and the UI run even while gameplay
//! is gated; the helpers hide the loading/pause checks and the fixed-step cadence.
def public Update() {
    UpdateSession()
    Procedural::Update()
    UpdateWorldTransforms()
    RunFixedTicks()
    UpdateWorldTransforms()
    UpdateRenderTransforms(RenderAlpha())
    Terrain::Update(false)
    UpdateUi()
}
