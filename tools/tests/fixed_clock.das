options gen2
options relaxed_assign = false

//! Headless check for the physics-owned fixed-step accumulator used by the game player
//! loop. It is pure arithmetic: no ECS, no simulation world, no window.

require math
require tryengine/physics/Physics

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

def private Near(a : float; b : float) : bool {
    return abs(a - b) <= 1.0e-4f
}

[export]
def main() : int {
    var clock = Physics::FixedClock()
    Physics::ResetFixedClock(clock)

    // 1.2 steps: one tick now, 0.2 of a tick left for the next frame.
    Physics::BeginFixedFrame(clock, 1.2f * Physics::kFixedStep)
    Check(Physics::NextFixedStep(clock), "the first tick runs")
    Check(!Physics::NextFixedStep(clock), "the remainder is smaller than one tick")
    Check(Near(clock.alpha, 0.2f), "alpha is the fraction left after the tick")
    Check(Near(clock.accumulator, 0.2f * Physics::kFixedStep), "the remainder stays in the clock")

    // The remainder is carried into the next frame instead of being dropped.
    Physics::BeginFixedFrame(clock, 0.8f * Physics::kFixedStep)
    Check(Physics::NextFixedStep(clock), "the carried remainder completes a tick")
    Check(Near(clock.accumulator, 0.0f), "the accumulator is empty after the second tick")
    Physics::EndFixedFrame(clock)

    // A stall is capped: eight ticks, and the backlog is dropped instead of replayed.
    Physics::BeginFixedFrame(clock, 1.0f)
    var ticks = 0
    while (Physics::NextFixedStep(clock)) {
        ticks++
    }
    Check(ticks == 8, "a long frame is capped at eight ticks")
    Physics::EndFixedFrame(clock)
    Check(Near(clock.accumulator, 0.0f), "the backlog is dropped after the cap")
    Physics::BeginFixedFrame(clock, 0.0f)
    Check(!Physics::NextFixedStep(clock), "the dropped backlog does not run later")

    Physics::ResetFixedClock(clock)
    Check(Near(clock.accumulator, 0.0f) && Near(clock.alpha, 0.0f) && clock.steps == 0,
          "reset clears the clock")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
