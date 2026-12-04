options gen2
require ecs2/ecs2_macro

//! expect: compile-error
//!
//! Negative compile test: a type that is not a component cannot be asked for. The marker
//! above keeps tools/agent/das-check.sh from turning this into a failure; verify by hand:
//!
//!     daslang -project project.das_project experiments/ecs2/type_safety_negative.das
//!     # must print error[30341]: no matching functions or generics: ecs_get(NotAComponent, ...)

struct NotAComponent { value : int }

[ecs_component]
struct Position { x : float }

[export]
def main() {
    ecs_reset()
    let e = ecs_create()
    ecs_add(e, Position(x = 1.0))
    // no ecs_get(type<NotAComponent>, ...) overload exists: the component set is a
    // compile-time fact
    let bad = ecs_get(type<NotAComponent>, e)
    print("{bad.value}\n")
}
