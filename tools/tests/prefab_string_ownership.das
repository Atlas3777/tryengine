options gen2
options relaxed_assign = false
options gc

//! A spawn plan owns the values it captured: a string field of a component stays alive after
//! the code that built it returned, and a spawned entity still reads the same value after the
//! heap was churned.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require tryengine/ecs/Types

var g_failures : int

let kExpected = "probe_payload_77777777"

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

// Built character by character so nothing outside the plan owns the string.
def BuildPlan() : Ecs::EcsTemplate {
    var tpl <- Ecs::EcsTemplate()
    let idx = Ecs::AddTemplateNode(tpl)
    var entity_name : Name = Name()
    var payload = "probe_payload_"
    for (ch in range(8)) {
        payload += "7"
    }
    entity_name.value = payload
    AddNameToTemplate(tpl, idx, entity_name)
    var transform = Transform()
    AddTransformToTemplate(tpl, idx, transform)
    return <- tpl
}

def ChurnHeap(count : int) {
    for (i in range(count)) {
        var junk = "ZZZZZZZZZZZZZZ"
        for (ch in range(8)) {
            junk += "Z"
        }
        if (i % 5000 == 0) {
            print("churn {i} '{junk}'\n")
        }
    }
}

[export]
def main() : int {
    var tpl <- BuildPlan()
    ChurnHeap(20000)
    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the plan spawns one entity")
    if (length(ids) == 1) {
        let value = EcsGet(ids[0], type<Name>).value
        print("name = '{value}'\n")
        Check(value == kExpected, "the plan keeps the string alive after its author dies")
    }
    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
