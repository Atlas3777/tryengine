options gen2
options relaxed_assign = false

//! The scene's look. The component lives on an entity, the render export hands it to C++ as a
//! GPU block, and a scene without the component keeps the neutral exposure of 1. The export is
//! what the editor viewport and the game both read, so a value that does not arrive here is a
//! slider that does nothing.

require math
require tryengine/content/Content
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryengine/render/Render
require tryengine/world/Scene

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def NodeText(body : string) : string {
    var text = "\t\{\n"
    text += "\t\tcomponents: Component[] = [\n\t\t\t"
    text += body
    text += "\n\t\t]\n\t\}\n"
    return text
}

def BuildText(with_settings : bool; exposure : float) : string {
    var body = "Transform = \{\n"
    body += "\t\t\t\tposition: f32x3 = [0 0 0]\n"
    body += "\t\t\t\trotation: f32x4 = [0 0 0 1]\n"
    body += "\t\t\t\tscale: f32x3 = [1 1 1]\n"
    body += "\t\t\t\}"
    if (with_settings) {
        body += "\n\t\t\tSceneSettings = \{\n"
        body += "\t\t\t\texposure: f32 = {exposure}\n"
        body += "\t\t\t\}"
    }

    var text = "version: u32 = 2\n"
    text += "kind: string = \"scene\"\n"
    text += "nodes: Node[] = [\n"
    text += NodeText(body)
    text += "]\nrelations: Relation[] = []\n"
    return text
}

[export]
def main() : int {
    // Without the component the scene renders at the neutral exposure: an old scene must not
    // go dark just because the engine grew a tonemap.
    var empty_deps : Content::Dependencies
    let plain <- Scene::CompileScene(1ul, BuildText(false, 1.0f), empty_deps)
    Check(plain != null, "a scene without settings compiles")
    if (plain != null) {
        let plain_ids <- Ecs::SpawnTemplate(*plain)
        Check(length(plain_ids) == 1, "the node spawns")

        let default_look <- GetSceneSettings()
        Check(default_look != null, "the export still returns a block")
        if (default_look != null) {
            Check(abs(default_look.exposure - 1.0f) < 1e-5f, "a scene without the component renders at exposure 1")
        }
    }

    var authored_deps : Content::Dependencies
    let authored <- Scene::CompileScene(2ul, BuildText(true, 0.35f), authored_deps)
    Check(authored != null, "a scene with the component compiles")
    if (authored != null) {
        let ids <- Ecs::SpawnTemplate(*authored)
        Check(length(ids) == 1, "the node with settings spawns")

        let maybe_look <- GetSceneSettings()
        Check(maybe_look != null, "the authored look reaches C++")
        if (maybe_look != null) {
            Check(abs(maybe_look.exposure - 0.35f) < 1e-5f, "the authored exposure reaches the block")
        }

        // The panel edits the same component, so the next read has to see the new value
        // without reloading the scene.
        var look = EcsGet(ids[0], type<SceneSettings>)
        look.exposure = 2.5f
        EcsSet(ids[0], look)

        let edited <- GetSceneSettings()
        Check(edited != null, "the export keeps returning after an edit")
        if (edited != null) {
            Check(abs(edited.exposure - 2.5f) < 1e-5f, "an edited exposure is read back the same frame")
        }
    }

    if (g_failures != 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("scene settings: all checks passed\n")
    return 0
}
