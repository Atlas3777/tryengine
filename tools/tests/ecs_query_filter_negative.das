options gen2
options no_aot
options relaxed_assign = false

//! A typo in a `REQUIRE_NOT` term is a compile error, not a silently ignored filter.
//! Run with the project file: daslang -project project.das_project tools/tests/ecs_query_filter_negative.das

//! expect: compile-error

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[Component]
struct Pos {
    x : int
}

[export]
def main() : int {
    query() $(p : Pos) {
        REQUIRE_NOT(NoSuchComponent)
    }
    return 0
}
