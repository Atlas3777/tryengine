#include <EASTL/hash_set.h>
#include <daScript/daScript.h>
#include <daScript/simulate/aot.h>
#include <daScript/simulate/aot_builtin_string.h>

#include "engine/core/TryengineContext.hpp"
#include "engine/graphics/Dlss.hpp"
#include "engine/graphics/Heightmap.hpp"
#include "engine/graphics/MaterialConfig.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
#include "engine/graphics/RenderFeatures.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/SnowMeshBuilder.hpp"
#include "engine/graphics/TerrainMeshBuilder.hpp"
#include "engine/graphics/UiSystem.hpp"
#include "engine/resources/ContentAssets.hpp"
#include "engine/resources/ResourceManager.hpp"

using namespace tryengine::core;
using das::LineInfoArg;
using das::Module;
using das::ModuleLibrary;

MAKE_TYPE_FACTORY(TryMesh, tryengine::graphics::Mesh)
MAKE_TYPE_FACTORY(TryMat, tryengine::graphics::Material)
MAKE_TYPE_FACTORY(TryHeightmap, tryengine::graphics::Heightmap)

DAS_BASE_BIND_ENUM(tryengine::resources::ContentDependencyKind, ContentDependencyKind, Mesh, Material, Heightmap, Clip)

namespace {

// Общая преамбула биндингов ресурсов: менеджер живёт в движке, скрипт видит только guid.
tryengine::resources::ResourceManager* GetResourceManager(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* res_manager = try_ctx ? try_ctx->engine.TryGet<tryengine::resources::ResourceManager>() : nullptr;
    if (!res_manager)
        LogError("Resource Manager not found");
    return res_manager;
}

}  // namespace

//! Component modules declare a resource field once; this is the C++ side of that declaration.
//! The binding only forwards names and the channel, the schema itself lives in resources.
void RegisterContentDependencyField(const char* component, const char* field,
                                    tryengine::resources::ContentDependencyKind kind) {
    if (!component || !field)
        return;
    tryengine::resources::RegisterContentDependencyField(component, field, kind);
}

// UI texture -> material for `Ui::ImageTexture`. The binding lives in this module because the
// TryMat annotation is declared here, and a texture material is a resource lookup, not a UI
// state: the UI owns the cache, the script only ever sees the material pointer.
tryengine::graphics::Material* UiTextureMaterial(uint64_t guid) {
    auto* ui = tryengine::graphics::UiSystem::ForScripts();
    return ui != nullptr ? ui->TextureMaterial(guid) : nullptr;
}

// UI font -> material for a text run. Same cache discipline as the texture material: the font
// was preloaded by the loader, the UI only builds the descriptor set that binds its atlas.
tryengine::graphics::Material* UiFontMaterial(uint64_t guid) {
    auto* ui = tryengine::graphics::UiSystem::ForScripts();
    return ui != nullptr ? ui->FontMaterial(guid) : nullptr;
}

void RequestLoadMesh(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->RequestLoad<tryengine::graphics::Mesh>(guid);
}

void RequestLoadMaterial(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->RequestLoad<tryengine::graphics::Material>(guid);
}

void RequestLoadTexture(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->RequestLoad<tryengine::graphics::TextureSampler>(guid);
}

void RequestLoadFont(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->RequestLoad<tryengine::graphics::Font>(guid);
}

bool ResourceIsReadyMesh(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsReady<tryengine::graphics::Mesh>(guid) : false;
}

bool ResourceIsReadyMaterial(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsReady<tryengine::graphics::Material>(guid) : false;
}

bool ResourceIsReadyTexture(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsReady<tryengine::graphics::TextureSampler>(guid) : false;
}

bool ResourceIsReadyFont(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsReady<tryengine::graphics::Font>(guid) : false;
}

bool ResourceIsFailedMesh(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsFailed<tryengine::graphics::Mesh>(guid) : false;
}

bool ResourceIsFailedMaterial(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsFailed<tryengine::graphics::Material>(guid) : false;
}

bool ResourceIsFailedTexture(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsFailed<tryengine::graphics::TextureSampler>(guid) : false;
}

bool ResourceIsFailedFont(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsFailed<tryengine::graphics::Font>(guid) : false;
}

// Reference-only paths for the frame: a scene/prefab/UI takes what the loader already brought.
// Returning false is the caller's cue to report a missing preload instead of reading the disk.
bool HoldMeshResource(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->Hold<tryengine::graphics::Mesh>(guid) : false;
}

bool HoldMaterialResource(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->Hold<tryengine::graphics::Material>(guid) : false;
}

void ReleaseTextureResource(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->Release<tryengine::graphics::TextureSampler>(guid);
}

void ReleaseFontResource(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->Release<tryengine::graphics::Font>(guid);
}

// Pure `guid:<u64>` parse, no engine context: a bundle document resolves its asset table at
// parse time, and a headless script can do the same without a ResourceManager.
uint64_t ParseAssetGuid(const char* ref) {
    uint64_t id = 0;
    if (ref == nullptr || !tryengine::resources::ParseGuidRef(ref, id))
        return 0;
    return id;
}

tryengine::graphics::Mesh* GetMeshPointer(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetPointerExplicit<tryengine::graphics::Mesh>(guid) : nullptr;
}

// Материал по умолчанию из артефакта меша: 0, пока меш не загружен или у примитива нет
// материала. Гид меша адресует только геометрию, дефолт — данные артефакта.
uint64_t MeshDefaultMaterial(uint64_t guid, das::Context* ctx) {
    auto* mesh = GetMeshPointer(guid, ctx);
    return mesh != nullptr ? mesh->default_material : 0;
}

// Локальный AABB геометрии для CPU-рейкаста в редакторе. Пустой AABB (нули) —
// меш ещё не загружен; вызывающая сторона такой меш пропускает.
das::float3 GetMeshBoundsMin(uint64_t guid, das::Context* ctx) {
    auto* mesh = GetMeshPointer(guid, ctx);
    return mesh != nullptr ? das::float3(mesh->bbox_min[0], mesh->bbox_min[1], mesh->bbox_min[2])
                           : das::float3(0.0f, 0.0f, 0.0f);
}

das::float3 GetMeshBoundsMax(uint64_t guid, das::Context* ctx) {
    auto* mesh = GetMeshPointer(guid, ctx);
    return mesh != nullptr ? das::float3(mesh->bbox_max[0], mesh->bbox_max[1], mesh->bbox_max[2])
                           : das::float3(0.0f, 0.0f, 0.0f);
}

//! Runtime mesh from the arrays a generator produced. `key` is the generator's parameter hash:
//! equal parameters share one upload, and an edited entity gets a new key, so the previous
//! mesh ages out of the cache. This is the only way a script makes geometry that is not an
//! artifact, and it is why a procedural mesh is as drawable (and traceable) as an imported one.
tryengine::graphics::Mesh* CreateProceduralMesh(uint64_t key, const das::TArray<das::float3>& positions,
                                                const das::TArray<das::float3>& normals,
                                                const das::TArray<das::float2>& uvs,
                                                const das::TArray<uint32_t>& indices, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* cache = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::ProceduralMeshCache>() : nullptr;
    if (!cache) {
        LogError("Procedural mesh cache is not registered");
        return nullptr;
    }

    const tryengine::graphics::ProceduralMeshData data{
        .positions =
            eastl::span<const das::float3>(reinterpret_cast<const das::float3*>(positions.data), positions.size),
        .normals = eastl::span<const das::float3>(reinterpret_cast<const das::float3*>(normals.data), normals.size),
        .uvs = eastl::span<const das::float2>(reinterpret_cast<const das::float2*>(uvs.data), uvs.size),
        .indices = eastl::span<const uint32_t>(reinterpret_cast<const uint32_t*>(indices.data), indices.size),
    };
    return cache->Get(key, data);
}

//! Сетка чанка террейна целиком строится в C++: вызов привязки на вершину и запись в
//! GC-массивы из скрипта делали перестройку чанка в разы дороже самого сэмплирования карты.
tryengine::graphics::Mesh* CreateTerrainChunkMesh(const tryengine::graphics::Heightmap* heightmap, uint64_t key,
                                                  float origin_x, float origin_y, float size_x, float size_y,
                                                  float height_scale, float height_offset, float chunk_size,
                                                  uint32_t chunk_cells, int cx, int cy, int lod, float skirt,
                                                  das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* cache = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::ProceduralMeshCache>() : nullptr;
    if (cache == nullptr || heightmap == nullptr)
        return nullptr;
    return tryengine::graphics::BuildTerrainChunkMesh(*cache, *heightmap, key, origin_x, origin_y, size_x, size_y,
                                                      height_scale, height_offset, chunk_size, chunk_cells, cx, cy, lod,
                                                      skirt);
}

//! Снежный слой поверх того же чанка: параметры покрова приходят из отдельного компонента,
//! а геометрия живёт в SnowMeshBuilder.cpp. Базовая терраса о снеге не знает.
tryengine::graphics::Mesh* CreateTerrainSnowChunkMesh(const tryengine::graphics::Heightmap* heightmap, uint64_t key,
                                                      float origin_x, float origin_y, float size_x, float size_y,
                                                      float height_scale, float height_offset, float chunk_size,
                                                      uint32_t chunk_cells, int cx, int cy, int lod, float skirt,
                                                      float snow_depth, float snow_wind_x, float snow_wind_y,
                                                      float snow_wind_strength, uint32_t snow_wind_seed,
                                                      bool snow_wind_generated, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* cache = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::ProceduralMeshCache>() : nullptr;
    if (cache == nullptr || heightmap == nullptr)
        return nullptr;
    const tryengine::graphics::TerrainSnowLayer snow{
        .depth = snow_depth,
        .wind_x = snow_wind_x,
        .wind_y = snow_wind_y,
        .wind_strength = snow_wind_strength,
        .wind_seed = snow_wind_seed,
        .wind_generated = snow_wind_generated,
    };
    return tryengine::graphics::BuildTerrainSnowChunkMesh(*cache, *heightmap, key, origin_x, origin_y, size_x, size_y,
                                                          height_scale, height_offset, chunk_size, chunk_cells, cx, cy,
                                                          lod, skirt, snow);
}

//! Wireframe display mode: the editor's View menu mirrors it and the opaque pass reads it.
//! It lives here rather than in `tryRenderer` because that module links only the core layer.
bool WireframeEnabled(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? settings->wireframe : false;
}

void SetWireframeEnabled(bool enabled, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings)
        settings->wireframe = enabled;
}

//! Как сцена попадает в целевое разрешение, зеркало `RenderSettings::upscaler` для меню View:
//! 0 — без апскейла, 1 — билинейный композит, 2 — DLSS, 3 — TAA (нативный). Меню предлагает
//! не числа, а пары «режим + качество», поэтому режим и качество — отдельные сеттеры, и
//! каждый поднимает `RenderSettings::version`: граф собран под разрешение рендера, и без
//! пересборки сцена нарисуется в старом размере.
int UpscalerMode(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? static_cast<int>(settings->upscaler) : 0;
}

void SetUpscalerMode(int mode, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings == nullptr)
        return;
    constexpr int kLastUpscaler = static_cast<int>(tryengine::graphics::Upscaler::Taa);
    const int clamped = mode < 0 ? 0 : (mode > kLastUpscaler ? kLastUpscaler : mode);
    if (static_cast<int>(settings->upscaler) == clamped)
        return;
    settings->upscaler = static_cast<tryengine::graphics::Upscaler>(clamped);
    settings->version++;
}

//! Качество апскейла в нумерации `UpscaleQuality`: 0 — Quality, 3 — Ultra Performance,
//! 4 — DLAA (рендер в целевом разрешении, без растяжения).
int UpscaleQualityLevel(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? static_cast<int>(settings->upscale_quality) : 0;
}

void SetUpscaleQualityLevel(int level, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings == nullptr)
        return;
    constexpr int kLastQuality = static_cast<int>(tryengine::graphics::UpscaleQuality::Dlaa);
    const int clamped = level < 0 ? 0 : (level > kLastQuality ? kLastQuality : level);
    if (static_cast<int>(settings->upscale_quality) == clamped)
        return;
    settings->upscale_quality = static_cast<tryengine::graphics::UpscaleQuality>(clamped);
    settings->version++;
}

//! Модель DLSS: 0 — выбор драйвера, 1 — свёрточная E (вдвое дешевле), 2 — трансформер K,
//! 3 — трансформер J, 4 — трансформер M (DLSS 4.5). Граф не меняется — фичу пересоздаёт сам
//! `Dlss`, поэтому версии здесь нет.
int UpscalePresetKind(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? static_cast<int>(settings->upscale_preset) : 0;
}

void SetUpscalePresetKind(int kind, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings == nullptr)
        return;
    constexpr int kLastPreset = static_cast<int>(tryengine::graphics::UpscalePreset::TransformerM);
    const int clamped = kind < 0 ? 0 : (kind > kLastPreset ? kLastPreset : kind);
    settings->upscale_preset = static_cast<tryengine::graphics::UpscalePreset>(clamped);
}

//! Есть ли на этой машине DLSS: меню иначе предложит пункт, которого не будет.
bool DlssAvailable(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    if (try_ctx == nullptr)
        return false;
    const auto* features = try_ctx->engine.TryGet<tryengine::graphics::RenderFeatures>();
    const auto* dlss = try_ctx->engine.TryGet<tryengine::graphics::Dlss>();
    return features != nullptr && features->dlss && dlss != nullptr && dlss->Available();
}

//! The View menu must not leave a tracer switch on a machine that cannot trace: the pass
//! would do nothing and the menu would keep claiming the image is ray traced.
bool RayTracingAvailable(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    const auto* features = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderFeatures>() : nullptr;
    return features != nullptr && features->ray_tracing;
}

//! Ray-traced preview of the scene, the View menu mirror of `RenderSettings::ray_trace`.
bool RayTraceEnabled(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings && settings->ray_trace && RayTracingAvailable(ctx);
}

void SetRayTraceEnabled(bool enabled, das::Context* ctx) {
    if (!RayTracingAvailable(ctx))
        return;
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings)
        settings->ray_trace = enabled;
}

//! Progressive accumulation of the traced preview, the View menu mirror of
//! `RenderSettings::ray_trace_accumulate`.
bool RayTraceAccumulateEnabled(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? settings->ray_trace_accumulate : false;
}

void SetRayTraceAccumulateEnabled(bool enabled, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings)
        settings->ray_trace_accumulate = enabled;
}

//! Rays per pixel of the traced preview, the View menu mirror of
//! `RenderSettings::ray_trace_samples`. An `int` rather than a `uint32_t`: the script passes a
//! plain integer literal, and the menu only offers the few values the pass accepts.
int RayTraceSamples(das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    return settings ? static_cast<int>(settings->ray_trace_samples) : 4;
}

void SetRayTraceSamples(int samples, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* settings = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::RenderSettings>() : nullptr;
    if (settings)
        settings->ray_trace_samples = samples > 0 ? static_cast<uint32_t>(samples) : 1u;
}

//! The key a cached runtime mesh was uploaded with; 0 for an artifact mesh or null.
uint64_t ProceduralMeshKey(const tryengine::graphics::Mesh* mesh, das::Context* ctx) {
    auto* try_ctx = static_cast<TryengineContext*>(ctx);
    auto* cache = try_ctx ? try_ctx->engine.TryGet<tryengine::graphics::ProceduralMeshCache>() : nullptr;
    return cache ? cache->KeyOf(mesh) : 0;
}

tryengine::graphics::Material* GetMaterialPointer(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetPointerExplicit<tryengine::graphics::Material>(guid) : nullptr;
}

// CPU-карта высот текстурного ассета r16/r32. Загрузчик поднимает её через
// RequestLoadHeightmap; построитель террейна только читает готовый указатель.
void RequestLoadHeightmap(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->RequestLoad<tryengine::graphics::Heightmap>(guid);
}

bool ResourceIsReadyHeightmap(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsReady<tryengine::graphics::Heightmap>(guid) : false;
}

bool ResourceIsFailedHeightmap(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->IsFailed<tryengine::graphics::Heightmap>(guid) : false;
}

bool HoldHeightmapResource(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->Hold<tryengine::graphics::Heightmap>(guid) : false;
}

void ReleaseHeightmapResource(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->Release<tryengine::graphics::Heightmap>(guid);
}

tryengine::graphics::Heightmap* GetHeightmapPointer(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetPointerExplicit<tryengine::graphics::Heightmap>(guid) : nullptr;
}

uint32_t HeightmapWidth(const tryengine::graphics::Heightmap* heightmap) {
    return heightmap != nullptr ? heightmap->width : 0u;
}

uint32_t HeightmapHeight(const tryengine::graphics::Heightmap* heightmap) {
    return heightmap != nullptr ? heightmap->height : 0u;
}

float HeightmapSample(const tryengine::graphics::Heightmap* heightmap, float u, float v) {
    return heightmap != nullptr ? heightmap->Sample(u, v) : 0.0f;
}

//! Высота и производные по u/v одним вызовом: построитель чанка получает нормаль из карты
//! высот, не делая четыре дополнительных сэмпла на вершину.
uint64_t HeightmapRevision(const tryengine::graphics::Heightmap* heightmap) {
    return heightmap != nullptr ? heightmap->revision : 0ul;
}

das::float3 HeightmapHeightSlope(const tryengine::graphics::Heightmap* heightmap, float u, float v) {
    if (heightmap == nullptr)
        return das::float3(0.0f, 0.0f, 0.0f);
    const auto sample = heightmap->SampleWithSlope(u, v);
    return das::float3(sample.height, sample.du, sample.dv);
}

// Битовая маска атрибутов, которые реально есть у меша (MeshAttributeFlags). 0 — меш ещё не
// загружен или у него только позиции: редактор в этом случае не прячет материалы, а ждёт.
uint32_t GetMeshAttributeFlags(uint64_t guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    auto* mesh = res_manager ? res_manager->GetPointerExplicit<tryengine::graphics::Mesh>(guid) : nullptr;
    return mesh != nullptr ? static_cast<uint32_t>(mesh->attribute_flags) : 0u;
}

// Маска -> "normal, texcoord0": подпись для панели материала. Строка живёт в куче контекста
// daslang, как и остальные строки, которые отдают биндинги редактора.
char* DescribeMeshAttributes(uint32_t mask, das::Context* ctx, das::LineInfoArg* at) {
    const eastl::string text = tryengine::resources::DescribeMeshAttributeFlags(mask);
    return ctx->allocateString(text.c_str(), text.size(), at);
}

// Атрибуты меша, которые требует шейдер (MeshAttributeFlags). 0xFFFFFFFF — шейдер ещё не
// загружен: загрузка поставлена, а редактор считает совместимость неизвестной. 0 — шейдеру
// нужны только позиции, 0xFFFFFFFE — шейдер не для меша.
uint32_t GetShaderRequiredAttributes(uint64_t shader_guid, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0xFFFFFFFFu;
    auto* shader = res_manager->GetPointerExplicit<tryengine::graphics::Shader>(shader_guid);
    if (!shader) {
        if (!res_manager->IsLoading<tryengine::graphics::Shader>(shader_guid) &&
            !res_manager->IsFailed<tryengine::graphics::Shader>(shader_guid)) {
            res_manager->RequestLoad<tryengine::graphics::Shader>(shader_guid);
        }
        return 0xFFFFFFFFu;
    }
    return shader->reflection.required_attributes;
}

// Схема параметров материала для редактора. Возвращаем `char*` из кучи контекста
// daslang: на стороне скрипта это обычный `string`, промежуточный файл не нужен.
// Шейдер грузится лениво: первый вызов только запускает загрузку и отдаёт null.
char* GetMaterialSchema(uint64_t shader_guid, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;

    auto* shader = res_manager->GetPointerExplicit<tryengine::graphics::Shader>(shader_guid);
    if (!shader) {
        static eastl::hash_set<uint64_t> requested_shaders;
        if (requested_shaders.insert(shader_guid).second)
            res_manager->RequestLoad<tryengine::graphics::Shader>(shader_guid);
        return nullptr;
    }

    const eastl::string schema = tryengine::graphics::BuildMaterialSchemaConfig(shader->reflection);
    return ctx->allocateString(schema.c_str(), schema.size(), at);
}

void ReleaseMeshResource(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->Release<tryengine::graphics::Mesh>(guid);
}

void ReleaseMaterialResource(uint64_t guid, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->Release<tryengine::graphics::Material>(guid);
}

// Авторская ссылка -> id. Возвращает 0 для битой ссылки; сцена и редактор считают это
// ошибкой, а не «ещё не загрузилось».
uint64_t ResolveAssetRef(const char* ref, das::Context* ctx) {
    if (!ref || !*ref)
        return 0;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    const auto id = res_manager->GetAssetRegistry().ResolveRef(ref);
    return id.has_value() ? *id : 0;
}

// id -> путь, по которому лежат байты (loose-файл или чанк пака). Документ называет
// вложенный префаб uid; очередь загрузчика и кеш документов адресуются путём.
char* AssetPathOf(uint64_t id, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;
    const auto path = res_manager->GetAssetRegistry().AssetPathOf(id);
    if (!path.has_value())
        return nullptr;
    return ctx->allocateString(path->c_str(), path->size(), at);
}

// id -> каноническая авторская ссылка (путь для авторитетного файла, guid: для остальных).
char* AssetRefOf(uint64_t id, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;
    const auto ref = res_manager->GetAssetRegistry().AssetRefOf(id);
    if (!ref.has_value())
        return nullptr;
    return ctx->allocateString(ref->c_str(), ref->size(), at);
}

bool IsImportedAsset(uint64_t id, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetAssetRegistry().IsImported(id) : false;
}

// Путь (или ссылка `guid:`) -> id. В паке content-файл зарегистрирован под своим uid, а
// пара uid -> путь лежит в таблице пак-контента, поэтому путь резолвится и в игре.
uint64_t ResolveAssetPath(const char* path, das::Context* ctx) {
    if (!path || !*path)
        return 0;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    const auto id = res_manager->GetAssetRegistry().ResolveRef(path);
    return id.has_value() ? *id : 0;
}

// Редактор: путь, которого ещё нет в реестре (файл из диалога), становится
// авторитетным ресурсом. В игре не вызывается — там всё уже в паке.
uint64_t RegisterAssetPath(const char* path, das::Context* ctx) {
    if (!path || !*path)
        return 0;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    auto& registry = res_manager->GetAssetRegistry();
    const auto resolved = registry.ResolvePath(path);
    return resolved.has_value() ? *resolved : registry.RegisterAuthoritative(path);
}

// ---------------------------------------------------------------------------
// Content text API
// ---------------------------------------------------------------------------
// Единственная точка чтения content-файлов для скриптов. В редакторе источник — loose
// файл, в игре — чанк пака; разницу скрывает AssetRegistry. Данные не кешируются:
// handle — это запрос, который живёт до TakeAssetText/TakeAssetBytes/CancelTextRequest,
// потому что скрипт всё равно разбирает их один раз.

uint64_t RequestLoadText(uint64_t asset_id, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetAssetRequests().Request(asset_id) : 0;
}

bool TextRequestIsReady(uint64_t handle, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetAssetRequests().IsReady(handle) : false;
}

bool TextRequestIsFailed(uint64_t handle, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    return res_manager ? res_manager->GetAssetRequests().IsFailed(handle) : false;
}

char* TakeAssetText(uint64_t handle, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;

    const eastl::string text = res_manager->GetAssetRequests().Take(handle);
    return ctx->allocateString(text.c_str(), text.size(), at);
}

//! Байты запроса: бинарный артефакт отдаётся скрипту как `array<uint8>`, а не строкой.
//! Через строку он теряет всё после первого нуля — конверсия `string -> das_string` идёт
//! через `char*`, и именно так анимационный артефакт «не декодировался».
das::TArray<uint8_t> TakeAssetBytes(uint64_t handle, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return das::TArray<uint8_t>{};

    const eastl::vector<uint8_t> bytes = res_manager->GetAssetRequests().TakeBytes(handle);
    if (bytes.empty())
        return das::TArray<uint8_t>{};
    // Длину задаём явно, поэтому нули внутри артефакта не рвут копию.
    const das::string view(reinterpret_cast<const char*>(bytes.data()), bytes.size());
    return das::builtin_das_string_to_bytes(view, ctx, at);
}

void CancelTextRequest(uint64_t handle, das::Context* ctx) {
    if (auto* res_manager = GetResourceManager(ctx))
        res_manager->GetAssetRequests().Cancel(handle);
}

// ---------------------------------------------------------------------------
// Bundle catalog
// ---------------------------------------------------------------------------
// Запрос — `key` или `bundle::key`. Скоуп не монтирует бандл: загрузка остаётся явной,
// поэтому `bundle::key` для незагруженного бандла — ошибка, а не тихая подгрузка.

uint64_t CatalogResolve(const char* ref, const char* kind, das::Context* ctx) {
    if (!ref || !*ref)
        return 0;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    eastl::string error;
    const auto id = res_manager->GetAssetRegistry().ResolveCatalog(ref, kind ? kind : "", &error);
    if (!id.has_value()) {
        LogError("catalog: {}", error.c_str());
        return 0;
    }
    return *id;
}

bool CatalogHas(const char* ref, das::Context* ctx) {
    if (!ref || !*ref)
        return false;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return false;
    return res_manager->GetAssetRegistry().ResolveCatalog(ref, "").has_value();
}

char* CatalogKindOf(const char* ref, das::Context* ctx, LineInfoArg* at) {
    if (!ref || !*ref)
        return nullptr;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;
    const auto kind = res_manager->GetAssetRegistry().CatalogKindOf(ref);
    if (!kind.has_value())
        return nullptr;
    return ctx->allocateString(kind->c_str(), kind->size(), at);
}

bool MountAssetBundle(const char* name, das::Context* ctx) {
    if (!name || !*name)
        return false;
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return false;
    return res_manager->GetAssetRegistry().MountBundle(name);
}

int CatalogEntryCount(das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    return static_cast<int>(res_manager->GetAssetRegistry().VisibleCatalogCount());
}

uint64_t CatalogEntryIdAt(int index, das::Context* ctx) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return 0;
    return res_manager->GetAssetRegistry().VisibleCatalogAt(static_cast<size_t>(index)).id;
}

char* CatalogEntryKeyAt(int index, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;
    const auto entry = res_manager->GetAssetRegistry().VisibleCatalogAt(static_cast<size_t>(index));
    return ctx->allocateString(entry.key.c_str(), entry.key.size(), at);
}

char* CatalogEntryKindAt(int index, das::Context* ctx, LineInfoArg* at) {
    auto* res_manager = GetResourceManager(ctx);
    if (!res_manager)
        return nullptr;
    const auto entry = res_manager->GetAssetRegistry().VisibleCatalogAt(static_cast<size_t>(index));
    return ctx->allocateString(entry.kind.c_str(), entry.kind.size(), at);
}

class Module_Resources : public das::Module {
public:
    Module_Resources() : Module("tryResources") {
        ModuleLibrary lib(this);
        lib.addBuiltInModule();

        addAnnotation(new das::DummyTypeAnnotation("TryMesh", "tryengine::graphics::Mesh",
                                                   sizeof(tryengine::graphics::Mesh),
                                                   alignof(tryengine::graphics::Mesh)));

        addAnnotation(new das::DummyTypeAnnotation("TryMat", "tryengine::graphics::Material",
                                                   sizeof(tryengine::graphics::Material),
                                                   alignof(tryengine::graphics::Material)));

        addAnnotation(new das::DummyTypeAnnotation("TryHeightmap", "tryengine::graphics::Heightmap",
                                                   sizeof(tryengine::graphics::Heightmap),
                                                   alignof(tryengine::graphics::Heightmap)));

        addEnumeration(new EnumerationContentDependencyKind());

        das::addExtern<DAS_BIND_FUN(RequestLoadMaterial)>(*this, lib, "RequestLoadMaterial",
                                                          das::SideEffects::accessGlobal, "RequestLoadMaterial");

        das::addExtern<DAS_BIND_FUN(RequestLoadMesh)>(*this, lib, "RequestLoadMesh", das::SideEffects::accessGlobal,
                                                      "RequestLoadMesh");

        das::addExtern<DAS_BIND_FUN(RequestLoadTexture)>(*this, lib, "RequestLoadTexture",
                                                         das::SideEffects::accessGlobal, "RequestLoadTexture");

        das::addExtern<DAS_BIND_FUN(RequestLoadFont)>(*this, lib, "RequestLoadFont", das::SideEffects::accessGlobal,
                                                      "RequestLoadFont");

        das::addExtern<DAS_BIND_FUN(ResourceIsReadyTexture)>(*this, lib, "ResourceIsReadyTexture",
                                                             das::SideEffects::accessGlobal, "ResourceIsReadyTexture");

        das::addExtern<DAS_BIND_FUN(ResourceIsReadyFont)>(*this, lib, "ResourceIsReadyFont",
                                                          das::SideEffects::accessGlobal, "ResourceIsReadyFont");

        das::addExtern<DAS_BIND_FUN(ResourceIsFailedTexture)>(
            *this, lib, "ResourceIsFailedTexture", das::SideEffects::accessGlobal, "ResourceIsFailedTexture");

        das::addExtern<DAS_BIND_FUN(ResourceIsFailedFont)>(*this, lib, "ResourceIsFailedFont",
                                                           das::SideEffects::accessGlobal, "ResourceIsFailedFont");

        das::addExtern<DAS_BIND_FUN(HoldMeshResource)>(*this, lib, "HoldMeshResource", das::SideEffects::accessGlobal,
                                                       "HoldMeshResource");

        das::addExtern<DAS_BIND_FUN(HoldMaterialResource)>(*this, lib, "HoldMaterialResource",
                                                           das::SideEffects::accessGlobal, "HoldMaterialResource");

        das::addExtern<DAS_BIND_FUN(ReleaseTextureResource)>(*this, lib, "ReleaseTextureResource",
                                                             das::SideEffects::accessGlobal, "ReleaseTextureResource");

        das::addExtern<DAS_BIND_FUN(ReleaseFontResource)>(*this, lib, "ReleaseFontResource",
                                                          das::SideEffects::accessGlobal, "ReleaseFontResource");

        das::addExtern<DAS_BIND_FUN(ParseAssetGuid)>(*this, lib, "ParseAssetGuid", das::SideEffects::none,
                                                     "ParseAssetGuid");

        das::addExtern<DAS_BIND_FUN(ResourceIsReadyMaterial)>(
            *this, lib, "ResourceIsReadyMaterial", das::SideEffects::accessGlobal, "ResourceIsReadyMaterial");

        das::addExtern<DAS_BIND_FUN(ResourceIsReadyMesh)>(*this, lib, "ResourceIsReadyMesh",
                                                          das::SideEffects::accessGlobal, "ResourceIsReadyMesh");

        das::addExtern<DAS_BIND_FUN(ResourceIsFailedMaterial)>(
            *this, lib, "ResourceIsFailedMaterial", das::SideEffects::accessGlobal, "ResourceIsFailedMaterial");

        das::addExtern<DAS_BIND_FUN(ResourceIsFailedMesh)>(*this, lib, "ResourceIsFailedMesh",
                                                           das::SideEffects::accessGlobal, "ResourceIsFailedMesh");

        das::addExtern<DAS_BIND_FUN(ReleaseMaterialResource)>(
            *this, lib, "ReleaseMaterialResource", das::SideEffects::accessGlobal, "ReleaseMaterialResource");

        das::addExtern<DAS_BIND_FUN(ReleaseMeshResource)>(*this, lib, "ReleaseMeshResource",
                                                          das::SideEffects::accessGlobal, "ReleaseMeshResource");

        das::addExtern<DAS_BIND_FUN(GetMeshPointer)>(*this, lib, "GetMeshPointer", das::SideEffects::accessGlobal,
                                                     "GetMeshPointer");

        das::addExtern<DAS_BIND_FUN(MeshDefaultMaterial)>(*this, lib, "MeshDefaultMaterial",
                                                          das::SideEffects::accessGlobal, "MeshDefaultMaterial");
        das::addExtern<DAS_BIND_FUN(GetMeshBoundsMin)>(*this, lib, "GetMeshBoundsMin", das::SideEffects::accessGlobal,
                                                       "GetMeshBoundsMin");
        das::addExtern<DAS_BIND_FUN(GetMeshBoundsMax)>(*this, lib, "GetMeshBoundsMax", das::SideEffects::accessGlobal,
                                                       "GetMeshBoundsMax");

        das::addExtern<DAS_BIND_FUN(GetMaterialPointer)>(*this, lib, "GetMaterialPointer",
                                                         das::SideEffects::accessGlobal, "GetMaterialPointer");

        das::addExtern<DAS_BIND_FUN(RequestLoadHeightmap)>(*this, lib, "RequestLoadHeightmap",
                                                           das::SideEffects::accessGlobal, "RequestLoadHeightmap");
        das::addExtern<DAS_BIND_FUN(ResourceIsReadyHeightmap)>(
            *this, lib, "ResourceIsReadyHeightmap", das::SideEffects::accessGlobal, "ResourceIsReadyHeightmap");
        das::addExtern<DAS_BIND_FUN(ResourceIsFailedHeightmap)>(
            *this, lib, "ResourceIsFailedHeightmap", das::SideEffects::accessGlobal, "ResourceIsFailedHeightmap");
        das::addExtern<DAS_BIND_FUN(HoldHeightmapResource)>(*this, lib, "HoldHeightmapResource",
                                                            das::SideEffects::accessGlobal, "HoldHeightmapResource");
        das::addExtern<DAS_BIND_FUN(ReleaseHeightmapResource)>(
            *this, lib, "ReleaseHeightmapResource", das::SideEffects::accessGlobal, "ReleaseHeightmapResource");
        das::addExtern<DAS_BIND_FUN(GetHeightmapPointer)>(*this, lib, "GetHeightmapPointer",
                                                          das::SideEffects::accessGlobal, "GetHeightmapPointer");
        das::addExtern<DAS_BIND_FUN(HeightmapWidth)>(*this, lib, "HeightmapWidth", das::SideEffects::none,
                                                     "HeightmapWidth");
        das::addExtern<DAS_BIND_FUN(HeightmapHeight)>(*this, lib, "HeightmapHeight", das::SideEffects::none,
                                                      "HeightmapHeight");
        das::addExtern<DAS_BIND_FUN(HeightmapSample)>(*this, lib, "HeightmapSample", das::SideEffects::none,
                                                      "HeightmapSample");
        das::addExtern<DAS_BIND_FUN(HeightmapHeightSlope)>(*this, lib, "HeightmapHeightSlope", das::SideEffects::none,
                                                           "HeightmapHeightSlope");
        das::addExtern<DAS_BIND_FUN(HeightmapRevision)>(*this, lib, "HeightmapRevision", das::SideEffects::none,
                                                        "HeightmapRevision");

        das::addExtern<DAS_BIND_FUN(CreateProceduralMesh)>(*this, lib, "CreateProceduralMesh",
                                                           das::SideEffects::accessGlobal, "CreateProceduralMesh");
        das::addExtern<DAS_BIND_FUN(CreateTerrainChunkMesh)>(*this, lib, "CreateTerrainChunkMesh",
                                                             das::SideEffects::accessGlobal, "CreateTerrainChunkMesh");
        das::addExtern<DAS_BIND_FUN(CreateTerrainSnowChunkMesh)>(
            *this, lib, "CreateTerrainSnowChunkMesh", das::SideEffects::accessGlobal, "CreateTerrainSnowChunkMesh");

        das::addExtern<DAS_BIND_FUN(ProceduralMeshKey)>(*this, lib, "ProceduralMeshKey", das::SideEffects::accessGlobal,
                                                        "ProceduralMeshKey");

        das::addExtern<DAS_BIND_FUN(WireframeEnabled)>(*this, lib, "WireframeEnabled", das::SideEffects::accessGlobal,
                                                       "WireframeEnabled");
        das::addExtern<DAS_BIND_FUN(SetWireframeEnabled)>(*this, lib, "SetWireframeEnabled",
                                                          das::SideEffects::accessGlobal, "SetWireframeEnabled");
        das::addExtern<DAS_BIND_FUN(UpscalerMode)>(*this, lib, "UpscalerMode", das::SideEffects::accessGlobal,
                                                   "UpscalerMode");
        das::addExtern<DAS_BIND_FUN(SetUpscalerMode)>(*this, lib, "SetUpscalerMode", das::SideEffects::accessGlobal,
                                                      "SetUpscalerMode");
        das::addExtern<DAS_BIND_FUN(UpscaleQualityLevel)>(*this, lib, "UpscaleQualityLevel",
                                                          das::SideEffects::accessGlobal, "UpscaleQualityLevel");
        das::addExtern<DAS_BIND_FUN(SetUpscaleQualityLevel)>(*this, lib, "SetUpscaleQualityLevel",
                                                             das::SideEffects::accessGlobal, "SetUpscaleQualityLevel");
        das::addExtern<DAS_BIND_FUN(UpscalePresetKind)>(*this, lib, "UpscalePresetKind", das::SideEffects::accessGlobal,
                                                        "UpscalePresetKind");
        das::addExtern<DAS_BIND_FUN(SetUpscalePresetKind)>(*this, lib, "SetUpscalePresetKind",
                                                           das::SideEffects::accessGlobal, "SetUpscalePresetKind");
        das::addExtern<DAS_BIND_FUN(DlssAvailable)>(*this, lib, "DlssAvailable", das::SideEffects::accessGlobal,
                                                    "DlssAvailable");
        // Support, not the toggle: the sun's shadow path is chosen by the scene and a scene
        // without the ray query has to know maps are the only option.
        das::addExtern<DAS_BIND_FUN(RayTracingAvailable)>(*this, lib, "RayTracingAvailable",
                                                          das::SideEffects::accessGlobal, "RayTracingAvailable");
        das::addExtern<DAS_BIND_FUN(RayTraceEnabled)>(*this, lib, "RayTraceEnabled", das::SideEffects::accessGlobal,
                                                      "RayTraceEnabled");
        das::addExtern<DAS_BIND_FUN(SetRayTraceAccumulateEnabled)>(
            *this, lib, "SetRayTraceAccumulateEnabled", das::SideEffects::accessGlobal, "SetRayTraceAccumulateEnabled");
        das::addExtern<DAS_BIND_FUN(RayTraceAccumulateEnabled)>(
            *this, lib, "RayTraceAccumulateEnabled", das::SideEffects::accessGlobal, "RayTraceAccumulateEnabled");
        das::addExtern<DAS_BIND_FUN(RayTraceSamples)>(*this, lib, "RayTraceSamples", das::SideEffects::accessGlobal,
                                                      "RayTraceSamples");
        das::addExtern<DAS_BIND_FUN(SetRayTraceSamples)>(*this, lib, "SetRayTraceSamples",
                                                         das::SideEffects::accessGlobal, "SetRayTraceSamples");
        das::addExtern<DAS_BIND_FUN(SetRayTraceEnabled)>(*this, lib, "SetRayTraceEnabled",
                                                         das::SideEffects::accessGlobal, "SetRayTraceEnabled");

        das::addExtern<DAS_BIND_FUN(GetMeshAttributeFlags)>(*this, lib, "GetMeshAttributeFlags",
                                                            das::SideEffects::accessGlobal, "GetMeshAttributeFlags");

        das::addExtern<DAS_BIND_FUN(DescribeMeshAttributes)>(*this, lib, "DescribeMeshAttributes",
                                                             das::SideEffects::accessGlobal, "DescribeMeshAttributes");

        das::addExtern<DAS_BIND_FUN(GetMaterialSchema)>(*this, lib, "GetMaterialSchema", das::SideEffects::accessGlobal,
                                                        "GetMaterialSchema");

        das::addExtern<DAS_BIND_FUN(GetShaderRequiredAttributes)>(
            *this, lib, "GetShaderRequiredAttributes", das::SideEffects::accessGlobal, "GetShaderRequiredAttributes");

        das::addExtern<DAS_BIND_FUN(UiTextureMaterial)>(*this, lib, "UiTextureMaterial", das::SideEffects::accessGlobal,
                                                        "UiTextureMaterial");

        das::addExtern<DAS_BIND_FUN(UiFontMaterial)>(*this, lib, "UiFontMaterial", das::SideEffects::accessGlobal,
                                                     "UiFontMaterial");

        das::addExtern<DAS_BIND_FUN(ResolveAssetRef)>(*this, lib, "ResolveAssetRef", das::SideEffects::accessGlobal,
                                                      "ResolveAssetRef");

        das::addExtern<DAS_BIND_FUN(AssetRefOf)>(*this, lib, "AssetRefOf", das::SideEffects::accessGlobal,
                                                 "AssetRefOf");

        das::addExtern<DAS_BIND_FUN(AssetPathOf)>(*this, lib, "AssetPathOf", das::SideEffects::accessGlobal,
                                                  "AssetPathOf");

        das::addExtern<DAS_BIND_FUN(IsImportedAsset)>(*this, lib, "IsImportedAsset", das::SideEffects::accessGlobal,
                                                      "IsImportedAsset");

        das::addExtern<DAS_BIND_FUN(ResolveAssetPath)>(*this, lib, "ResolveAssetPath", das::SideEffects::accessGlobal,
                                                       "ResolveAssetPath");

        das::addExtern<DAS_BIND_FUN(CatalogResolve)>(*this, lib, "CatalogResolve", das::SideEffects::accessGlobal,
                                                     "CatalogResolve");
        das::addExtern<DAS_BIND_FUN(CatalogHas)>(*this, lib, "CatalogHas", das::SideEffects::accessGlobal,
                                                 "CatalogHas");
        das::addExtern<DAS_BIND_FUN(CatalogKindOf)>(*this, lib, "CatalogKindOf", das::SideEffects::accessGlobal,
                                                    "CatalogKindOf");
        das::addExtern<DAS_BIND_FUN(MountAssetBundle)>(*this, lib, "MountAssetBundle", das::SideEffects::accessGlobal,
                                                       "MountAssetBundle");
        das::addExtern<DAS_BIND_FUN(CatalogEntryCount)>(*this, lib, "CatalogEntryCount", das::SideEffects::accessGlobal,
                                                        "CatalogEntryCount");
        das::addExtern<DAS_BIND_FUN(CatalogEntryIdAt)>(*this, lib, "CatalogEntryIdAt", das::SideEffects::accessGlobal,
                                                       "CatalogEntryIdAt");
        das::addExtern<DAS_BIND_FUN(CatalogEntryKeyAt)>(*this, lib, "CatalogEntryKeyAt", das::SideEffects::accessGlobal,
                                                        "CatalogEntryKeyAt");
        das::addExtern<DAS_BIND_FUN(CatalogEntryKindAt)>(*this, lib, "CatalogEntryKindAt",
                                                         das::SideEffects::accessGlobal, "CatalogEntryKindAt");

        das::addExtern<DAS_BIND_FUN(RegisterAssetPath)>(*this, lib, "RegisterAssetPath", das::SideEffects::accessGlobal,
                                                        "RegisterAssetPath");

        das::addExtern<DAS_BIND_FUN(RegisterContentDependencyField)>(*this, lib, "RegisterContentDependencyField",
                                                                     das::SideEffects::accessGlobal,
                                                                     "RegisterContentDependencyField");

        das::addExtern<DAS_BIND_FUN(RequestLoadText)>(*this, lib, "RequestLoadText", das::SideEffects::accessGlobal,
                                                      "RequestLoadText");

        das::addExtern<DAS_BIND_FUN(TextRequestIsReady)>(*this, lib, "TextRequestIsReady",
                                                         das::SideEffects::accessGlobal, "TextRequestIsReady");

        das::addExtern<DAS_BIND_FUN(TextRequestIsFailed)>(*this, lib, "TextRequestIsFailed",
                                                          das::SideEffects::accessGlobal, "TextRequestIsFailed");

        das::addExtern<DAS_BIND_FUN(TakeAssetText)>(*this, lib, "TakeAssetText", das::SideEffects::accessGlobal,
                                                    "TakeAssetText");

        das::addExtern<DAS_BIND_FUN(TakeAssetBytes), das::SimNode_ExtFuncCallAndCopyOrMove>(
            *this, lib, "TakeAssetBytes", das::SideEffects::accessGlobal, "TakeAssetBytes");

        das::addExtern<DAS_BIND_FUN(CancelTextRequest)>(*this, lib, "CancelTextRequest", das::SideEffects::accessGlobal,
                                                        "CancelTextRequest");

        verifyAotReady();
    }
};

REGISTER_DYN_MODULE(Module_Resources, Module_Resources);
REGISTER_MODULE(Module_Resources);
