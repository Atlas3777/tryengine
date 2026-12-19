options gen2
options relaxed_assign = false

//! Scenes and prefabs report the animation artifact named by `Skeleton.clips` as a dependency,
//! so the Loader can wait for it with meshes and materials before it applies the document.

require tryengine/animation/Anim
require tryengine/content/Content
require tryengine/ecs/Types
require tryengine/world/Prefab
require tryengine/world/Scene

var g_failures : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Has(values : array<uint64>; id : uint64) : bool {
    for (value in values) {
        if (value == id) {
            return true
        }
    }
    return false
}

def private BuildText(kind : string) : string {
    var text = "version: u32 = 2\n"
    text += "kind: string = \"{kind}\"\n"
    text += "nodes: Node[] = [\n"
    text += "\t\{\n"
    text += "\t\tcomponents: Component[] = [\n"
    text += "\t\t\tSkeleton = \{\n"
    text += "\t\t\t\tjoint_count: u32 = 1\n"
    text += "\t\t\t\tclips: u64 = 4242\n"
    text += "\t\t\t\tclip_count: u32 = 1\n"
    text += "\t\t\t\}\n"
    text += "\t\t]\n"
    text += "\t\}\n"
    text += "]\n"
    text += "relations: Relation[] = []\n"
    return text
}

[export]
def main() : int {
    var scene_text = BuildText("scene")
    var scene_deps : Content::Dependencies
    var scene <- Scene::CompileScene(1ul, scene_text, scene_deps)
    Check(scene != null, "a scene with a skeleton compiles")
    Check(Has(scene_deps.clips, 4242ul), "a scene reports the clip artifact of Skeleton")

    var prefab_text = BuildText("prefab")
    var prefab_deps : Content::Dependencies
    var prefab <- Prefab::CompilePrefab(2ul, prefab_text, prefab_deps)
    Check(prefab != null, "a prefab with a skeleton compiles")
    Check(Has(prefab_deps.clips, 4242ul), "a prefab reports the clip artifact of Skeleton")

    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("CLIP DEPENDENCIES OK\n")
    return 0
}
