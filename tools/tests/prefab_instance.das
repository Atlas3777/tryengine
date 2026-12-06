options gen2
options relaxed_assign = false

//! Prefab instances in a spawn plan. A node may name a prefab document (`prefab: u64`); the
//! spawn expands that document, applies the node's own components as overrides on its root,
//! and capture writes the reference back instead of the expanded subtree. The test registers
//! the instance hooks itself, so the Ecs layer is covered without content files, the asset
//! registry or the prefab cache.

require strings
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

[Component(hidden, transient)]
struct Instance {
    id : uint64 = 0ul
}

var g_failures : int
let PREFAB_A = 11ul
let PREFAB_B = 22ul

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! Prefab A: root "A" with a child "A-child".
def BuildA() : Ecs::EcsTemplate {
    var tpl <- Ecs::EcsTemplate()
    let root = Ecs::AddTemplateNode(tpl)
    AddNameToTemplate(tpl, root, Name(value = "A"))
    let child = Ecs::AddTemplateNode(tpl, root)
    AddNameToTemplate(tpl, child, Name(value = "A-child"))
    return <- tpl
}

def private Heap(var tpl : Ecs::EcsTemplate) : Ecs::EcsTemplate? {
    return new Ecs::EcsTemplate(nodes <- tpl.nodes, relations <- tpl.relations)
}

//! Prefab B: root "B" with a child that instances A and overrides its tag.
def BuildB() : Ecs::EcsTemplate {
    var tpl <- Ecs::EcsTemplate()
    let root = Ecs::AddTemplateNode(tpl)
    AddNameToTemplate(tpl, root, Name(value = "B"))
    let inst = Ecs::AddTemplateNode(tpl, root)
    unsafe {
        (*tpl.nodes[inst]).prefab = PREFAB_A
    }
    AddNameToTemplate(tpl, inst, Name(value = "B-override"))
    return <- tpl
}

def private Provide(id : uint64; depth : int) : Ecs::EcsTemplate? {
    if (depth > 16) {
        return null
    }
    if (id == PREFAB_A) {
        var a <- BuildA()
        return Heap(a)
    }
    if (id == PREFAB_B) {
        var b <- BuildB()
        return Heap(b)
    }
    return null
}

[init]
def instance_hooks() {
    Ecs::RegisterPrefabInstanceSupport(
        @(eid : EntityId) : uint64 {
            if (!EcsHas(eid, type<Instance>)) {
                return 0ul
            }
            return EcsGet(eid, type<Instance>).id
        },
        @(eid : EntityId; id : uint64) : void {
            EcsSet(eid, Instance(id = id))
        },
        @(id : uint64; depth : int) : Ecs::EcsTemplate? {
            return Provide(id, depth)
        })
}

[export]
def main() : int {
    // One scene node that instances A and overrides its root tag.
    var scene : Ecs::EcsTemplate
    let root = Ecs::AddTemplateNode(scene)
    unsafe {
        (*scene.nodes[root]).prefab = PREFAB_A
    }
    AddNameToTemplate(scene, root, Name(value = "scene-override"))

    var ids <- Ecs::SpawnTemplate(scene)
    Check(length(ids) == 2, "the instance expands into the prefab's two nodes")
    if (length(ids) == 2) {
        Check(EcsGet(ids[0], type<Name>).value == "scene-override", "the node overrides the prefab root")
        Check(EcsGet(ids[1], type<Name>).value == "A-child", "the prefab child is spawned")
        Check(ParentOf(ids[1]) == ids[0], "the prefab child keeps its parent")
        Check(EcsGet(ids[0], type<Instance>).id == PREFAB_A, "the root remembers the prefab id")
    }

    // The saved root carries the reference and the override, not the expanded child.
    let text = EcsIO::WriteTemplate(ids[0], EcsIO::EcsTemplateKind.Prefab, "capture")
    Check(find(text, "prefab: u64 = 11") >= 0, "the reference is written")
    Check(find(text, "scene-override") >= 0, "the override is written")
    Check(find(text, "A-child") < 0, "the expanded subtree is not written")

    var again <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the captured text reads back")
    var againIds <- Ecs::SpawnTemplate(again)
    Check(length(againIds) == 2, "the reference respawns the expanded prefab")
    if (length(againIds) == 2) {
        Check(EcsGet(againIds[0], type<Name>).value == "scene-override", "the override survives the round-trip")
        Check(EcsGet(againIds[1], type<Name>).value == "A-child", "the prefab child survives the round-trip")
    }

    // A prefab that instances another prefab: expansion is recursive.
    var sceneB : Ecs::EcsTemplate
    let b = Ecs::AddTemplateNode(sceneB)
    unsafe {
        (*sceneB.nodes[b]).prefab = PREFAB_B
    }
    var nested <- Ecs::SpawnTemplate(sceneB)
    Check(length(nested) == 3, "nesting expands B, A and A's child")
    if (length(nested) == 3) {
        Check(EcsGet(nested[0], type<Name>).value == "B", "B's root is the instance root")
        Check(EcsGet(nested[1], type<Name>).value == "B-override", "B overrides A's root")
        Check(EcsGet(nested[2], type<Name>).value == "A-child", "A's child is expanded under the nested instance")
        Check(ParentOf(nested[1]) == nested[0], "the nested instance hangs from B's root")
    }

    // An unknown prefab leaves a placeholder that still carries the reference.
    var unknown : Ecs::EcsTemplate
    let u = Ecs::AddTemplateNode(unknown)
    unsafe {
        (*unknown.nodes[u]).prefab = 999ul
    }
    var unknownIds <- Ecs::SpawnTemplate(unknown)
    Check(length(unknownIds) == 1, "an unknown prefab still creates its node")
    if (length(unknownIds) == 1) {
        Check(EcsGet(unknownIds[0], type<Instance>).id == 999ul, "the placeholder keeps the reference")
        let unknownText = EcsIO::WriteTemplate(unknownIds[0], EcsIO::EcsTemplateKind.Scene, "")
        Check(find(unknownText, "prefab: u64 = 999") >= 0, "the reference is saved even when the prefab is missing")
    }

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
