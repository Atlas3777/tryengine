options gen2
options relaxed_assign = false

//! Player script: the authored prefab fields, the gameplay methods, the events and the command
//! components. Systems get the script from the entity; the test gets it the same way.

require daslib/fio
require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require trygame/gameplay/Body
require trygame/gameplay/Player

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

[export]
def main() : int {
    let prefab = fread("game/content/Player.prefab")
    var tpl <- EcsIO::ReadTemplate(prefab)
    Check(empty(EcsIO::TakeReadError()), "the player prefab parses")
    var ids <- Ecs::SpawnTemplate(tpl)
    let eid = ids[0]

    var p = PlayerScript()
    p.entity = MakeRef(eid, type<PlayerScript>)
    let player = p.entity
    Check(player.health.hp == 100.0f && player.gold == 50, "the prefab authors the script state")
    Check(EcsHas(eid, type<BodyInput>), "uses adds the body command component")
    Check(EcsHas(eid, type<CameraInput>), "uses adds the camera input component")

    p.TakeDamage(10.0f)
    Check(player.health.hp == 90.0f && player.damage_taken == 1, "TakeDamage is a script method")
    p.Fire(4.0f)
    Check(player.health.hp == 94.0f && player.clicks == 1, "Fire calls Heal")
    player.gold := 10
    p.BuyHealth(10, 25.0f)
    Check(player.health.hp == 100.0f && player.gold == 0, "BuyHealth spends gold and heals")

    emit(eid, PlayerDamage(amount = 20.0f))
    Ecs::ecs_barrier()
    Check(player.health.hp == 80.0f, "a player event reaches the script handler")

    var body_input = EcsGet(eid, type<BodyInput>)
    body_input.move = float2(1.0f, 0.0f)
    EcsSet(eid, body_input)
    Check(EcsGet(eid, type<BodyInput>).move == float2(1.0f, 0.0f), "the body command is component state")

    var look = EcsGet(eid, type<CameraInput>)
    look.pitch = 0.25f
    EcsSet(eid, look)
    Check(EcsGet(eid, type<CameraInput>).pitch == 0.25f, "the view pitch is component state")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
