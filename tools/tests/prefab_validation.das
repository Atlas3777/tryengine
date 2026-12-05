options gen2
options relaxed_assign = false

//! Template format validation. A scene and a prefab share one typed format; the reader either
//! produces a spawn plan or records one error. Nothing here panics: a malformed file must not
//! kill the editor.

require strings
require tryengine/Ecs
require tryengine/EcsIO
require tryengine/EcsMacros
require tryengine/TransformSystem
require tryengine/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! A two-node plan in the typed format, produced by the writer, so the reader is tested
//! against the real output rather than a hand-written copy.
def BaseText() : string {
    let root = Spawn()
    EcsSet(root, Tag(value = "root"))
    ApplyEntityTransform(root, float3(1.0f, 2.0f, 3.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    let child = Spawn()
    EcsSet(child, Tag(value = "child"))
    ApplyEntityTransform(child, float3(0.0f, 0.0f, 5.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    AddChild(root, child)
    return EcsIO::WriteTemplate(root, EcsIO::EcsTemplateKind.Prefab, "validation")
}

def Rejected(text : string; what : string) {
    var tpl <- EcsIO::ReadTemplate(text)
    let error = EcsIO::TakeReadError()
    Check(!empty(error), "{what}: the reader rejects it")
    if (empty(error)) {
        print("  (accepted) {what}\n")
    }
}

[export]
def main() : int {
    let base = BaseText()

    var tpl <- EcsIO::ReadTemplate(base)
    Check(empty(EcsIO::TakeReadError()), "the valid plan reads")
    Check(length(tpl.nodes) == 2, "the valid plan keeps both nodes")
    var ids <- Ecs::SpawnTemplate(tpl)
    Check(length(ids) == 2, "the valid plan spawns both nodes")
    if (length(ids) == 2) {
        Check(ParentOf(ids[1]) == ids[0], "the valid plan links the child to the root")
        Check(EcsGet(ids[0], type<Tag>).value == "root", "the root keeps its tag")
    }

    Rejected(replace(base, "type: string = \"Tag\"", "type: string = \"NoSuchComponent\""),
             "an unknown component")
    Rejected(replace(base, "type: string = \"Transform\"", "type: string = \"NoSuchComponent\""),
             "an unknown component inside a value")
    Rejected(replace(base, "parent: i32 = 0\n", "parent: i32 = 1\n"), "a self parent")
    Rejected(replace(base, "parent: i32 = 0\n", "parent: i32 = 99\n"), "a parent out of range")
    Rejected(replace(base, "parent: i32 = 0\n", "parent: i32 = -2\n"), "a negative parent")
    Rejected(replace(base, "nodes: Node[] =", "points: Node[] ="), "a missing node list")
    Rejected(replace(base, "relations: Relation[] = []",
                     "relations: Relation[] = [\n  \{\n    source: i32 = 0\n    rel: string = \"NoSuchRelationship\"\n    target: NodeRef = \{ node: i32 = 1 \}\n  \}\n]"),
             "an unknown relationship")
    Rejected(replace(base, "relations: Relation[] = []",
                     "relations: Relation[] = [\n  \{\n    source: i32 = 0\n    rel: string = \"ChildOf\"\n    target: NodeRef = \{ node: i32 = 1 \}\n  \}\n]"),
             "ChildOf in the relation tail")
    Rejected(replace(base, "relations: Relation[] = []",
                     "relations: Relation[] = [\n  \{\n    source: i32 = 9\n    rel: string = \"IsA\"\n    target: NodeRef = \{ node: i32 = 1 \}\n  \}\n]"),
             "a relation source out of range")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
