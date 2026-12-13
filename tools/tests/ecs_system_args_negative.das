//! expect: compile-error
options gen2
options no_aot
options relaxed_assign = false

//! A system takes no annotation arguments. Phases, `after`/`before` and access lists are gone:
//! the caller decides the order, and a stray argument is a compile error instead of a silently
//! ignored label.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[system(phase = "update")]
def MissingPhase() {
}

[export]
def main() : int {
    return 0
}
