options gen2
options relaxed_assign = false

//! A `ubyte4` component field must survive the scene writer. `EcsIO` has its own sorted
//! ConfigFormat writer (`WriteCfgValue`), separate from `ConfigFormat`/`ConfigFormatBoost`;
//! when only the latter learned `u8x4`, saving a scene wrote `color: u8x4 =` with no value
//! and the next load failed with "unexpected symbol, expecting `[`". This test writes a real
//! component, reads the text back and respawns it.

require math
require strings
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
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
    EcsSet(eid, Name(value = "lamp"))
    EcsSet(eid, PointLight(color = ubyte4(255, 245, 230, 255), intensity = 12.0f, radius = 9.0f))

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Scene, "probe")
    Check(find(text, "color: u8x4 = [255 245 230 255]") >= 0, "the packed colour is written: {text}")

    var tpl <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the saved scene reads back")

    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the node spawns")
    if (length(ids) == 1) {
        var lamp : PointLight = PointLight()
        Check(EcsTryGet(ids[0], type<PointLight>, lamp), "the light is back")
        Check(lamp.color.x == 255 && lamp.color.y == 245 && lamp.color.z == 230 && lamp.color.w == 255,
              "every colour channel survives")
        Check(abs(lamp.intensity - 12.0f) < 1e-4f && abs(lamp.radius - 9.0f) < 1e-4f,
              "the other fields survive")
    }

    if (g_failures == 0) {
        print("OK: component colour round-trip\n")
    }
    return g_failures == 0 ? 0 : 1
}
