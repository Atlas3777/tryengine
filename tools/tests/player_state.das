options gen2
options relaxed_assign = false

//! Player script: the authored prefab fields, the gameplay methods and the change reactions.
//! Systems get the script from the entity; the test gets it the same way, from the spawned id.

require daslib/fio
require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/EcsIO
require tryengine/ecs/Types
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

def private CameraDirty(eid : EntityId) : bool {
    return EcsGet(eid, type<PlayerCamera>).dirty
}

def private ClearCamera(eid : EntityId) {
    var camera = EcsGet(eid, type<PlayerCamera>)
    camera.dirty = false
    EcsSet(eid, camera)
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
    Check(EcsHas(eid, type<CameraInput>) && EcsHas(eid, type<PlayerCamera>), "uses adds the camera components")
    Check(CameraDirty(eid), "a fresh player asks for a camera update")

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

    ClearCamera(eid)
    var body_input = EcsGet(eid, type<BodyInput>)
    body_input.move = float2(1.0f, 0.0f)
    EcsSet(eid, body_input)
    Ecs::ecs_barrier()
    Check(CameraDirty(eid), "a body input change marks the camera")

    ClearCamera(eid)
    var look = EcsGet(eid, type<CameraInput>)
    look.pitch = 0.25f
    EcsSet(eid, look)
    Ecs::ecs_barrier()
    Check(CameraDirty(eid), "a view change marks the camera")

    ClearCamera(eid)
    var transform = EcsGet(eid, type<Transform>)
    transform.position = float3(1.0f, 2.0f, 3.0f)
    EcsSet(eid, transform)
    Ecs::ecs_barrier()
    Check(CameraDirty(eid), "a pose change marks the camera")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
