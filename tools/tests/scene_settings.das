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

def BuildText(with_settings : bool; exposure : float; ssao : bool; radius : float; intensity : float;
              csm : bool; shadow_distance : float; bloom : bool; bloom_intensity : float;
              bloom_threshold : float) : string {
    var body = "Transform = \{\n"
    body += "\t\t\t\tposition: f32x3 = [0 0 0]\n"
    body += "\t\t\t\trotation: f32x4 = [0 0 0 1]\n"
    body += "\t\t\t\tscale: f32x3 = [1 1 1]\n"
    body += "\t\t\t\}"
    if (with_settings) {
        body += "\n\t\t\tSceneSettings = \{\n"
        body += "\t\t\t\texposure: f32 = {exposure}\n"
        body += "\t\t\t\tssao: bool = {ssao ? "true" : "false"}\n"
        body += "\t\t\t\tssao_radius: f32 = {radius}\n"
        body += "\t\t\t\tssao_intensity: f32 = {intensity}\n"
        body += "\t\t\t\tcsm: bool = {csm ? "true" : "false"}\n"
        body += "\t\t\t\tshadow_distance: f32 = {shadow_distance}\n"
        body += "\t\t\t\tbloom: bool = {bloom ? "true" : "false"}\n"
        body += "\t\t\t\tbloom_intensity: f32 = {bloom_intensity}\n"
        body += "\t\t\t\tbloom_threshold: f32 = {bloom_threshold}\n"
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
    let plain <- Scene::CompileScene(1ul, BuildText(false, 1.0f, true, 0.75f, 1.0f, true, 80.0f, true, 0.10f, 1.2f), empty_deps)
    Check(plain != null, "a scene without settings compiles")
    if (plain != null) {
        let plain_ids <- Ecs::SpawnTemplate(*plain)
        Check(length(plain_ids) == 1, "the node spawns")

        let default_look <- GetSceneSettings()
        Check(default_look != null, "the export still returns a block")
        if (default_look != null) {
            Check(abs(default_look.exposure - 1.0f) < 1e-5f, "a scene without the component renders at exposure 1")
            Check(default_look.ssao != 0, "a scene without the component keeps SSAO on")
            Check(abs(default_look.ssao_radius - 0.75f) < 1e-5f, "a scene without the component keeps the SSAO radius")
            Check(abs(default_look.ssao_intensity - 1.0f) < 1e-5f, "a scene without the component keeps SSAO intensity")
            Check(default_look.csm == 0, "a scene without the component uses the ray-query shadow path")
            Check(abs(default_look.shadow_distance - 80.0f) < 1e-5f, "a scene without the component keeps the shadow reach")
            Check(default_look.bloom != 0, "a scene without the component keeps bloom on")
            Check(abs(default_look.bloom_intensity - 0.10f) < 1e-5f, "a scene without the component keeps the glow strength")
            Check(abs(default_look.bloom_threshold - 1.2f) < 1e-5f, "a scene without the component keeps the bright pass")
        }
    }

    var authored_deps : Content::Dependencies
    let authored <- Scene::CompileScene(2ul, BuildText(true, 0.35f, false, 0.5f, 0.8f, false, 35.0f, false, 0.25f, 2.0f), authored_deps)
    Check(authored != null, "a scene with the component compiles")
    if (authored != null) {
        let ids <- Ecs::SpawnTemplate(*authored)
        Check(length(ids) == 1, "the node with settings spawns")

        let maybe_look <- GetSceneSettings()
        Check(maybe_look != null, "the authored look reaches C++")
        if (maybe_look != null) {
            Check(abs(maybe_look.exposure - 0.35f) < 1e-5f, "the authored exposure reaches the block")
            Check(maybe_look.ssao == 0, "an authored SSAO off reaches the block")
            Check(abs(maybe_look.ssao_radius - 0.5f) < 1e-5f, "an authored SSAO radius reaches the block")
            Check(abs(maybe_look.ssao_intensity - 0.8f) < 1e-5f, "an authored SSAO intensity reaches the block")
            Check(maybe_look.csm == 0, "an authored cascaded-shadow off reaches the block")
            Check(abs(maybe_look.shadow_distance - 35.0f) < 1e-5f, "an authored shadow reach reaches the block")
            Check(maybe_look.bloom == 0, "an authored bloom off reaches the block")
            Check(abs(maybe_look.bloom_intensity - 0.25f) < 1e-5f, "an authored glow strength reaches the block")
            Check(abs(maybe_look.bloom_threshold - 2.0f) < 1e-5f, "an authored bright pass reaches the block")
        }

        // The panel edits the same component, so the next read has to see the new value
        // without reloading the scene.
        var look = EcsGet(ids[0], type<SceneSettings>)
        look.exposure = 2.5f
        look.ssao = true
        look.ssao_radius = 1.25f
        look.ssao_intensity = 0.6f
        look.csm = true
        look.shadow_distance = 120.0f
        look.bloom = true
        look.bloom_intensity = 0.4f
        look.bloom_threshold = 0.7f
        EcsSet(ids[0], look)

        let edited <- GetSceneSettings()
        Check(edited != null, "the export keeps returning after an edit")
        if (edited != null) {
            Check(abs(edited.exposure - 2.5f) < 1e-5f, "an edited exposure is read back the same frame")
            Check(edited.ssao != 0, "an edited SSAO switch is read back the same frame")
            Check(abs(edited.ssao_radius - 1.25f) < 1e-5f, "an edited SSAO radius is read back the same frame")
            Check(abs(edited.ssao_intensity - 0.6f) < 1e-5f, "an edited SSAO intensity is read back the same frame")
            Check(edited.csm != 0, "an edited cascaded-shadow switch is read back the same frame")
            Check(abs(edited.shadow_distance - 120.0f) < 1e-5f, "an edited shadow reach is read back the same frame")
            Check(edited.bloom != 0, "an edited bloom switch is read back the same frame")
            Check(abs(edited.bloom_intensity - 0.4f) < 1e-5f, "an edited glow strength is read back the same frame")
            Check(abs(edited.bloom_threshold - 0.7f) < 1e-5f, "an edited bright pass is read back the same frame")
        }
    }

    if (g_failures != 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("scene settings: all checks passed\n")
    return 0
}
