options gen2
options relaxed_assign = false

module GameTime shared public

// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/core/Time public

struct GameClock : ClockTag {}
struct GameWorldClock : ClockTag {}
struct GameUIClock : ClockTag {}

//! The tags are `@live`: they address slots in the restored clock array, and the game clocks
//! must keep their pause/scale/total state across a reload of a running scene.
var @live game_clock       = GameClock()
var @live game_world_clock = GameWorldClock()
var @live game_ui_clock    = GameUIClock()

//! Fixed gameplay step. Systems in the `fixed` phase run with this dt; `present` runs once
//! per frame. `GameStart` passes it to `Physics::SetFixedStep`, so the default simulation
//! step matches gameplay. Physics owns its own step size; there is no second accumulator.
let public kFixedStep : float = 1.0f / 60.0f

//! Upper bound for the fixed loop. A long stall must not turn into an unbounded catch-up
//! spiral: after this many steps the backlog is dropped instead of being simulated later.
let private kMaxFixedSteps : int = 8

//! Fixed-step accumulator for the player loop. The game owns the loop and the calls; this
//! struct only keeps the arithmetic out of `GameUpdate`. `alpha` is the fraction of a step
//! left after the last tick: 0 right after a step, approaching 1 before the next one.
struct FixedClock {
    accumulator : float = 0.0f
    alpha : float = 0.0f
    steps : int = 0
}

def public ResetFixedClock(var clock : FixedClock&) {
    clock.accumulator = 0.0f
    clock.alpha = 0.0f
    clock.steps = 0
}

//! Adds this frame's gameplay delta. Call once per frame, before the fixed loop.
def public BeginFixedFrame(var clock : FixedClock&; dt : float) {
    if (dt > 0.0f) {
        clock.accumulator += dt
    }
    clock.steps = 0
    clock.alpha = clock.accumulator / kFixedStep
}

//! Yields one fixed tick, or false when the accumulator is empty or the catch-up limit is
//! reached. The loop body is the game's: this function only moves the clock.
def public NextFixedStep(var clock : FixedClock&) : bool {
    if (clock.accumulator < kFixedStep || clock.steps >= kMaxFixedSteps) {
        return false
    }
    clock.accumulator -= kFixedStep
    clock.steps++
    clock.alpha = clock.accumulator / kFixedStep
    return true
}

//! Drops the backlog after the catch-up limit. Call once per frame after the fixed loop.
def public EndFixedFrame(var clock : FixedClock&) {
    if (clock.steps >= kMaxFixedSteps) {
        clock.accumulator = 0.0f
        clock.alpha = 0.0f
    }
}

def RegisterGameTime() {
    TimeAttach(game_clock)
    TimeRegister(game_world_clock, game_clock)
    TimeRegister(game_ui_clock, game_clock)
}

//! The game clocks are wired on first use as well as in GameStart: the game screens read the
//! pause state, and a host that re-created the script context calls this to put the tags back
//! without knowing anything else. TimeInit registers the engine root clock before the first
//! UI frame, so the parent exists by then. Idempotent; a headless probe without the root clock
//! leaves the tags unregistered instead of asserting.
def public EnsureGameTime() {
    if (root_clock.slot_ < 0) {
        return
    }
    // Each tag is skipped by TimeRegister when it already has a slot, so this also repairs a
    // partially restored set (for example a stale @live entry) instead of returning early.
    RegisterGameTime()
}

//! Pause state of the gameplay clock. False while the clocks do not exist yet.
def public IsGamePaused() : bool {
    EnsureGameTime()
    return game_world_clock.slot_ >= 0 && TimeIsPaused(game_world_clock)
}

def public ToggleGamePaused() {
    EnsureGameTime()
    if (game_world_clock.slot_ >= 0) {
        TimeTogglePaused(game_world_clock)
    }
}