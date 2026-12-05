options gen2
options no_aot
options relaxed_assign = false

//! expect: compile-error
//! Negative test: a script field is a separate component, so it is not a field of the
//! script struct and `self.field := ...` must not compile. Expected: error[30928].
//!
//! Run: daslang -project project.das_project tools/tests/ecs_script_field_negative.das

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[Script]
struct S {
    x : int = 0

    def Bad() {
        self.x := 1
    }
}

[export]
def main() {
}
