options gen2
options relaxed_assign = false

//! Transform and component values survive a text round-trip: the writer produces the format
//! the reader consumes, float fields keep their precision, and a tag string is carried by
//! value (it is not a name the archetype resolves later).

require math
require strings
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let eid = Spawn()
    let authored = Transform(
        position = float3(1.5f, -2.25f, 3.125f),
        rotation = normalize(float4(0.1f, 0.2f, 0.3f, 0.9f)),
        scale = float3(2.0f, 2.0f, 0.5f)
    )
    ApplyEntityTransform(eid, authored)
    EcsSet(eid, Name(value = "door with spaces"))
    EcsSet(eid, MeshScale(scale = float3(2.0f, 3.0f, 4.0f)))

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Scene, "roundtrip")
    Check(!empty(text), "the entity writes as text")

    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the text reads back")
    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the text spawns one entity")
    if (length(ids) != 1) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }

    let restored = EcsGet(ids[0], type<Transform>)
    Check(length(restored.position - authored.position) < 1e-4f, "the position survives")
    Check(abs(dot(restored.rotation, authored.rotation)) > 1.0f - 1e-4f, "the rotation survives")
    Check(length(restored.scale - authored.scale) < 1e-4f, "the scale survives")
    Check(EcsGet(ids[0], type<Name>).value == "door with spaces", "a string component survives")
    Check(length(EcsGet(ids[0], type<MeshScale>).scale - float3(2.0f, 3.0f, 4.0f)) < 1e-4f,
          "a second component survives")

    // Writing the restored entity gives the same text: the format is stable.
    let again = EcsIO::WriteTemplate(ids[0], EcsIO::EcsTemplateKind.Scene, "roundtrip")
    Check(again == text, "write -> read -> spawn -> write is stable")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
