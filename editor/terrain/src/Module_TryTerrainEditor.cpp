#include <daScript/daScript.h>

#include "editor/terrain/TerrainEditing.hpp"
#include "engine/core/TryengineContext.hpp"

// Редакторское перечисление кисти: скрипт видит настоящий тип `TerrainBrush`, поэтому
// панель перебирает значения через `each()` и не держит своей таблицы имён.
DAS_BASE_BIND_ENUM(tryeditor::terrain::BrushMode, TerrainBrush, Raise, Lower, Smooth, Flatten)

namespace {

using tryeditor::terrain::BrushDab;
using tryeditor::terrain::BrushMode;
using tryeditor::terrain::TerrainEditing;
using tryengine::core::TryengineContext;

tryeditor::terrain::TerrainEditing* GetEditing(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    return try_ctx ? try_ctx->engine.TryGet<TerrainEditing>() : nullptr;
}

BrushDab MakeDab(BrushMode mode, float origin_x, float origin_y, float size_x, float size_y, float height_scale,
                 float height_offset, float center_x, float center_y, float radius, float strength, float falloff,
                 float target_height, float delta_seconds) {
    BrushDab dab;
    dab.mode = mode;
    dab.origin_x = origin_x;
    dab.origin_y = origin_y;
    dab.size_x = size_x;
    dab.size_y = size_y;
    dab.height_scale = height_scale;
    dab.height_offset = height_offset;
    dab.center_x = center_x;
    dab.center_y = center_y;
    dab.radius = radius;
    dab.strength = strength;
    dab.falloff = falloff;
    dab.target_height = target_height;
    dab.delta_seconds = delta_seconds;
    return dab;
}

}  // namespace

bool TerrainEditBeginStroke(uint64_t heightmap_guid, das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    return editing != nullptr && editing->BeginStroke(heightmap_guid);
}

bool TerrainEditApplyBrush(uint64_t heightmap_guid, BrushMode mode, float origin_x, float origin_y, float size_x,
                           float size_y, float height_scale, float height_offset, float center_x, float center_y,
                           float radius, float strength, float falloff, float target_height, float delta_seconds,
                           das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    if (editing == nullptr)
        return false;
    return editing->ApplyBrush(heightmap_guid,
                               MakeDab(mode, origin_x, origin_y, size_x, size_y, height_scale, height_offset, center_x,
                                       center_y, radius, strength, falloff, target_height, delta_seconds));
}

char* TerrainEditEndStroke(uint64_t heightmap_guid, das::Context* ctx, das::LineInfoArg* at) {
    auto* editing = GetEditing(ctx);
    const eastl::string patch = editing != nullptr ? editing->EndStroke(heightmap_guid) : eastl::string();
    if (ctx == nullptr)
        return nullptr;
    return ctx->allocateString(patch.c_str(), static_cast<uint32_t>(patch.size()), at);
}

bool TerrainEditApplyPatch(uint64_t heightmap_guid, const char* patch, bool redo, das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    if (editing == nullptr || patch == nullptr)
        return false;
    return editing->ApplyPatch(heightmap_guid, eastl::string_view(patch), redo);
}

bool TerrainEditSavePng(uint64_t heightmap_guid, const char* path, das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    return editing != nullptr && editing->SavePng(heightmap_guid, path);
}

bool TerrainEditIsDirty(uint64_t heightmap_guid, das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    return editing != nullptr && editing->IsDirty(heightmap_guid);
}

void TerrainEditMarkSaved(uint64_t heightmap_guid, das::Context* ctx) {
    if (auto* editing = GetEditing(ctx))
        editing->MarkSaved(heightmap_guid);
}

das::float4 TerrainEditRaycast(uint64_t heightmap_guid, das::float2 origin, das::float2 size, float height_scale,
                               float height_offset, das::float3 ray_origin, das::float3 ray_direction,
                               das::Context* ctx) {
    auto* editing = GetEditing(ctx);
    if (editing == nullptr)
        return das::float4(0.0f, 0.0f, 0.0f, -1.0f);
    const auto hit =
        editing->Raycast(heightmap_guid, origin.x, origin.y, size.x, size.y, height_scale, height_offset, ray_origin.x,
                         ray_origin.y, ray_origin.z, ray_direction.x, ray_direction.y, ray_direction.z);
    if (!hit.hit)
        return das::float4(0.0f, 0.0f, 0.0f, -1.0f);
    return das::float4(hit.x, hit.y, hit.z, hit.distance);
}

class Module_TryTerrainEditor : public das::Module {
public:
    Module_TryTerrainEditor() : das::Module("TryTerrainEditor") {
        das::ModuleLibrary lib(this);
        lib.addBuiltInModule();

        addEnumeration(new EnumerationTerrainBrush());

        das::addExtern<DAS_BIND_FUN(TerrainEditBeginStroke)>(*this, lib, "TerrainEditBeginStroke",
                                                             das::SideEffects::accessGlobal, "TerrainEditBeginStroke");
        das::addExtern<DAS_BIND_FUN(TerrainEditApplyBrush)>(*this, lib, "TerrainEditApplyBrush",
                                                            das::SideEffects::accessGlobal, "TerrainEditApplyBrush");
        das::addExtern<DAS_BIND_FUN(TerrainEditEndStroke)>(*this, lib, "TerrainEditEndStroke",
                                                           das::SideEffects::accessGlobal, "TerrainEditEndStroke");
        das::addExtern<DAS_BIND_FUN(TerrainEditApplyPatch)>(*this, lib, "TerrainEditApplyPatch",
                                                            das::SideEffects::accessGlobal, "TerrainEditApplyPatch");
        das::addExtern<DAS_BIND_FUN(TerrainEditSavePng)>(*this, lib, "TerrainEditSavePng",
                                                         das::SideEffects::accessGlobal, "TerrainEditSavePng");
        das::addExtern<DAS_BIND_FUN(TerrainEditIsDirty)>(*this, lib, "TerrainEditIsDirty",
                                                         das::SideEffects::accessGlobal, "TerrainEditIsDirty");
        das::addExtern<DAS_BIND_FUN(TerrainEditMarkSaved)>(*this, lib, "TerrainEditMarkSaved",
                                                           das::SideEffects::accessGlobal, "TerrainEditMarkSaved");
        das::addExtern<DAS_BIND_FUN(TerrainEditRaycast)>(*this, lib, "TerrainEditRaycast",
                                                         das::SideEffects::accessGlobal, "TerrainEditRaycast");

        verifyAotReady();
    }
};

REGISTER_DYN_MODULE(Module_TryTerrainEditor, Module_TryTerrainEditor);
REGISTER_MODULE(Module_TryTerrainEditor);
