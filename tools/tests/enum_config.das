options gen2
options relaxed_assign = false

//! An enum component field keeps its own type name and a bare label in the config text:
//! `mood: Mood = Storm`. Writing a value to text and reading it back must be a no-op. The
//! label is the only spelling: the enum names its own type, and a number would be a second
//! representation to keep in sync with the names.

require math
require strings
require tryengine/content/ConfigFormat
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types

enum Mood : int {
    Unset = 0
    Calm = 1
    Storm = 5
}

[Component]
struct Weather {
    mood : Mood
    wind : float = 2.0f
}

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private SpawnOne(text : string) : EntityId {
    var tpl <- EcsIO::ReadTemplate(text)
    let read_error = EcsIO::TakeReadError()
    if (!empty(read_error)) {
        print("  read error: {read_error}\n")
        return INVALID_ENTITY_ID
    }
    var ids <- Ecs::SpawnTemplate(tpl)
    return length(ids) == 1 ? ids[0] : INVALID_ENTITY_ID
}

[export]
def main() : int {
    let eid = Spawn()
    EcsSet(eid, Weather(mood = Mood.Storm, wind = 3.5f))

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Scene, "enum")
    Check(!empty(text), "the entity writes as text")
    Check(find(text, "mood: Mood = Storm") >= 0, "an enum field keeps its type and a bare label")
    Check(find(text, "string = \"Storm\"") < 0, "an enum field is not written as a string")

    let restored_eid = SpawnOne(text)
    Check(restored_eid != INVALID_ENTITY_ID, "the text spawns one entity")
    if (restored_eid != INVALID_ENTITY_ID) {
        let restored = EcsGet(restored_eid, type<Weather>)
        Check(restored.mood == Mood.Storm, "the label comes back as the enum value")
        Check(abs(restored.wind - 3.5f) < 1e-4f, "the numeric neighbour survives")
    }

    // Write -> read -> spawn -> write is stable for the enum field as well.
    if (restored_eid != INVALID_ENTITY_ID) {
        let again = EcsIO::WriteTemplate(restored_eid, EcsIO::EcsTemplateKind.Scene, "enum")
        Check(again == text, "write -> read -> spawn -> write is stable")
    }

    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("ENUM CONFIG OK\n")
    return 0
}
