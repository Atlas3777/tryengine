options gen2
options relaxed_assign = false

//! Attach batch: a script's whole field set (plus the marker and `uses`) is one archetype
//! migration, not one per component. The fields are still ordinary components afterwards.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

[Script]
struct Many {
    a : int = 1
    b : int = 2
    c : int = 3
    d : int = 4
    note : string = "many"
}

[export]
def main() : int {
    Ecs::ecs_reset()
    let e = Spawn()
    let before = Ecs::ecs_archetype_count()
    Attach(e, type<Many>)
    let after = Ecs::ecs_archetype_count()
    Check(after - before == 1, "Attach migrates once for the whole field set")

    var m = MakeRef(e, type<Many>)
    Check(m.a == 1 && m.b == 2 && m.c == 3 && m.d == 4, "the batch keeps every field value")
    Check(m.note == "many", "a GC field still lives in its side table")

    Attach(e, type<Many>)
    Check(Ecs::ecs_archetype_count() == after, "a repeated Attach on the same entity creates no archetype")

    let e2 = Spawn()
    Attach(e2, type<Many>)
    Check(Ecs::ecs_archetype_count() == after, "a second entity reuses the archetype")
    var m2 = MakeRef(e2, type<Many>)
    Check(m2.a == 1 && m2.note == "many", "the second entity gets the defaults")

    Detach(e2, type<Many>)
    Check(!HasScript(e2, type<Many>), "detach removed the script")
    let beforeReattach = Ecs::ecs_archetype_count()
    Attach(e2, type<Many>)
    Check(HasScript(e2, type<Many>), "attach after detach works")
    Check(Ecs::ecs_archetype_count() == beforeReattach, "re-attach reuses an existing archetype")

    if (g_failures == 0) {
        print("ecs_attach_batch: all checks passed\n")
        return 0
    }
    print("ecs_attach_batch: {g_failures} failure(s)\n")
    return 1
}
