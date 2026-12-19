options gen2
options relaxed_assign = false

//! Terrain physics is its own component and exposes a declarative button on Terrain. The
//! button adds the component, which the physics step turns into a Jolt heightfield.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/world/Terrain
require tryengine/world/TerrainPhysics

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    let defaults = TerrainPhysics()
    Check(abs(defaults.friction - 0.5f) < 1e-5f, "terrain physics has a default friction")
    Check(abs(defaults.restitution) < 1e-5f, "terrain physics starts without bounce")

    var found = false
    for (i in range(length(g_ecs_component_buttons))) {
        let action & = unsafe(g_ecs_component_buttons[i])
        if (action.component_hash == Ecs::ecs_hash(type<Terrain>) && action.text == "Generate physics") {
            found = true
        }
    }
    Check(found, "the Terrain component declares its physics button")

    let eid = Spawn()
    EcsSet(eid, Terrain(heightmap = 111ul, material = 222ul))
    for (i in range(length(g_ecs_component_buttons))) {
        let action & = unsafe(g_ecs_component_buttons[i])
        if (action.component_hash == Ecs::ecs_hash(type<Terrain>) && action.text == "Generate physics") {
            action.run(eid)
        }
    }
    Check(Ecs::EcsHas(eid, type<TerrainPhysics>), "the button adds the physics component")

    let text = EcsIO::WriteTemplate(eid, EcsIO::EcsTemplateKind.Prefab, "terrain_physics")
    var deps : EcsIO::EcsTemplateDeps
    var tpl <- EcsIO::ReadTemplateDeps(text, deps)
    Check(empty(EcsIO::TakeReadError()), "the terrain physics plan reads")
    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 1, "the plan spawns one node")
    if (length(ids) == 1) {
        Check(Ecs::EcsHas(ids[0], type<Terrain>), "the spawn keeps the terrain")
        Check(Ecs::EcsHas(ids[0], type<TerrainPhysics>), "the spawn keeps the physics component")
    }

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
