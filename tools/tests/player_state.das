options gen2
options relaxed_assign = false

//! Player state lives in the `PlayerScript` fields on the entity, and the body command lives in
//! `BodyInput`: screens get one handle from `Player::Find` and read or write through it.

require daslib/fio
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

[export]
def main() : int {
    Check(!EcsIsAlive(Player::Find().eid), "a world without a player returns an invalid handle")

    let prefab = fread("game/content/Player.prefab")
    var tpl <- EcsIO::ReadTemplate(prefab)
    Check(empty(EcsIO::TakeReadError()), "the player prefab parses")
    var authored <- Ecs::SpawnTemplate(tpl)
    let from_prefab = Player::Find()
    Check(from_prefab.eid == authored[0], "the prefab spawns a player")
    Check(from_prefab.health.hp == 100.0f && from_prefab.gold == 50, "the prefab authors the script state")
    Ecs::ecs_reset()

    let first = Spawn()
    EcsSet(first, Health(hp = 40.0f, hp_max = 80.0f))
    AttachPlayerScript(first)

    let p = Player::Find()
    Check(p.eid == first, "find returns the spawned player")
    Check(p.health.hp == 40.0f && p.health.hp_max == 80.0f, "authored health survives the attach")
    Check(p.gold == 50 && p.volume == 0.6f, "script fields start from their defaults")
    Check(EcsHas(first, type<BodyInput>), "uses adds the body command component")

    p.gold := 7
    var health = p.health
    health.hp := 12.0f
    Check(p.gold == 7 && p.health.hp == 12.0f, "writes go through the script handle")

    let second = Spawn()
    AttachPlayerScript(second)
    Check(Player::Find().eid == first, "find keeps the first player")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
