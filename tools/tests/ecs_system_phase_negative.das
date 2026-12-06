//! expect: compile-error
options gen2
options no_aot
options relaxed_assign = false

//! A phase is not defaulted: a system that does not say where it runs is a compile error.
//! The game loop calls each phase explicitly, so silently choosing one would hide a bug.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[system]
def MissingPhase() {
}

[export]
def main() : int {
    return 0
}
