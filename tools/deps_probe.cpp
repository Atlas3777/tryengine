// Checks that the build sees the resources a content document names — in particular the
// animation artifact a rig root carries. A model ships its clips in the pak only if this walk
// picks `Skeleton.clips` up, and a missed dependency is silent: the game then finds a rig with
// no clips at all. Runs without a display or an editor.
#include <cstdio>
#include <cstring>

#include "engine/core/Assert.hpp"
#include "engine/resources/AssetRegistry.hpp"
#include "engine/resources/ContentAssets.hpp"

namespace {

int g_failures = 0;

void Check(bool ok, const char* what) {
    if (!ok) {
        ++g_failures;
        std::printf("FAIL: %s\n", what);
    }
}

bool Has(const eastl::vector<uint64_t>& ids, uint64_t id) {
    for (const uint64_t value : ids)
        if (value == id)
            return true;
    return false;
}

eastl::string_view Text(const char* text) {
    return eastl::string_view(text, std::strlen(text));
}

// A rig root, a mesh node, and a light that names nothing.
const char* kScene = R"(version: u32 = 2
kind: string = "scene"
nodes: Node[] = [
    {
        components: Component[] = [
            Transform: Transform = {
                position: f32x3 = [0 0 0]
                rotation: f32x4 = [0 0 0 1]
                scale: f32x3 = [1 1 1]
            }
            ModelRender: ModelRender = {
                mesh: u64 = 11
            }
        ]
    }
    {
        components: Component[] = [
            Skeleton: Skeleton = {
                joint_count: u32 = 66
                clips: u64 = 4242
                clip_count: u32 = 1
            }
        ]
    }
    {
        components: Component[] = [
            Skeleton: Skeleton = {
                joint_count: u32 = 3
            }
        ]
    }
]
)";

// A terrain names its heightmap texture and its material on one component.
const char* kTerrain = R"(version: u32 = 2
kind: string = "scene"
nodes: Node[] = [
    {
        components: Component[] = [
            Terrain: Terrain = {
                heightmap: u64 = 77
                material: u64 = 88
            }
        ]
    }
]
)";
}  // namespace

int main() {
    tryengine::resources::AssetRegistry registry;

    tryengine::resources::ContentDependencies deps;
    tryengine::resources::CollectSceneDependencies(Text(kScene), registry, deps);

    Check(Has(deps.meshes, 11), "the walk finds the mesh of ModelRender");
    Check(Has(deps.clips, 4242), "the walk finds the clip artifact of Skeleton");
    Check(deps.clips.size() == 1, "a rig without clips adds no dependency");
    Check(deps.materials.empty(), "a mesh without an override names no material");

    // A prefab shares the node shape with a scene, and both go through the same walk.
    tryengine::resources::ContentDependencies prefab_deps;
    tryengine::resources::CollectPrefabDependencies(Text(kScene), registry, prefab_deps);
    Check(Has(prefab_deps.clips, 4242), "a prefab names its clip artifact too");

    tryengine::resources::ContentDependencies terrain_deps;
    tryengine::resources::CollectSceneDependencies(Text(kTerrain), registry, terrain_deps);
    Check(Has(terrain_deps.heightmaps, 77), "the walk finds the heightmap of Terrain");
    Check(Has(terrain_deps.materials, 88), "the walk finds the material of Terrain");

    // Broken text is an error, not a crash: the build reports "no dependencies" and stops on
    // the document itself. The ERROR line this prints is the expected result.
    std::printf("(the parse error below is expected)\n");
    tryengine::resources::ContentDependencies broken;
    tryengine::resources::CollectSceneDependencies(Text("nodes: Node[] = [ {"), registry, broken);
    Check(broken.clips.empty() && broken.meshes.empty(), "malformed text collects nothing");

    if (g_failures > 0) {
        std::printf("deps-probe: %d failure(s)\n", g_failures);
        return 1;
    }
    std::printf("deps-probe: ok\n");
    return 0;
}
