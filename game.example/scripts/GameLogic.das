options gen2
options relaxed_assign = false

module GameLogic shared public

//! The game's frame: the systems and their order live here, so every host that runs the game
//! executes the same frame instead of keeping its own copy.
//!
//! `Update` is the list of systems in order, like `FixedTick`. The helpers own the frame
//! cadence: the game clock decides whether gameplay is advancing, the physics fixed clock
//! decides how many ticks this frame runs, and the UI is declared last.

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

//! Session controls, above the player loop.
def private UpdateSession() {
    if (pressed(Key.Escape) && (TimeIsAdvancing(game_world_clock) || IsGamePaused())) {
        ToggleGamePaused()
    }
    if (!TimeIsAdvancing(game_world_clock)) {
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

//! Runs zero or more fixed ticks for the game-world delta. A paused clock yields a zero delta;
//! a lagged frame yields several ticks; a host fixed-step override is resolved by physics.
def private RunFixedTicks() {
    Physics::BeginFixedFrame(TimeDelta(game_world_clock))
    while (Physics::NextFixedStep()) {
        FixedTick()
        UpdateWorldTransforms()
    }
    Physics::EndFixedFrame()
}

def private UpdateUi() {
    Ui::Frame() {
    }
}

//! One rendered frame: the systems in order.
def public Update() {
    UpdateSession()
    Procedural::Update()
    UpdateWorldTransforms()
    RunFixedTicks()
    UpdateWorldTransforms()
    UpdateRenderTransforms(Physics::FixedAlpha())
    Terrain::Update()
    UpdateUi()
}
