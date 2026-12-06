options gen2
options relaxed_assign = false

//! The scene's directional light. The component round-trips through scene text, and the render
//! export normalises the authored direction and reports it to C++ through the GPU block.

require math
require tryengine/content/Content
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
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

def BuildText() : string {
    // The authored direction is deliberately not unit length and points up and forward; the
    // export is what normalises it.
    var light = "DirectionalLight = \{\n"
    light += "\t\t\t\tdirection: f32x3 = [3 4 0]\n"
    light += "\t\t\t\tcolor: f32x3 = [1 0.5 0.25]\n"
    light += "\t\t\t\tintensity: f32 = 2.5\n"
    light += "\t\t\t\tcast_shadows: bool = true\n"
    light += "\t\t\t\}"
    var transform = "Transform = \{\n"
    transform += "\t\t\t\tposition: f32x3 = [0 0 5]\n"
    transform += "\t\t\t\trotation: f32x4 = [0 0 0 1]\n"
    transform += "\t\t\t\tscale: f32x3 = [1 1 1]\n"
    transform += "\t\t\t\}"

    var text = "version: u32 = 2\n"
    text += "kind: string = \"scene\"\n"
    text += "nodes: Node[] = [\n"
    text += NodeText(light + "\n\t\t\t" + transform)
    text += "]\nrelations: Relation[] = []\n"
    return text
}

[export]
def main() : int {
    var deps : Content::Dependencies
    var compiled <- Scene::CompileScene(1ul, BuildText(), deps)
    Check(compiled != null, "a scene with a directional light compiles")
    if (compiled == null) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    Check(length(compiled.nodes) == 1, "the scene keeps its one node")

    var ids <- Ecs::SpawnTemplate(unsafe(*compiled))
    Check(length(ids) == 1, "the node spawns")
    UpdateWorldTransforms()

    var maybe_light <- get_directional_light()
    Check(maybe_light != null, "the render export returns a block")
    if (maybe_light != null) {
        let light = unsafe(maybe_light)
        Check(abs(light.direction.w - 1.0f) < 1e-4f, "the block reports that the scene has a sun")
        let dir = float3(light.direction.x, light.direction.y, light.direction.z)
        Check(abs(length(dir) - 1.0f) < 1e-4f, "the authored direction is normalised")
        Check(abs(dir.x - 0.6f) < 1e-4f && abs(dir.y - 0.8f) < 1e-4f && abs(dir.z) < 1e-4f,
              "the normalised direction keeps the authored heading")
        Check(abs(light.color_intensity.x - 1.0f) < 1e-4f && abs(light.color_intensity.y - 0.5f) < 1e-4f &&
                  abs(light.color_intensity.z - 0.25f) < 1e-4f,
              "the colour reaches the block")
        Check(abs(light.color_intensity.w - 2.5f) < 1e-4f, "the intensity reaches the block")
        Check(abs(light.params.x - 1.0f) < 1e-4f, "cast_shadows reaches the block")
    }

    // The authored vector is local: rotating the node turns the light, so the gizmo on a Sun
    // entity changes the angle of incidence instead of doing nothing.
    var transform = EcsGet(ids[0], type<Transform>)
    transform.rotation = float4(0.0f, 0.0f, 0.70710678f, 0.70710678f)  // +90 deg about Z
    EcsSet(ids[0], transform)
    UpdateWorldTransforms()

    var rotated_maybe <- get_directional_light()
    Check(rotated_maybe != null, "the export still returns after a rotation")
    if (rotated_maybe != null) {
        let light = unsafe(rotated_maybe)
        let before = float3(0.6f, 0.8f, 0.0f)
        let after = float3(light.direction.x, light.direction.y, light.direction.z)
        Check(abs(length(after) - 1.0f) < 1e-4f, "the rotated direction stays unit length")
        Check(abs(dot(before, after)) < 1e-3f, "a 90-degree node rotation turns the sun by 90 degrees")
    }

    if (g_failures != 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("directional light: all checks passed\n")
    return 0
}
