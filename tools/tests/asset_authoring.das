options gen2
options relaxed_assign = false

//! Asset creation helpers: name -> path rules and the authored scene/prefab templates. The
//! native create path (uid sidecar, tree node, heightmap import) needs the editor context and
//! is covered by the editor itself; the template text must parse through the same EcsIO
//! reader the game uses.

require tryeditor/core/AssetAuthoring
require tryengine/ecs/EcsIO
require tryengine/ecs/Types
require strings
require daslib/strings_boost

var g_failures = 0

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

[export]
def main() : int {
    Check(AssetAuthoring::CleanAssetName(" level.scene ", AssetKind.Scene) == "level",
          "a name is trimmed and loses the kind extension")
    Check(empty(AssetAuthoring::AssetNameProblem("level")), "a plain name is accepted")
    Check(!empty(AssetAuthoring::AssetNameProblem("")), "an empty name is rejected")
    Check(!empty(AssetAuthoring::AssetNameProblem("a/b")), "a separator in a name is rejected")
    Check(AssetAuthoring::NewAssetPath(AssetKind.Prefab, "game/content", "door") == "game/content/door.prefab",
          "the prefab path carries its extension")
    Check(AssetAuthoring::AssetKindRoot(AssetKind.Heightmap) == "game/assets/heightmaps",
          "height maps default to their own folder")

    let scene = AssetAuthoring::SceneTemplateText("probe")
    var scene_tpl <- EcsIO::ReadTemplate(scene)
    let scene_error = EcsIO::TakeReadError()
    Check(empty(scene_error), "the default scene template parses: {scene_error}")
    Check(length(scene_tpl.nodes) == 3, "the default scene has a camera, a sun and a sky")
    Check(contains(scene, "Game Camera") && contains(scene, "Directional Light") && contains(scene, "Sky"),
          "the default scene names its three nodes")

    let prefab = AssetAuthoring::PrefabTemplateText("probe")
    var prefab_tpl <- EcsIO::ReadTemplate(prefab)
    let prefab_error = EcsIO::TakeReadError()
    Check(empty(prefab_error), "the empty prefab template parses: {prefab_error}")
    Check(length(prefab_tpl.nodes) == 0, "the empty prefab has no nodes")

    if (g_failures == 0) {
        print("OK\n")
        return 0
    }
    print("-- {g_failures} check(s) failed --\n")
    return 1
}
