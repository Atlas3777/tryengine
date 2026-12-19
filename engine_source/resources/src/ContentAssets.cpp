#include "engine/resources/ContentAssets.hpp"

#include <mutex>

namespace tryengine::resources {
namespace {

std::mutex g_schema_mutex;
ContentDependencySchema g_schema;

}  // namespace

void RegisterContentDependencyField(eastl::string_view component, eastl::string_view field,
                                    ContentDependencyKind kind) {
    std::lock_guard lock(g_schema_mutex);
    g_schema.Register(component, field, kind);
}

ContentDependencySchema SnapshotContentDependencySchema() {
    std::lock_guard lock(g_schema_mutex);
    return g_schema;
}

}  // namespace tryengine::resources
