options gen2
options relaxed_assign = false

module GameLogic shared public

//! The game's frame: the systems and their order live here so the game host and the benchmark
//! host run the same frame instead of keeping two copies of it.
//!
//! `run` is the caller's gameplay gate (the loader is done, the game is not paused, no screen
//! covers the HUD); `GameUpdate` owns that policy and passes the result in. `fixed_steps > 0`
//! selects the benchmark's deterministic mode: exactly that many fixed ticks per rendered
//! frame without advancing the wall clock. `fixed_steps == 0` follows the physics fixed clock.
//! Session controls and the UI stay with the host: they are presentation, not world systems.

require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/Schedule
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Procedural
require tryengine/world/Terrain

def private FixedTick() {
    // Snapshot before the tick: the previous and current poses then differ by one fixed step.
    SnapshotPrevWorldTransforms()
    Schedule::Tick(Physics::kFixedStep)
    Physics::Step()
    Ecs::DispatchScripts()
}

//! One rendered frame. The fixed loop owns the single world transform pass per tick; the
//! interpolation pass runs last, before terrain. A starter game adds its own systems inside
//! `FixedTick` and its per-frame input/camera around the loop, keeping that order.
def public Update(run : bool; fixed_steps : int = 0) {
    // Runtime geometry: recipe components own the meshes, the game host only keeps them in sync.
    Procedural::Update()

    if (run) {
        UpdateWorldTransforms()
        if (fixed_steps > 0) {
            // Fixed benchmark mode: the physics clock is not advanced, so every run performs the
            // same number of ticks per rendered frame on any machine.
            for (i in range(fixed_steps)) {
                FixedTick()
                UpdateWorldTransforms()
            }
        } else {
            // The game's loop: the accumulator takes the real frame delta, so physics advances by
            // `kFixedStep` whatever the frame rate is, and a slow frame gets more steps.
            Physics::BeginFixedFrame()
            while (Physics::NextFixedStep()) {
                FixedTick()
                UpdateWorldTransforms()
            }
            Physics::EndFixedFrame()
        }
    }

    UpdateWorldTransforms()
    if (run) {
        UpdateRenderTransforms(fixed_steps > 0 ? 1.0f : Physics::FixedAlpha())
    }
    Terrain::Update(false)
}
