options gen2
options relaxed_assign = false

//! Scene compilation: text becomes a spawn plan, and the plan applies without a per-node
//! parse. Covers a parent stored *after* its child (a scene names a parent by node index), the
//! composed world transform, an empty scene and a rejected self-parent.

require math
require strings
require tryengine/Content
require tryengine/Ecs
require tryengine/EcsIO
require tryengine/EcsMacros
require tryengine/Scene
require tryengine/TransformSystem
require tryengine/Types

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def TransformBlock(pos : float3) : string {
    var text = "\{\n"
    text += "\t\t\t\ttype: string = \"Transform\"\n"
    text += "\t\t\t\tvalue: Transform = \{\n"
    text += "\t\t\t\t\tposition: f32x3 = [{pos.x} {pos.y} {pos.z}]\n"
    text += "\t\t\t\t\trotation: f32x4 = [0 0 0 1]\n"
    text += "\t\t\t\t\tscale: f32x3 = [1 1 1]\n"
    text += "\t\t\t\t\}\n"
    text += "\t\t\t\}"
    return text
}

//! A child stored before its parent: node 0 names node 1, so the hierarchy can only be built
//! after every node exists.
def BuildText() : string {
    var text = "version: u32 = 1\n"
    text += "kind: string = \"scene\"\n"
    text += "nodes: Node[] = [\n"
    text += "\t\{\n\t\tparent: i32 = 1\n\t\tcomponents: Component[] = [\n\t\t\t"
    text += TransformBlock(float3(0.0f, 0.0f, 5.0f))
    text += "\n\t\t]\n\t\tscripts: Script[] = []\n\t\},\n"
    text += "\t\{\n\t\tparent: i32 = -1\n\t\tcomponents: Component[] = [\n\t\t\t"
    text += TransformBlock(float3(10.0f, 0.0f, 0.0f))
    text += "\n\t\t]\n\t\tscripts: Script[] = []\n\t\},\n"
    text += "\t\{\n\t\tparent: i32 = -1\n\t\tcomponents: Component[] = [\n\t\t\t"
    text += TransformBlock(float3(0.0f, 3.0f, 0.0f))
    text += "\n\t\t]\n\t\tscripts: Script[] = []\n\t\}\n"
    text += "]\nrelations: Relation[] = []\n"
    return text
}

[export]
def main() : int {
    var text = BuildText()
    var deps : Content::Dependencies
    var compiled <- Scene::CompileScene("content/compile.scene", text, deps)
    Check(compiled != null, "the scene compiles")
    if (compiled == null) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    Check(length(compiled.nodes) == 3, "the plan keeps three nodes")

    var ids <- Ecs::SpawnTemplate(unsafe(*compiled))
    Check(length(ids) == 3, "the plan spawns three nodes")
    if (length(ids) == 3) {
        Check(ParentOf(ids[0]) == ids[1], "a parent stored after its child still links")
        Check(ParentOf(ids[1]) == ECS_NULL_ENTITY, "the second node is a root")
        UpdateWorldTransforms()
        let child_world = EcsGet(ids[0], type<WorldTransform>).position
        Check(abs(child_world.x - 10.0f) < 1e-4f && abs(child_world.z - 5.0f) < 1e-4f,
              "the child world is composed from the parent stored later")
    }

    // An empty scene is a valid document.
    var empty_text = "version: u32 = 1\nkind: string = \"scene\"\nnodes: Node[] = []\nrelations: Relation[] = []\n"
    var empty_deps : Content::Dependencies
    var empty <- Scene::CompileScene("content/empty.scene", empty_text, empty_deps)
    Check(empty != null, "an empty scene compiles")
    if (empty != null) {
        Check(length(empty.nodes) == 0, "an empty scene has no nodes")
    }

    // A node that names itself as a parent is rejected by the reader, not by a hang.
    var bad_text = replace(BuildText(), "parent: i32 = 1", "parent: i32 = 0")
    var bad_deps : Content::Dependencies
    var bad <- Scene::CompileScene("content/bad.scene", bad_text, bad_deps)
    Check(bad == null, "a self-parent is rejected")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
