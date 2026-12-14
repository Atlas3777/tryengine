#pragma once

#include <EASTL/string_view.h>
#include <EASTL/vector.h>

#include "engine/core/MakeError.hpp"
#include "engine/resources/AssetRegistry.hpp"
#include "engine/resources/ConfigFormat.hpp"

namespace tryengine::resources {

// Resource ids a content file references. Build packs them into the same pak; the
// script-side Loader requests and waits for them before it switches to the target scene.
struct ContentDependencies {
    eastl::vector<uint64_t> prefabs;
    eastl::vector<uint64_t> meshes;
    eastl::vector<uint64_t> materials;
    eastl::vector<uint64_t> textures;
    eastl::vector<uint64_t> fonts;
    //! Карты высот (текстурные артефакты, импортированные как r16/r32). Загрузчик
    //! поднимает CPU-поле для террейна, сборка кладёт его в пак как текстуру.
    eastl::vector<uint64_t> heightmaps;
    //! Animation artifacts: baked clips of the rigs the document spawns. They are read by the
    //! rig itself (`Anim::EnsureClips`), so the Loader does not preload them; packing them is
    //! all the build has to do.
    eastl::vector<uint64_t> clips;
};

namespace content_detail {

inline uint64_t ConfigUInt64(const ConfigField* field) {
    if (!field)
        return 0;
    if (const auto* value = eastl::get_if<uint64_t>(&field->value))
        return *value;
    if (const auto* value = eastl::get_if<int64_t>(&field->value))
        return static_cast<uint64_t>(*value);
    if (const auto* value = eastl::get_if<uint32_t>(&field->value))
        return *value;
    if (const auto* value = eastl::get_if<int32_t>(&field->value))
        return static_cast<uint64_t>(*value);
    return 0;
}

inline void CollectNodeDependencies(const ConfigObject& node, ContentDependencies& out) {
    if (const ConfigField* prefab = FindField(node, "prefab")) {
        const uint64_t id = ConfigUInt64(prefab);
        bool seen = false;
        for (uint64_t value : out.prefabs)
            if (value == id)
                seen = true;
        if (id != 0 && !seen)
            out.prefabs.push_back(id);
    }

    const ConfigField* components_field = FindField(node, "components");
    const ConfigArray* components = components_field ? GetArray(components_field->value) : nullptr;
    if (!components)
        return;

    for (const auto& element : components->elements) {
        // Компонент пишется именем типа: `ModelRender = { mesh: u64 = ... }`.
        if (element.name == "ModelRender") {
            const ConfigObject* model = GetObject(element.value);
            if (!model)
                continue;
            const uint64_t mesh = ConfigUInt64(FindField(*model, "mesh"));
            if (mesh != 0)
                out.meshes.push_back(mesh);
            const uint64_t material = ConfigUInt64(FindField(*model, "material"));
            if (material != 0)
                out.materials.push_back(material);
        } else if (element.name == "Terrain") {
            const ConfigObject* terrain = GetObject(element.value);
            if (!terrain)
                continue;
            const uint64_t heightmap = ConfigUInt64(FindField(*terrain, "heightmap"));
            if (heightmap != 0)
                out.heightmaps.push_back(heightmap);
            const uint64_t material = ConfigUInt64(FindField(*terrain, "material"));
            if (material != 0)
                out.materials.push_back(material);
        } else if (element.name == "Skeleton") {
            // The rig root names the model's one animation artifact.
            const ConfigObject* skeleton = GetObject(element.value);
            if (!skeleton)
                continue;
            const uint64_t clips = ConfigUInt64(FindField(*skeleton, "clips"));
            if (clips != 0)
                out.clips.push_back(clips);
        }
    }
}

inline void CollectTemplateDependencies(eastl::string_view text, ContentDependencies& out, const char* kind_name) {
    auto parsed = ParseConfig(text);
    if (!parsed.has_value()) {
        LogError("{}: failed to parse for dependencies: {}", kind_name, parsed.error().Message());
        return;
    }

    const ConfigField* nodes_field = FindField(*parsed, "nodes");
    const ConfigArray* nodes = nodes_field ? GetArray(nodes_field->value) : nullptr;
    if (!nodes)
        return;

    for (const auto& element : nodes->elements)
        if (const ConfigObject* node = GetObject(element.value))
            CollectNodeDependencies(*node, out);
}

}  // namespace content_detail

// Reads the nodes of a prefab document - the same fields the prefab spawner applies. A
// prefab is usable in a game only when its meshes and materials are packed and preloaded
// as well; a nested prefab is a document of its own and is packed by its own bundle.
inline void CollectPrefabDependencies(eastl::string_view text, const AssetRegistry& /*registry*/,
                                      ContentDependencies& out) {
    content_detail::CollectTemplateDependencies(text, out, "Prefab");
}

// The same walk for a scene document: it shares the template shape with a prefab.
inline void CollectSceneDependencies(eastl::string_view text, const AssetRegistry& /*registry*/,
                                     ContentDependencies& out) {
    content_detail::CollectTemplateDependencies(text, out, "Scene");
}

}  // namespace tryengine::resources
