options gen2
options relaxed_assign = false

//! Child overrides of a prefab instance: a component added to, changed on, or removed from a
//! node inside the instance is captured by path and applied again when the scene respawns.
//! The prefab template is provided by this test, so the Ecs/EcsIO layers are covered without
//! content files or the prefab cache.

require strings
require daslib/strings_boost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

[Component]
struct Mark {
    n : int = 0
}

[Component(hidden, transient)]
struct ProbeInstance {
    prefab : uint64 = 0ul
}

[Script]
struct ChildTag {
    text : string = ""
    count : int = 0
}

var g_failures : int
//! Real asset ids exceed signed 32-bit; the marker codec must not round-trip them through int.
let PREFAB_A = 8283207964119141687ul
let PREFAB_B = 4112457518856717233ul

//! Node path is stored as one string: `<prefab>|<index>/<index>...`.
var g_marks : table<uint64; string>

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private EncodeMark(prefab : uint64; path : array<int>) : string {
    return build_string() $(var w) {
        w |> write("{prefab:d}|")
        for (i in range(length(path))) {
            if (i > 0) w |> write("/")
            w |> write("{path[i]}")
        }
    }
}

def private BuildA() : Ecs::EcsTemplate {
    var tpl <- Ecs::EcsTemplate()
    let root = Ecs::AddTemplateNode(tpl)
    AddNameToTemplate(tpl, root, Name(value = "A"))
    let child = Ecs::AddTemplateNode(tpl, root)
    AddNameToTemplate(tpl, child, Name(value = "A-child"))
    let other = Ecs::AddTemplateNode(tpl, root)
    AddNameToTemplate(tpl, other, Name(value = "A-other"))
    return <- tpl
}

//! Prefab B: a root with a nested instance of A, so paths cross two documents.
def private BuildB() : Ecs::EcsTemplate {
    var tpl <- Ecs::EcsTemplate()
    let root = Ecs::AddTemplateNode(tpl)
    AddNameToTemplate(tpl, root, Name(value = "B"))
    let nested = Ecs::AddTemplateNode(tpl, root)
    unsafe {
        (*tpl.nodes[nested]).prefab = PREFAB_A
    }
    AddNameToTemplate(tpl, nested, Name(value = "B-A"))
    return <- tpl
}

def private Heap(var tpl : Ecs::EcsTemplate) : Ecs::EcsTemplate? {
    return new Ecs::EcsTemplate(nodes <- tpl.nodes, relations <- tpl.relations)
}

def private Provide(id : uint64; depth : int) : Ecs::EcsTemplate? {
    if (depth > 16) return null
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

def private LookupNode(eid : EntityId; var out : Ecs::PrefabNodeInfo) : bool {
    let raw = uint64(*eid)
    if (!key_exists(g_marks, raw)) return false
    let text = g_marks[raw]
    let bar = find(text, "|")
    if (bar < 0) return false
    out.prefab = to_uint64(slice(text, 0, bar))
    for (part in split(slice(text, bar + 1, length(text)), "/")) {
        if (empty(part)) continue
        out.path |> push(int(part))
    }
    return true
}

[init]
def test_hooks() {
    Ecs::RegisterPrefabInstanceSupport(
        @(eid : EntityId) : uint64 {
            if (!EcsHas(eid, type<ProbeInstance>)) {
                return 0ul
            }
            return EcsGet(eid, type<ProbeInstance>).prefab
        },
        @(eid : EntityId; id : uint64) : void {
            EcsSet(eid, ProbeInstance(prefab = id))
        },
        @(id : uint64; depth : int) : Ecs::EcsTemplate? {
            return Provide(id, depth)
        })
    Ecs::RegisterPrefabNodeSupport(
        @(eid : EntityId; prefab : uint64; path : array<int>) : void {
            g_marks[uint64(*eid)] = EncodeMark(prefab, path)
        },
        @(eid : EntityId; var out : Ecs::PrefabNodeInfo) : bool {
            return LookupNode(eid, out)
        })
}

def private Spawned() : array<EntityId> {
    var scene : Ecs::EcsTemplate
    let inst = Ecs::AddTemplateNode(scene)
    unsafe {
        (*scene.nodes[inst]).prefab = PREFAB_A
    }
    AddNameToTemplate(scene, inst, Name(value = "scene-root"))
    return <- Ecs::SpawnTemplate(scene)
}

def private SpawnB() : array<EntityId> {
    var scene : Ecs::EcsTemplate
    let inst = Ecs::AddTemplateNode(scene)
    unsafe {
        (*scene.nodes[inst]).prefab = PREFAB_B
    }
    return <- Ecs::SpawnTemplate(scene)
}

def private SpawnUnderSceneRoot() : array<EntityId> {
    var scene : Ecs::EcsTemplate
    let root = Ecs::AddTemplateNode(scene)
    AddNameToTemplate(scene, root, Name(value = "scene-root"))
    let inst = Ecs::AddTemplateNode(scene, root)
    unsafe {
        (*scene.nodes[inst]).prefab = PREFAB_A
    }
    return <- Ecs::SpawnTemplate(scene)
}

[export]
def main() : int {
    // The instance expands A's root and two children; the live child is edited on top of it.
    var ids <- Spawned()
    Check(length(ids) == 3, "the instance expands to the prefab nodes")
    if (length(ids) != 3) {
        // A component removed from the instance root itself uses the same removal list on the
    // instance node.
    var rootIds <- Spawned()
    if (length(rootIds) == 3) {
        EcsRemove(rootIds[0], type<Name>)
        Ecs::commit()
        let rootText = EcsIO::WriteTemplate(rootIds[0], EcsIO::EcsTemplateKind.Scene, "scene")
        Check(find(rootText, "removed_components: string[]") >= 0, "a root removal is listed")
        var rootAgain <- EcsIO::ReadTemplate(rootText)
        Check(empty(EcsIO::TakeReadError()), "the root removal reads")
        var rootAgainIds <- Ecs::SpawnTemplate(rootAgain)
        if (length(rootAgainIds) == 3) {
            Check(!EcsHas(rootAgainIds[0], type<Name>), "the root removal is applied")
        }
    }

    // A prefab under a plain scene node: the marker path must stay relative to the prefab
    // document, not be prefixed by the scene node's path.
    var underIds <- SpawnUnderSceneRoot()
    Check(length(underIds) == 4, "a prefab under a scene node expands")
    if (length(underIds) == 4) {
        Check(ParentOf(underIds[1]) == underIds[0], "the prefab root hangs from the scene node")
        EcsSet(underIds[2], Mark(n = 9))
        let underText = EcsIO::WriteTemplate(underIds[0], EcsIO::EcsTemplateKind.Scene, "scene")
        Check(find(underText, "overrides: Override[]") >= 0, "a child override under a scene node is saved")
        var underAgain <- EcsIO::ReadTemplate(underText)
        Check(empty(EcsIO::TakeReadError()), "the scene-child override reads")
        var underAgainIds <- Ecs::SpawnTemplate(underAgain)
        if (length(underAgainIds) == 4) {
            Check(EcsHas(underAgainIds[2], type<Mark>) && EcsGet(underAgainIds[2], type<Mark>).n == 9,
                  "the scene-child override is applied")
        }
    }

    // Nested prefab: an edit inside A, addressed through B's document.
    var nestedIds <- SpawnB()
    Check(length(nestedIds) == 4, "the nested prefab expands")
    if (length(nestedIds) == 4) {
        EcsSet(nestedIds[2], Mark(n = 3))
        let nestedText = EcsIO::WriteTemplate(nestedIds[0], EcsIO::EcsTemplateKind.Scene, "scene")
        Check(find(nestedText, "overrides: Override[]") >= 0, "a nested child override is saved")
        var nestedAgain <- EcsIO::ReadTemplate(nestedText)
        Check(empty(EcsIO::TakeReadError()), "the nested override reads")
        var nestedAgainIds <- Ecs::SpawnTemplate(nestedAgain)
        if (length(nestedAgainIds) == 4) {
            Check(EcsHas(nestedAgainIds[2], type<Mark>) && EcsGet(nestedAgainIds[2], type<Mark>).n == 3,
                  "the nested override is applied")
        }
    }

    print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    let child = ids[1]
    let other = ids[2]
    var info <- Ecs::PrefabNodeInfo()
    Check(LookupNode(child, info), "the child carries a prefab path marker")
    Check(EcsGet(child, type<Name>).value == "A-child", "the child starts from the prefab")
    EcsSet(child, Mark(n = 7))
    EcsSet(child, Name(value = "child-override"))
    AttachChildTag(child)
    var childTag = MakeRef(child, type<ChildTag>)
    childTag.text := "deck"
    childTag.count := 5

    let text = EcsIO::WriteTemplate(ids[0], EcsIO::EcsTemplateKind.Scene, "scene")
    Check(find(text, "overrides: Override[]") >= 0, "the saved scene writes an override list")
    Check(find(text, "Mark =") >= 0, "the added component is saved as an override")
    Check(find(text, "child-override") >= 0, "the changed value is saved as an override")
    Check(find(text, "A-other") < 0, "an unchanged prefab child is not duplicated")

    var again <- EcsIO::ReadTemplate(text)
    Check(empty(EcsIO::TakeReadError()), "the saved scene reads")
    var againIds <- Ecs::SpawnTemplate(again)
    Check(length(againIds) == 3, "the saved scene spawns the same expansion")
    if (length(againIds) == 3) {
        Check(EcsGet(againIds[1], type<Name>).value == "child-override", "the child value survives the round-trip")
        Check(EcsHas(againIds[1], type<Mark>) && EcsGet(againIds[1], type<Mark>).n == 7,
              "the added component survives the round-trip")
        Check(HasScript(againIds[1], Ecs::ecs_hash(type<ChildTag>)),
              "the added script survives the round-trip")
        var againTag = MakeRef(againIds[1], type<ChildTag>)
        Check(againTag.text == "deck" && againTag.count == 5, "the script fields survive the round-trip")
        Check(EcsGet(againIds[2], type<Name>).value == "A-other", "an untouched sibling keeps the prefab value")
    }

    // A component removed from a prefab child must be recorded as a removal; otherwise the
    // prefab expansion would add it back on the next spawn.
    EcsRemove(other, type<Name>)
    Ecs::commit()
    let removedText = EcsIO::WriteTemplate(ids[0], EcsIO::EcsTemplateKind.Scene, "scene")
    Check(find(removedText, "removed_components: string[]") >= 0, "the removed component is listed")
    Check(find(removedText, "Name") >= 0, "the removal names the component")
    var removedAgain <- EcsIO::ReadTemplate(removedText)
    Check(empty(EcsIO::TakeReadError()), "the removal scene reads")
    var removedIds <- Ecs::SpawnTemplate(removedAgain)
    if (length(removedIds) == 3) {
        Check(!EcsHas(removedIds[2], type<Name>), "the removal is applied on spawn")
    }

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
