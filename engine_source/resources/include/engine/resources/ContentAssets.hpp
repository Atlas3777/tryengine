#pragma once

#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>

#include "engine/core/MakeError.hpp"
#include "engine/resources/ConfigFormat.hpp"

namespace tryengine::resources {

//! Channel a component field's resource id belongs to. The script modules bind this same enum
//! as `ContentDependencyKind`, so adding a channel starts here, not in a field list.
enum class ContentDependencyKind : uint8_t {
    Mesh,
    Material,
    Heightmap,
    Clip,
};

//! One component field the build has to follow into the pak. `component` is the type name as
//! written in the document and `field` is the uint64 id field. The component module that owns
//! the field registers it, so this layer never names a gameplay component.
struct ContentDependencyField {
    eastl::string component;
    eastl::string field;
    ContentDependencyKind kind;
};

//! The component fields a content document can reference. A field is declared once in the
//! script component; this is the data snapshot the C++ walker reads the document with.
struct ContentDependencySchema {
    eastl::vector<ContentDependencyField> fields;

    //! Adds a field. Re-registering the same component/field keeps one row with the latest
    //! channel, so a script reload does not accumulate duplicate rows.
    inline void Register(eastl::string_view component, eastl::string_view field, ContentDependencyKind kind) {
        for (auto& entry : fields) {
            const eastl::string_view existing_component(entry.component.data(), entry.component.size());
            const eastl::string_view existing_field(entry.field.data(), entry.field.size());
            if (existing_component == component && existing_field == field) {
                entry.kind = kind;
                return;
            }
        }
        fields.push_back(ContentDependencyField{eastl::string(component.data(), component.size()),
                                                eastl::string(field.data(), field.size()), kind});
    }
};

//! Process-wide schema exported by the loaded scripts. A component module registers its fields
//! during init; a build takes a snapshot on its own thread before it walks any document.
void RegisterContentDependencyField(eastl::string_view component, eastl::string_view field, ContentDependencyKind kind);
ContentDependencySchema SnapshotContentDependencySchema();

// Resource ids a content file references. Build packs them into the same pak; the script-side
// Loader requests and waits for them before it switches to the target scene.
struct ContentDependencies {
    eastl::vector<uint64_t> prefabs;
    eastl::vector<uint64_t> meshes;
    eastl::vector<uint64_t> materials;
    //! Карты высот (текстурные артефакты, импортированные как r16/r32). Загрузчик
    //! поднимает CPU-поле для террейна, сборка кладёт его в пак как текстуру.
    eastl::vector<uint64_t> heightmaps;
    //! Animation artifacts: baked clips of the rigs the document spawns. The Loader waits for
    //! them with the other resources; the build packs them into the same pak.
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

inline void PushDependency(ContentDependencies& out, ContentDependencyKind kind, uint64_t id) {
    switch (kind) {
        case ContentDependencyKind::Mesh:
            out.meshes.push_back(id);
            break;
        case ContentDependencyKind::Material:
            out.materials.push_back(id);
            break;
        case ContentDependencyKind::Heightmap:
            out.heightmaps.push_back(id);
            break;
        case ContentDependencyKind::Clip:
            out.clips.push_back(id);
            break;
    }
}

inline void CollectNodeDependencies(const ConfigObject& node, const ContentDependencySchema& schema,
                                    ContentDependencies& out) {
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
        const ConfigObject* component = GetObject(element.value);
        if (!component)
            continue;

        // A schema row names the component as the text does, so a new component needs no entry
        // in this file: its own module registers the field and the channel it belongs to.
        for (const auto& entry : schema.fields) {
            if (entry.component != element.name)
                continue;
            const uint64_t id = ConfigUInt64(FindField(*component, entry.field));
            if (id != 0)
                PushDependency(out, entry.kind, id);
        }
    }
}

inline void CollectTemplateDependencies(eastl::string_view text, const ContentDependencySchema& schema,
                                        ContentDependencies& out) {
    auto parsed = ParseConfig(text);
    if (!parsed.has_value()) {
        LogError("content document: failed to parse for dependencies: {}", parsed.error().Message());
        return;
    }

    const ConfigField* nodes_field = FindField(*parsed, "nodes");
    const ConfigArray* nodes = nodes_field ? GetArray(nodes_field->value) : nullptr;
    if (!nodes)
        return;

    for (const auto& element : nodes->elements)
        if (const ConfigObject* node = GetObject(element.value))
            CollectNodeDependencies(*node, schema, out);
}

}  // namespace content_detail

//! Reads the nodes of a content document and collects every resource id its component fields
//! name. A prefab and a scene share the node shape, so they walk through this one function.
inline void CollectContentDependencies(eastl::string_view text, const ContentDependencySchema& schema,
                                       ContentDependencies& out) {
    content_detail::CollectTemplateDependencies(text, schema, out);
}

}  // namespace tryengine::resources
