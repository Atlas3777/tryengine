options gen2
options no_aot
options relaxed_assign = false
options gc

//! `REQUIRE_NOT` excludes entities that carry a component. The terms are archetype filters,
//! not a presence check per row, so a query and a typed [system] both use the same decorator.
//! Run with the project file: daslang -project project.das_project tools/tests/ecs_query_filter.das

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[Component]
struct Pos {
    x : int
}

[Component]
struct Tag {
    v : int
}

[Component]
struct Slow {
    v : int
}

[Component]
struct Extra {
    v : int
}

[Component]
struct Ghost {
    v : int
}

[Relationship]
struct Linked {}

[Script]
struct Marked {
    v : int = 0
}

var g_tag_rows = 0
var g_two_rows = 0

[system(phase = "filter_test")]
def TypedFilter(eid : Ecs::EntityId; p : Pos) {
    REQUIRE_NOT(Tag)
    g_tag_rows += 1
}

[system(phase = "filter_test")]
def TypedFilterTwo(eid : Ecs::EntityId; p : Pos) {
    REQUIRE_NOT(Tag, Slow)
    g_two_rows += 1
}

def CountWithoutTag() : int {
    var rows = 0
    query() $(eid : Ecs::EntityId; p : Pos) {
        REQUIRE_NOT(Tag)
        rows += 1
    }
    return rows
}

def CountWithoutTagSlow() : int {
    var rows = 0
    query() $(eid : Ecs::EntityId; p : Pos) {
        REQUIRE_NOT(Tag, Slow)
        rows += 1
    }
    return rows
}

def CountWithoutMarked() : int {
    var rows = 0
    query() $(eid : Ecs::EntityId; p : Pos) {
        REQUIRE_NOT(Marked)
        rows += 1
    }
    return rows
}

def CountWithoutFive() : int {
    var rows = 0
    query() $(eid : Ecs::EntityId; p : Pos) {
        REQUIRE_NOT(Tag, Slow, Extra, Ghost, Marked)
        rows += 1
    }
    return rows
}

def AddPos(eid : Ecs::EntityId; x : int) {
    unsafe {
        Ecs::ecs_add_any(eid, type<Pos>, addr(Pos(x = x)))
    }
}

def AddTag(eid : Ecs::EntityId) {
    unsafe {
        Ecs::ecs_add_any(eid, type<Tag>, addr(Tag(v = 1)))
    }
}

def AddSlow(eid : Ecs::EntityId) {
    unsafe {
        Ecs::ecs_add_any(eid, type<Slow>, addr(Slow(v = 1)))
    }
}

def AddExtra(eid : Ecs::EntityId) {
    unsafe {
        Ecs::ecs_add_any(eid, type<Extra>, addr(Extra(v = 1)))
    }
}

def AddGhost(eid : Ecs::EntityId) {
    unsafe {
        Ecs::ecs_add_any(eid, type<Ghost>, addr(Ghost(v = 1)))
    }
}

def Fail(msg : string) : int {
    print("FAIL: {msg}\n")
    return 1
}

[export]
def main() : int {
    Ecs::ecs_reset()

    let plain = Spawn()
    AddPos(plain, 1)
    let tagged = Spawn()
    AddPos(tagged, 2)
    AddTag(tagged)
    let slow = Spawn()
    AddPos(slow, 3)
    AddSlow(slow)
    let both = Spawn()
    AddPos(both, 4)
    AddTag(both)
    AddSlow(both)
    let marked = Spawn()
    AddPos(marked, 5)
    AttachMarked(marked)
    let extra = Spawn()
    AddPos(extra, 6)
    AddExtra(extra)

    // A pair term and an absence term filter the same row set.
    AddPair(plain, Linked(), tagged)

    if (CountWithoutTag() != 4) return Fail("REQUIRE_NOT(Tag) rows {CountWithoutTag()}")
    if (CountWithoutTagSlow() != 3) return Fail("REQUIRE_NOT(Tag, Slow) rows {CountWithoutTagSlow()}")
    if (CountWithoutMarked() != 5) return Fail("REQUIRE_NOT(Marked) rows {CountWithoutMarked()}")
    if (CountWithoutFive() != 1) return Fail("REQUIRE_NOT(five) rows {CountWithoutFive()}")

    var pairRows = 0
    query() $(eid : Ecs::EntityId; p : Pos; rel : Pair(type<Linked>)) {
        REQUIRE_NOT(Tag)
        if (eid == plain) {
            pairRows += 1
        }
    }
    if (pairRows != 1) return Fail("pair + REQUIRE_NOT rows {pairRows}")

    // The typed-argument form declares the same filter on the system body.
    g_tag_rows = 0
    g_two_rows = 0
    Ecs::RunSystems("filter_test")
    if (g_tag_rows != 4) return Fail("typed system REQUIRE_NOT(Tag) rows {g_tag_rows}")
    if (g_two_rows != 3) return Fail("typed system REQUIRE_NOT(Tag, Slow) rows {g_two_rows}")

    // The query cache learns archetypes created after the filter was first evaluated.
    let late = Spawn()
    AddPos(late, 7)
    AddExtra(late)
    AddGhost(late)
    let lateTagged = Spawn()
    AddPos(lateTagged, 8)
    AddExtra(lateTagged)
    AddGhost(lateTagged)
    AddTag(lateTagged)
    if (CountWithoutTag() != 5) return Fail("late archetype rows {CountWithoutTag()}")

    // Migrating an entity into the excluded archetype removes it from the next run.
    AddTag(plain)
    if (CountWithoutTag() != 4) return Fail("migrated entity rows {CountWithoutTag()}")

    print("REQUIRE_NOT ok\n")
    return 0
}
