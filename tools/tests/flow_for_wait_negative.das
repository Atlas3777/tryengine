options gen2
options no_aot
options relaxed_assign = false

//! A `for` loop keeps its native iterator, which can not cross a suspend, so `[flow]` refuses a
//! `wait` inside one instead of silently running the loop in one tick.
//! Run with the project file: daslang -project project.das_project tools/tests/flow_for_wait_negative.das

//! expect: compile-error

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Schedule
require tryengine/ecs/Flow

[Script]
struct Nested {
    step : int = 0

    [flow]
    def Run(count : int) {
        for (i in range(count)) {
            entity.step := i
            wait(1.0f)
        }
        entity.step := 100
    }
}
