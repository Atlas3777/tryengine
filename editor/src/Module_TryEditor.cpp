#include <cstring>
#include <daScript/daScript.h>
#include <imgui.h>
#include <thread>

#include "editor/AssetExt.hpp"
#include "editor/AssetPipeline.hpp"
#include "editor/BuildSystem.hpp"
#include "editor/ScriptReload.hpp"
#include "editor/TryEditorContext.hpp"
#include "editor/import/GltfUpAxis.hpp"
#include "editor/meta/AssetMetaHeader.hpp"
#include "editor/render/EditorRender.hpp"
#include "editor/render/ImGuiPass.hpp"
#include "engine/core/ScriptBuildSystem.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/core/strings/Hash.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/loaders/MaterialLoader.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/platform/Directory.hpp"
#include "engine/resources/AssetTypes.hpp"
#include "engine/resources/AsyncFileManager.hpp"
#include "engine/resources/ContentAssets.hpp"
#include "engine/resources/ResourceManager.hpp"

// Биндинг домена дерева — ДО using namespace das (иначе коллизии имён)
DAS_BASE_BIND_ENUM(tryeditor::StorageDomain, StorageDomain, Engine, Game, Content, Data, EngineShaders, GameShaders,
                   Editor)

// Ось импорта glTF. Имя значения — это то, что пишется в `.meta` (`string(enum)` в daslang) и
// что показывает комбо панели Import Settings: форма перебирает значения через `each(t)`.
DAS_BASE_BIND_ENUM(tryeditor::GltfUpAxis, GltfUpAxis, Y, Z, X)

using UiFolderVector = eastl::vector<tryeditor::UiFolder>;
using UiFileVector = eastl::vector<tryeditor::UiFile>;
using Uint32Vector = eastl::vector<uint32_t>;

MAKE_TYPE_FACTORY(AssetItem, tryeditor::UiFile);
MAKE_TYPE_FACTORY(UiFolder, tryeditor::UiFolder);

MAKE_TYPE_FACTORY(UiFolderVector, UiFolderVector);
MAKE_TYPE_FACTORY(UiFileVector, UiFileVector);
MAKE_TYPE_FACTORY(Uint32Vector, Uint32Vector);

const UiFolderVector& GetFolders(tryeditor::StorageDomain domain, das::Context* ctx) {
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().GetFolders(domain);
}

// Ревизия дерева: daslang кеширует по ней результаты обхода ("все .mat в data").
uint64_t GetTreeRevision(tryeditor::StorageDomain domain, das::Context* ctx) {
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().GetTreeRevision(domain);
}

// Полная пересборка всех деревьев из диска. Пока файлового вотчера нет, это единственный
// способ увидеть новые файлы; вызывается из UI.
void RebuildAssetTrees(das::Context* ctx) {
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    try_ctx->editor.GetAssetSourceDatabase().RebuildTrees();
}

// Файл, который редактор только что записал: uid и узел дерева появляются сразу. Путь
// repo-relative; для импортируемого файла рядом уже должна лежать его .meta.
uint64_t RegisterCreatedAsset(const char* path, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return 0;
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().RegisterCreatedAsset(eastl::string_view(path, std::strlen(path)));
}

// Новый heightmap: ровный 16-битный PNG плюс .meta и импорт. Guid возвращается сразу.
uint64_t CreateHeightmapAsset(const char* path, uint32_t width, uint32_t height, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return 0;
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    return try_ctx->editor.GetAssetSourceDatabase().CreateHeightmapAsset(eastl::string_view(path, std::strlen(path)),
                                                                         width, height, file_manager);
}

//! Heightmap из сгенерированного поля: алгоритм живёт в скрипте, C++ только кодирует
//! нормированные отсчёты в тот же 16-битный PNG + .meta + импорт, что и ровная карта.
uint64_t CreateHeightmapAssetFromHeights(const char* path, uint32_t width, uint32_t height,
                                         const das::TArray<float>& heights, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return 0;
    if (heights.size != static_cast<uint32_t>(width * height) || heights.data == nullptr) {
        LogError(LogCategory::Importer, "heightmap data is invalid: {} samples for {}x{}", heights.size, width, height);
        return 0;
    }
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    const auto* samples = reinterpret_cast<const float*>(heights.data);
    return try_ctx->editor.GetAssetSourceDatabase().CreateHeightmapAsset(eastl::string_view(path, std::strlen(path)),
                                                                         width, height, file_manager, samples);
}

// Файловые операции Asset Browser: путь repo-relative, дерево и реестр обновляет конвейер.
bool AssetCreateFolder(const char* path, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return false;
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().CreateAssetFolder(eastl::string_view(path, std::strlen(path)));
}

bool AssetMovePath(const char* old_path, const char* new_path, das::Context* ctx) {
    if (!ctx || !old_path || !*old_path || !new_path || !*new_path)
        return false;
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().MoveAssetPath(eastl::string_view(old_path, std::strlen(old_path)),
                                                                  eastl::string_view(new_path, std::strlen(new_path)));
}

bool AssetCopyPath(const char* old_path, const char* new_path, das::Context* ctx) {
    if (!ctx || !old_path || !*old_path || !new_path || !*new_path)
        return false;
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    return try_ctx->editor.GetAssetSourceDatabase().CopyAssetPath(eastl::string_view(old_path, std::strlen(old_path)),
                                                                  eastl::string_view(new_path, std::strlen(new_path)),
                                                                  file_manager);
}

bool AssetDeletePath(const char* path, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return false;
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx->editor.GetAssetSourceDatabase().DeleteAssetPath(eastl::string_view(path, std::strlen(path)));
}

// Импортируемый исходник, который только что записал скрипт: .meta с новым guid, узел
// дерева сразу, артефакт — когда фоновая задача импорта закончит.
uint64_t CreateImportedAsset(const char* path, das::Context* ctx) {
    if (!ctx || !path || !*path)
        return 0;
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    return try_ctx->editor.GetAssetSourceDatabase().CreateImportedAsset(eastl::string_view(path, std::strlen(path)),
                                                                        file_manager);
}

// Обёртки файловой системы для скриптов. Это единственная точка, где daslang говорит с
// диском: путь, чтение, запись и проверки идут через платформенный слой, поэтому сюда же
// позже встанет уведомление fanotify/ReadDirectoryChangesW без правки панелей.
bool AssetPathExists(const char* path) {
    if (!path || !*path)
        return false;
    return tryengine::filesystem::PathExists(eastl::string_view(path, std::strlen(path)));
}

bool AssetPathIsDir(const char* path) {
    if (!path || !*path)
        return false;
    return tryengine::filesystem::IsDirectory(eastl::string_view(path, std::strlen(path)));
}

bool AssetWriteText(const char* path, const char* text) {
    if (!path || !*path || !text)
        return false;
    return tryengine::filesystem::WriteFile(eastl::string_view(path, std::strlen(path)),
                                            eastl::string_view(text, std::strlen(text)));
}

char* AssetReadText(const char* path, das::Context* ctx, das::LineInfoArg* at) {
    if (!ctx)
        return nullptr;
    if (!path || !*path)
        return ctx->allocateString("", 0, at);
    eastl::vector<uint8_t> bytes;
    if (!tryengine::filesystem::ReadFile(eastl::string_view(path, std::strlen(path)), bytes))
        return ctx->allocateString("", 0, at);
    return ctx->allocateString(reinterpret_cast<const char*>(bytes.data()), static_cast<uint32_t>(bytes.size()), at);
}

// Ключ расширения (8 байт) — тот же, что лежит в узле дерева: скрипт ищет файлы по типу,
// не трогая строки.
uint64_t AssetExtKey(const char* name) {
    return tryeditor::ExtKey(name ? eastl::string_view(name) : eastl::string_view());
}

namespace {

// Читает файл целиком; false — файла нет или он пуст. Мета-файлы маленькие, но чтение
// идёт через платформенный слой, как и остальные файловые операции редактора.
bool ReadWholeFile(const eastl::string& path, eastl::vector<uint8_t>& out) {
    if (!tryengine::filesystem::ReadFile(eastl::string_view(path.data(), path.size()), out))
        return false;
    return !out.empty();
}

}  // namespace

void CreateBuild(const char* build_path, das::Context* ctx) {
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !build_path || !*build_path) {
        LogError("CreateBuild: invalid context or path");
        return;
    }
    auto& build_system = try_ctx->engine.Get<tryeditor::BuildSystem>();
    LogInfo("CreateBuild CPP");
    // The schema lives in the scripts; the build worker runs in C++, so take the immutable
    // snapshot on this thread before handing the job over.
    tryengine::async::RunAndForget(
        tryengine::async::ThreadPool(),
        build_system.Build(build_path, tryengine::resources::SnapshotContentDependencySchema()));
}

// Редактор не монтирует паки: loose-бандлы разбирает C++ из `game/bundles/*.bundle` и
// регистрирует в том же каталоге, что и `PakManager` в игре. Имена становятся видимыми,
// когда загрузчик зовёт `MountBundle`; отдельного «редакторского» пути резолва нет.
void ReloadLooseBundles(das::Context* ctx) {
    auto try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (try_ctx)
        try_ctx->engine.Get<tryeditor::BuildSystem>().RegisterLooseBundles();
}

namespace {

// Строки окна бандлов — по одной на строку: в daslang приходит один `string` и режется
// `split`. Так список файлов не требует отдельного array-типа в биндинге.
eastl::string JoinLines(const eastl::vector<eastl::string>& lines) {
    eastl::string out;
    for (const eastl::string& line : lines) {
        if (!out.empty())
            out += '\n';
        out += line;
    }
    return out;
}

}  // namespace

// Имена бандлов для окна: без расширения, потому что имя бандла — это и имя пака, а не путь.
char* ListBundleNames(das::Context* ctx, das::LineInfoArg* at) {
    const eastl::string joined = JoinLines(tryeditor::BuildSystem::ListBundles());
    if (!ctx)
        return nullptr;
    return ctx->allocateString(joined.c_str(), joined.size(), at);
}

// `.uid` рядом с бандлом: файл зарегистрировали как контент, а у бандла нет идентичности.
char* BundleUidConflicts(das::Context* ctx, das::LineInfoArg* at) {
    eastl::vector<eastl::string> uid_conflicts;
    tryeditor::BuildSystem::ListBundles(&uid_conflicts);
    if (!ctx)
        return nullptr;
    const eastl::string joined = JoinLines(uid_conflicts);
    return ctx->allocateString(joined.c_str(), joined.size(), at);
}

char* LoadBundleText(const char* name, das::Context* ctx, das::LineInfoArg* at) {
    if (!ctx || !name || !*name)
        return nullptr;
    eastl::string text;
    if (!tryeditor::BuildSystem::ReadBundleText(eastl::string_view(name), text))
        return nullptr;
    return ctx->allocateString(text.c_str(), text.size(), at);
}

bool SaveBundleText(const char* name, const char* text) {
    if (!name || !*name || !text)
        return false;
    return tryeditor::BuildSystem::WriteBundleText(eastl::string_view(name), eastl::string_view(text));
}

namespace {

void WaitForFileHandle(tryengine::resources::AsyncFileManager& file_manager, tryengine::resources::FileHandle& handle) {
    file_manager.Submit();
    while (!handle.IsReady() && !handle.IsFailed()) {
        file_manager.Pull();
        file_manager.Submit();
        std::this_thread::yield();
    }
}

}  // namespace

bool BuildScriptPak(const char* entry_path, const char* output_path, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !entry_path || !output_path) {
        LogError("BuildScriptPak: invalid context or path");
        return false;
    }

    auto* build_system = try_ctx->engine.TryGet<tryengine::core::ScriptBuildSystem>();
    if (!build_system) {
        LogError("BuildScriptPak: ScriptBuildSystem is not registered");
        return false;
    }

    auto bytes = build_system->BuildPak(entry_path);
    if (!bytes.has_value()) {
        LogError("BuildScriptPak: failed to build '{}'", entry_path);
        return false;
    }

    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    auto handle =
        file_manager.WriteChunkAsyncCopy(output_path, eastl::span<const uint8_t>(bytes->data(), bytes->size()));
    if (!handle.IsValid()) {
        LogError("BuildScriptPak: failed to start writing '{}'", output_path);
        return false;
    }

    WaitForFileHandle(file_manager, handle);
    if (handle.IsFailed()) {
        LogError("BuildScriptPak: write failed for '{}'", output_path);
        return false;
    }

    LogInfo(LogCategory::Script, "script_pak built: {}", output_path);
    return true;
}

//! Разрешает Play только когда текущее поколение скриптов работает и последняя
//! компиляция не закончилась ошибкой. После неудачной перезагрузки старый контекст жив
//! (редактор продолжает работать), но запускать на нём игру нельзя.
bool ScriptsHealthy(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return false;
    auto* scripts = try_ctx->engine.TryGet<tryengine::core::ScriptSystem>();
    return scripts != nullptr && scripts->IsReady() && !scripts->HasCompileError();
}

bool TestCompileScriptPak(const das::TArray<uint8_t>& data, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx) {
        LogError("TestCompileScriptPak: invalid context");
        return false;
    }

    auto* build_system = try_ctx->engine.TryGet<tryengine::core::ScriptBuildSystem>();
    if (!build_system) {
        LogError("TestCompileScriptPak: ScriptBuildSystem is not registered");
        return false;
    }

    const auto* bytes = reinterpret_cast<const uint8_t*>(data.data);
    const auto result = build_system->TestCompile(eastl::span<const uint8_t>(bytes, data.size));
    if (!result.has_value()) {
        LogError("TestCompileScriptPak: test compilation failed");
        return false;
    }
    return true;
}

// Регистрирует .mat-файл как авторитетный ресурс: у материала нет .meta/GUID, его id —
// PathId(путь). Файл уже зарегистрирован сканером деревьев; ResolvePath — обычный путь,
// RegisterAuthoritative остаётся запасным для файла, появившегося после сканирования.
uint64_t RegisterMaterialFile(const char* path, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !path || !*path)
        return 0;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager) {
        LogError("Resource Manager not found");
        return 0;
    }

    auto& registry = res_manager->GetAssetRegistry();
    const auto resolved = registry.ResolvePath(path);
    const uint64_t id = resolved.has_value() ? *resolved : registry.RegisterAuthoritative(path);
    res_manager->RequestLoad<tryengine::graphics::Material>(id);
    return id;
}

// Перечитывает .mat после сохранения: старый ресурс уходит в отставку, по тому же
// id создаётся новый.
uint64_t ReloadMaterialFile(const char* path, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !path || !*path)
        return 0;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager) {
        LogError("Resource Manager not found");
        return 0;
    }

    auto& registry = res_manager->GetAssetRegistry();
    const auto resolved = registry.ResolvePath(path);
    const uint64_t id = resolved.has_value() ? *resolved : registry.RegisterAuthoritative(path);
    res_manager->Invalidate<tryengine::graphics::Material>(id);
    res_manager->RequestLoad<tryengine::graphics::Material>(id);
    return id;
}

// Undo/Redo материала хранит ConfigFormat-текст снимка: применяет его к живому материалу
// разом (UBO и привязки текстур), без пересоздания GPU-ресурсов и без записи файла.
bool ApplyMaterialConfigText(uint64_t material_guid, const char* text, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !material_guid || !text)
        return false;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return false;

    const auto* bytes = reinterpret_cast<const uint8_t*>(text);
    const auto config = tryengine::graphics::ParseMaterialConfig(eastl::span<const uint8_t>(bytes, std::strlen(text)));
    if (!config.has_value()) {
        LogWarn("ApplyMaterialConfigText: {}", config.error());
        return false;
    }

    return tryengine::graphics::ApplyMaterialConfigLive(*res_manager, material_guid, *config);
}

// Атрибуты меша, которые требует материал: читает .mat, находит шейдер и отдаёт маску из
// его рефлексии. UINT32_MAX — шейдер ещё не загружен (запрос поставлен), решать «совместим
// ли» пока нельзя; редактор такие материалы не прячет.
uint32_t GetMaterialFileAttributes(const char* mat_path, das::Context* ctx) {
    if (!mat_path || !*mat_path || !ctx)
        return 0xFFFFFFFFu;

    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto* res_manager = try_ctx ? try_ctx->engine.TryGet<tryengine::resources::ResourceManager>() : nullptr;
    if (!res_manager)
        return 0xFFFFFFFFu;

    eastl::vector<uint8_t> bytes;
    if (!ReadWholeFile(mat_path, bytes))
        return 0xFFFFFFFFu;

    const auto config =
        tryengine::graphics::ParseMaterialConfig(eastl::span<const uint8_t>(bytes.data(), bytes.size()));
    if (!config.has_value())
        return 0xFFFFFFFFu;

    auto* shader = res_manager->GetPointerExplicit<tryengine::graphics::Shader>(config->shader);
    if (!shader) {
        // Шейдер нужен только для фильтрации; просим его асинхронно и в этом кадре считаем
        // совместимость неизвестной. IsLoading не даёт повторным кадрам растить refcount.
        if (!res_manager->IsLoading<tryengine::graphics::Shader>(config->shader) &&
            !res_manager->IsFailed<tryengine::graphics::Shader>(config->shader)) {
            res_manager->RequestLoad<tryengine::graphics::Shader>(config->shader);
        }
        return 0xFFFFFFFFu;
    }
    return shader->reflection.required_attributes;
}

// Путь loose-файла по его id. Для артефактов (glTF-суб-ассеты) путь ведёт в artifacts,
// у авторитетных файлов — в game/data; по пути редактор решает, можно ли материал править.
char* GetAssetFilePath(uint64_t guid, das::Context* ctx, das::LineInfoArg* at) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return nullptr;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return nullptr;

    const auto location = res_manager->GetAssetRegistry().GetAssetLocation(guid);
    if (!location.has_value())
        return nullptr;
    const auto* loose = eastl::get_if<tryengine::resources::LooseFileLocation>(&*location);
    if (!loose)
        return nullptr;
    return ctx->allocateString(loose->path.c_str(), static_cast<uint32_t>(loose->path.size()), at);
}

// Содержимое .meta как текст: панель Import Settings даёт его править. nullptr — меты нет
// (content/data) или файл не читается.
char* ReadAssetMeta(const char* asset_path, das::Context* ctx, das::LineInfoArg* at) {
    if (!asset_path || !*asset_path || !ctx)
        return nullptr;

    eastl::string meta_path(asset_path);
    meta_path.append(".meta");

    eastl::vector<uint8_t> bytes;
    if (!ReadWholeFile(meta_path, bytes))
        return nullptr;
    return ctx->allocateString(reinterpret_cast<const char*>(bytes.data()), static_cast<uint32_t>(bytes.size()), at);
}

// Запись отредактированной меты. Возвращает текст ошибки (пустая строка — успех).
// Идентичность ассета — guid и importer_type — менять нельзя: на guid ссылаются материалы,
// сцены и пак. Настройки проверяются кодеком самого импортёра, иначе ошибка в .meta
// привела бы к fallback на default-мету с новым guid и потере ссылок.
char* SaveAssetMeta(const char* asset_path, const char* text, das::Context* ctx, das::LineInfoArg* at) {
    if (!ctx)
        return nullptr;
    auto fail = [&](const char* message) {
        return ctx->allocateString(message, static_cast<uint32_t>(std::strlen(message)), at);
    };
    if (!asset_path || !*asset_path || !text || !ctx)
        return fail("invalid path or text");

    eastl::string meta_path(asset_path);
    meta_path.append(".meta");

    eastl::vector<uint8_t> old_bytes;
    if (!ReadWholeFile(meta_path, old_bytes))
        return fail("no .meta file for this asset");

    const auto old_header = tryeditor::ParseMetaHeader(eastl::span<const uint8_t>(old_bytes.data(), old_bytes.size()));
    if (!old_header.has_value()) {
        old_header.error().Discard();
        return fail("current .meta does not parse");
    }

    const eastl::span<const uint8_t> new_bytes(reinterpret_cast<const uint8_t*>(text), std::strlen(text));
    const auto new_header = tryeditor::ParseMetaHeader(new_bytes);
    if (!new_header.has_value()) {
        new_header.error().Discard();
        return fail("edited .meta is not valid ConfigFormat with a header");
    }

    if (new_header->guid != old_header->guid)
        return fail("guid is the asset identity and cannot be changed");
    if (new_header->importer_type != old_header->importer_type)
        return fail("importer_type is the asset identity and cannot be changed");
    if (new_header->sub_assets != old_header->sub_assets)
        return fail("sub_assets are generated by the importer and cannot be edited by hand");

    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return fail("editor context required");
    auto* importer =
        try_ctx->editor.GetAssetSourceDatabase().GetImportSystem().GetImporterByName(new_header->importer_type);
    if (!importer)
        return fail("no importer registered for this asset type");
    if (!importer->ValidateMeta(new_bytes))
        return fail("settings do not match the importer schema");

    if (!tryengine::filesystem::WriteFile(eastl::string_view(meta_path.data(), meta_path.size()),
                                          eastl::string_view(text, std::strlen(text))))
        return fail("cannot write .meta");

    return fail("");
}

// Явный переимпорт одного ассета из редактора. Асинхронный: панель не ждёт, а событие
// приходит через AssetPipeline::ReimportGeneration().
bool RequestReimport(const char* asset_path, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !asset_path || !*asset_path)
        return false;
    auto& file_manager = try_ctx->engine.Get<tryengine::resources::AsyncFileManager>();
    return try_ctx->editor.GetAssetSourceDatabase().RequestReimport(eastl::string_view(asset_path), file_manager);
}

uint64_t AssetReimportGeneration(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx ? try_ctx->editor.GetAssetSourceDatabase().ReimportGeneration() : 0ul;
}

// Авторский путь импортируемого ассета (для показа человеку). У авторитетных файлов он
// совпадает с GetAssetFilePath; у импортируемых — это исходник, а не artifacts/runtime/...
char* GetAssetSourcePath(uint64_t guid, das::Context* ctx, das::LineInfoArg* at) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || guid == 0)
        return nullptr;
    const eastl::string path = try_ctx->editor.GetAssetSourceDatabase().SourcePathOf(guid);
    if (path.empty())
        return nullptr;
    return ctx->allocateString(path.c_str(), path.size(), at);
}

namespace {

// Дескриптор ImGui для уже загруженной картинки: общий путь для превью текстуры и атласа
// шрифта. Наборы выдаёт ImGuiPass из своего пула и держит не больше 16 превью, поэтому
// панель рисует один ассет за кадр, а не список миниатюр.
void* PreviewTextureDescriptor(tryeditor::TryEditorContext& try_ctx, uint64_t guid, VkImageView view,
                               VkSampler sampler) {
    if (view == VK_NULL_HANDLE)
        return nullptr;
    if (!try_ctx.engine.TryGet<tryeditor::EditorRender>())
        return nullptr;
    auto* pass = try_ctx.engine.Get<tryengine::graphics::RenderGraph>().Get<tryeditor::ImGuiPass>(
        tryeditor::EditorRender::kEditorScope);
    if (!pass)
        return nullptr;
    return reinterpret_cast<void*>(pass->GetAssetTexture(guid, view, sampler));
}

}  // namespace

// Дескриптор ImGui для превью текстуры-ассета. 0 — текстура ещё не загружена (запрос
// поставлен). Превью нужно панели материала и Import Settings: guid в поле textures или
// в .meta — не то, что человек может проверить глазами.
void* GetTexturePreview(uint64_t texture_guid, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || texture_guid == 0)
        return 0;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return 0;

    auto* texture = res_manager->GetPointerExplicit<tryengine::graphics::TextureSampler>(texture_guid);
    if (!texture) {
        if (!res_manager->IsLoading<tryengine::graphics::TextureSampler>(texture_guid) &&
            !res_manager->IsFailed<tryengine::graphics::TextureSampler>(texture_guid)) {
            res_manager->RequestLoad<tryengine::graphics::TextureSampler>(texture_guid);
        }
        return 0;
    }
    return PreviewTextureDescriptor(*try_ctx, texture_guid, texture->view, texture->sampler);
}

// Превью атласа шрифта: FontLoader кладёт атлас в тот же TextureSampler, поэтому рисуется
// он тем же путём, что и текстура. Атлас — результат настроек запекания (em size, padding,
// размер полотна, диапазоны), так что Import Settings видит, что получилось у FontBaker.
void* GetFontPreview(uint64_t font_guid, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || font_guid == 0)
        return 0;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return 0;

    auto* font = res_manager->GetPointerExplicit<tryengine::graphics::Font>(font_guid);
    if (!font) {
        if (!res_manager->IsLoading<tryengine::graphics::Font>(font_guid) &&
            !res_manager->IsFailed<tryengine::graphics::Font>(font_guid)) {
            res_manager->RequestLoad<tryengine::graphics::Font>(font_guid);
        }
        return 0;
    }
    return PreviewTextureDescriptor(*try_ctx, font_guid, font->atlas.view, font->atlas.sampler);
}

// Размер загруженного превью в пикселях: (0, 0), пока ресурс не готов. Панель вписывает
// картинку в свой бокс с сохранением пропорций, поэтому берёт размер у ресурса, а не у
// исходника: max_size меняет именно его.
das::int2 GetPreviewSize(uint64_t guid, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto* res_manager = try_ctx ? try_ctx->engine.TryGet<tryengine::resources::ResourceManager>() : nullptr;
    if (!res_manager || guid == 0)
        return das::int2(0, 0);

    if (auto* texture = res_manager->GetPointerExplicit<tryengine::graphics::TextureSampler>(guid))
        return das::int2(static_cast<int32_t>(texture->width), static_cast<int32_t>(texture->height));
    if (auto* font = res_manager->GetPointerExplicit<tryengine::graphics::Font>(guid))
        return das::int2(static_cast<int32_t>(font->atlas.width), static_cast<int32_t>(font->atlas.height));
    return das::int2(0, 0);
}

//! Состояние превью: 0 — ещё грузится, 1 — готово, 2 — импорт (или загрузка артефакта)
//! провалился. Панель показывает это вместо вечной надписи «loading».
int32_t GetPreviewState(uint64_t guid, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    auto* res_manager = try_ctx ? try_ctx->engine.TryGet<tryengine::resources::ResourceManager>() : nullptr;
    if (!res_manager || guid == 0)
        return 0;

    if (auto* texture = res_manager->GetPointerExplicit<tryengine::graphics::TextureSampler>(guid))
        return texture->view != VK_NULL_HANDLE ? 1 : 0;
    if (auto* font = res_manager->GetPointerExplicit<tryengine::graphics::Font>(guid))
        return font->atlas.view != VK_NULL_HANDLE ? 1 : 0;
    if (res_manager->IsFailed<tryengine::graphics::TextureSampler>(guid) ||
        res_manager->IsFailed<tryengine::graphics::Font>(guid))
        return 2;
    return 0;
}

//! Начало исходника как текст: превью шейдера, материала, сцены, префаба или бандла.
//! Читается только при выборе файла (скрипт кеширует по паре путь+serial), поэтому диск не
//! попадает в кадр. Обрезка идёт по байтам, но не разрезает символ UTF-8: превью показывает
//! ровно то, что закончилось на границе символа.
char* ReadAssetTextHead(const char* path, int32_t max_bytes, das::Context* ctx, das::LineInfoArg* at) {
    if (!ctx || !path || !*path || max_bytes <= 0)
        return nullptr;

    eastl::vector<uint8_t> bytes;
    if (!ReadWholeFile(eastl::string(path), bytes))
        return nullptr;

    size_t size = bytes.size();
    if (const void* nul = std::memchr(bytes.data(), '\0', size))
        size = static_cast<size_t>(static_cast<const uint8_t*>(nul) - bytes.data());
    if (size > static_cast<size_t>(max_bytes)) {
        size = static_cast<size_t>(max_bytes);
        // Отступить к началу последнего символа: байты продолжения — 10xxxxxx, ведущий байт
        // называет длину. Если символ не помещается целиком, он не попадает в превью.
        size_t begin = size;
        while (begin > 0 && (bytes[begin - 1] & 0xC0u) == 0x80u)
            --begin;
        if (begin > 0) {
            const uint8_t lead = bytes[begin - 1];
            const size_t length = (lead >= 0xF0u) ? 4u : (lead >= 0xE0u) ? 3u : (lead >= 0xC0u) ? 2u : 1u;
            if (begin - 1 + length > size)
                size = begin - 1;
        }
    }

    return ctx->allocateString(reinterpret_cast<const char*>(bytes.data()), static_cast<uint32_t>(size), at);
}

// Путь editor-артефакта с плоской композицией модели. Импортёр пишет его в формате
// .prefab рядом с исходным glTF-ассетом; игра этот артефакт не видит.
char* GetModelPrefabArtifactPath(const char* asset_path, uint64_t guid, das::Context* ctx, das::LineInfoArg* at) {
    if (!ctx || !asset_path || !*asset_path || guid == 0)
        return nullptr;

    const eastl::string_view path(asset_path);
    for (const tryeditor::StorageRoot& root : tryeditor::kStorageRoots) {
        if (!tryeditor::IsAssetDomain(root.domain))
            continue;

        const eastl::string_view dir(root.dir);
        if (path.size() <= dir.size())
            continue;
        if (path.substr(0, dir.size()) != dir || path[dir.size()] != '/')
            continue;

        const eastl::string artifact_path = tryengine::fmt::format(
            "{}/editor/{}/{}", root.artifacts_dir, guid, static_cast<uint32_t>(tryengine::EditorArtifactGuid::Prefab));
        return ctx->allocateString(artifact_path.c_str(), static_cast<uint32_t>(artifact_path.size()), at);
    }
    return nullptr;
}

// Live-правка материала: одно значение пишется в UBO уже загруженного Material, без
// сборки и разбора ConfigFormat. Тип проверяет C++ по рефлексии шейдера; `config_type`
// приходит из схемы поля.
template <typename T>
bool SetMaterialParamLive(uint64_t material_guid, const char* name, T value, const char* config_type,
                          das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !material_guid || !name || !config_type)
        return false;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return false;
    return tryengine::graphics::ApplyMaterialParamLive(*res_manager, material_guid, name, config_type, &value,
                                                       sizeof(T));
}

#define TRY_MATERIAL_PARAM_SETTER(NAME, TYPE, CONFIG_TYPE)                                                 \
    bool SetMaterialParam##NAME(uint64_t material_guid, const char* name, TYPE value, das::Context* ctx) { \
        return SetMaterialParamLive(material_guid, name, value, CONFIG_TYPE, ctx);                         \
    }

TRY_MATERIAL_PARAM_SETTER(F32, float, "f32")
TRY_MATERIAL_PARAM_SETTER(I32, int32_t, "i32")
TRY_MATERIAL_PARAM_SETTER(U32, uint32_t, "u32")
TRY_MATERIAL_PARAM_SETTER(I64, int64_t, "i64")
TRY_MATERIAL_PARAM_SETTER(U64, uint64_t, "u64")
TRY_MATERIAL_PARAM_SETTER(F32X2, das::float2, "f32x2")
TRY_MATERIAL_PARAM_SETTER(F32X3, das::float3, "f32x3")
TRY_MATERIAL_PARAM_SETTER(F32X4, das::float4, "f32x4")
TRY_MATERIAL_PARAM_SETTER(I32X2, das::int2, "i32x2")
TRY_MATERIAL_PARAM_SETTER(I32X3, das::int3, "i32x3")
TRY_MATERIAL_PARAM_SETTER(I32X4, das::int4, "i32x4")

// A packed u8x4 colour arrives as one word: passing `das::ubyte4` by value makes the JIT fall
// back to the interpreter for this extern (16/8-bit lattice type), and the bytes are what the
// UBO takes anyway.
bool SetMaterialParamColor(uint64_t material_guid, const char* name, uint32_t packed, das::Context* ctx) {
    return SetMaterialParamLive(material_guid, name, packed, "u8x4", ctx);
}

#undef TRY_MATERIAL_PARAM_SETTER

// Live-правка одной текстуры. id 0 снимает биндинг и возвращает дефолтную белую текстуру.
bool SetMaterialTextureLive(uint64_t material_guid, const char* name, uint64_t texture_id, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx || !material_guid || !name)
        return false;
    auto* res_manager = try_ctx->engine.TryGet<tryengine::resources::ResourceManager>();
    if (!res_manager)
        return false;
    return tryengine::graphics::ApplyMaterialTextureLive(*res_manager, material_guid, name, texture_id);
}

void* GetEditorImGuiContext() {
    return ImGui::GetCurrentContext();
}

// EditorUpdate идёт до того, как контекст ImGui кадра станет текущим; обращение к IO в этот
// момент разыменовало бы null. Горячие клавиши спрашивают это, чтобы не срабатывать в вводе.
// Именно WantTextInput, а не WantCaptureKeyboard: при включённой навигации ImGui второй
// выставлен почти всегда и глушил бы все хоткеи.
bool IsEditorTextInputActive() {
    if (ImGui::GetCurrentContext() == nullptr)
        return false;
    return ImGui::GetIO().WantTextInput;
}

//! Переключатель VSync из панели: сам по себе он не пересоздаёт swapchain, а просит
//! EditorRender сделать это в начале следующего кадра.
bool EditorIsVSync(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return false;
    return try_ctx->engine.Get<tryeditor::EditorRender>().IsVSync();
}

void EditorSetVSync(bool enabled, das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return;
    try_ctx->engine.Get<tryeditor::EditorRender>().RequestVSync(enabled);
}

bool EditorIsFullscreen(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    return try_ctx != nullptr && try_ctx->editor.IsFullscreen();
}

void EditorToggleFullscreen(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (try_ctx)
        try_ctx->editor.ToggleFullscreen();
}

// Раскладка докинга как текст `imgui.ini`. Панель на весь экран снимает её перед тем, как
// выйти из дока, и возвращает при сворачивании: это единственное описание размеров сплитов и
// порядка вкладок, а ручное пересоздание узлов потеряло бы раскладку соседних панелей.
char* SaveEditorLayout(das::Context* ctx, das::LineInfoArg* at) {
    if (ImGui::GetCurrentContext() == nullptr)
        return nullptr;
    size_t size = 0;
    const char* ini = ImGui::SaveIniSettingsToMemory(&size);
    if (ini == nullptr || size == 0)
        return nullptr;
    return ctx->allocateString(ini, static_cast<uint32_t>(size), at);
}

void LoadEditorLayout(const char* ini) {
    if (ImGui::GetCurrentContext() == nullptr)
        return;
    ImGui::LoadIniSettingsFromMemory(ini != nullptr ? ini : "");
}

void* GetEditorCameraViewImage(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return nullptr;

    auto& rg = try_ctx->engine.Get<tryengine::graphics::RenderGraph>();
    return rg.Get<tryeditor::ImGuiPass>(tryeditor::EditorRender::kEditorScope)->GetEditorViewportTexture();
}

void* GetGameCameraViewImage(das::Context* ctx) {
    auto* try_ctx = static_cast<tryeditor::TryEditorContext*>(ctx);
    if (!try_ctx)
        return nullptr;

    auto& rg = try_ctx->engine.Get<tryengine::graphics::RenderGraph>();
    return rg.Get<tryeditor::ImGuiPass>(tryeditor::EditorRender::kEditorScope)->GetGameViewportTexture();
}

using namespace das;

struct UiFileAnnotation : ManagedStructureAnnotation<tryeditor::UiFile, false> {
    UiFileAnnotation(ModuleLibrary& ml) : ManagedStructureAnnotation("AssetItem", ml) {
        addField<DAS_BIND_MANAGED_FIELD(guid)>("guid", "guid");
        addField<DAS_BIND_MANAGED_FIELD(ext)>("ext", "ext");
        addField<DAS_BIND_MANAGED_FIELD(name)>("name", "name");
        addField<DAS_BIND_MANAGED_FIELD(path)>("path", "path");
    }
};

struct UiFolderAnnotation : ManagedStructureAnnotation<tryeditor::UiFolder, false> {
    UiFolderAnnotation(ModuleLibrary& ml) : ManagedStructureAnnotation("UiFolder", ml) {
        addField<DAS_BIND_MANAGED_FIELD(subfolders)>("subfolders", "subfolders");
        addField<DAS_BIND_MANAGED_FIELD(files)>("files", "files");
        addField<DAS_BIND_MANAGED_FIELD(name)>("name", "name");
        addField<DAS_BIND_MANAGED_FIELD(path)>("path", "path");
    }
};

class Module_TryEditor : public das::Module {
public:
    Module_TryEditor() : das::Module("TryEditor") {
        das::ModuleLibrary lib(this);

        addEnumeration(new EnumerationStorageDomain());
        addEnumeration(new EnumerationGltfUpAxis());

        addAnnotation(new UiFileAnnotation(lib));

        addVectorAnnotation<UiFileVector>(this, lib, "UiFileVector");
        addVectorAnnotation<Uint32Vector>(this, lib, "Uint32Vector");

        addAnnotation(new UiFolderAnnotation(lib));
        addVectorAnnotation<UiFolderVector>(this, lib, "UiFolderVector");

        das::addExtern<DAS_BIND_FUN(GetEditorCameraViewImage)>(*this, lib, "GetEditorCameraViewImage",
                                                               das::SideEffects::none, "GetEditorCameraViewImage");

        das::addExtern<DAS_BIND_FUN(GetGameCameraViewImage)>(*this, lib, "GetGameCameraViewImage",
                                                             das::SideEffects::none, "GetGameCameraViewImage");

        das::addExtern<DAS_BIND_FUN(GetEditorImGuiContext)>(*this, lib, "GetEditorImGuiContext", das::SideEffects::none,
                                                            "GetEditorImGuiContext");
        das::addExtern<DAS_BIND_FUN(IsEditorTextInputActive)>(
            *this, lib, "IsEditorTextInputActive", das::SideEffects::accessGlobal, "IsEditorTextInputActive");
        das::addExtern<DAS_BIND_FUN(EditorIsVSync)>(*this, lib, "EditorIsVSync", das::SideEffects::accessGlobal,
                                                    "EditorIsVSync");
        das::addExtern<DAS_BIND_FUN(EditorSetVSync)>(*this, lib, "EditorSetVSync", das::SideEffects::accessGlobal,
                                                     "EditorSetVSync");
        das::addExtern<DAS_BIND_FUN(EditorIsFullscreen)>(*this, lib, "EditorIsFullscreen",
                                                         das::SideEffects::accessGlobal, "EditorIsFullscreen");
        das::addExtern<DAS_BIND_FUN(EditorToggleFullscreen)>(*this, lib, "EditorToggleFullscreen",
                                                             das::SideEffects::accessGlobal, "EditorToggleFullscreen");
        das::addExtern<DAS_BIND_FUN(SaveEditorLayout)>(*this, lib, "SaveEditorLayout", das::SideEffects::accessGlobal,
                                                       "SaveEditorLayout");
        das::addExtern<DAS_BIND_FUN(LoadEditorLayout)>(*this, lib, "LoadEditorLayout", das::SideEffects::accessGlobal,
                                                       "LoadEditorLayout");

        das::addExtern<DAS_BIND_FUN(RegisterMaterialFile)>(*this, lib, "RegisterMaterialFile",
                                                           das::SideEffects::accessGlobal, "RegisterMaterialFile");

        das::addExtern<DAS_BIND_FUN(ReloadMaterialFile)>(*this, lib, "ReloadMaterialFile",
                                                         das::SideEffects::accessGlobal, "ReloadMaterialFile");

        das::addExtern<DAS_BIND_FUN(ApplyMaterialConfigText)>(
            *this, lib, "ApplyMaterialConfigText", das::SideEffects::accessGlobal, "ApplyMaterialConfigText");

        das::addExtern<DAS_BIND_FUN(GetAssetFilePath)>(*this, lib, "GetAssetFilePath", das::SideEffects::accessGlobal,
                                                       "GetAssetFilePath");

        das::addExtern<DAS_BIND_FUN(GetMaterialFileAttributes)>(
            *this, lib, "GetMaterialFileAttributes", das::SideEffects::accessGlobal, "GetMaterialFileAttributes");

        das::addExtern<DAS_BIND_FUN(GetAssetSourcePath)>(*this, lib, "GetAssetSourcePath",
                                                         das::SideEffects::accessGlobal, "GetAssetSourcePath");

        das::addExtern<DAS_BIND_FUN(GetTexturePreview)>(*this, lib, "GetTexturePreview", das::SideEffects::accessGlobal,
                                                        "GetTexturePreview");

        das::addExtern<DAS_BIND_FUN(GetFontPreview)>(*this, lib, "GetFontPreview", das::SideEffects::accessGlobal,
                                                     "GetFontPreview");

        das::addExtern<DAS_BIND_FUN(GetPreviewSize)>(*this, lib, "GetPreviewSize", das::SideEffects::accessGlobal,
                                                     "GetPreviewSize");

        das::addExtern<DAS_BIND_FUN(GetPreviewState)>(*this, lib, "GetPreviewState", das::SideEffects::accessGlobal,
                                                      "GetPreviewState");

        das::addExtern<DAS_BIND_FUN(ReadAssetTextHead)>(*this, lib, "ReadAssetTextHead", das::SideEffects::accessGlobal,
                                                        "ReadAssetTextHead");

        das::addExtern<DAS_BIND_FUN(GetModelPrefabArtifactPath)>(
            *this, lib, "GetModelPrefabArtifactPath", das::SideEffects::accessGlobal, "GetModelPrefabArtifactPath");

#define TRY_REGISTER_MATERIAL_PARAM_SETTER(NAME)                                                 \
    das::addExtern<DAS_BIND_FUN(SetMaterialParam##NAME)>(*this, lib, "ApplyMaterialParam" #NAME, \
                                                         das::SideEffects::accessGlobal, "SetMaterialParam" #NAME)

        TRY_REGISTER_MATERIAL_PARAM_SETTER(F32);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(I32);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(U32);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(I64);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(U64);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(F32X2);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(F32X3);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(F32X4);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(I32X2);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(I32X3);
        TRY_REGISTER_MATERIAL_PARAM_SETTER(I32X4);
        das::addExtern<DAS_BIND_FUN(SetMaterialParamColor)>(*this, lib, "ApplyMaterialParamU8X4",
                                                            das::SideEffects::accessGlobal, "SetMaterialParamColor");

#undef TRY_REGISTER_MATERIAL_PARAM_SETTER

        das::addExtern<DAS_BIND_FUN(SetMaterialTextureLive)>(*this, lib, "ApplyMaterialTexture",
                                                             das::SideEffects::accessGlobal, "SetMaterialTextureLive");

        das::addExtern<DAS_BIND_FUN(GetFolders)>(*this, lib, "get_folders", das::SideEffects::none, "GetFolders");

        das::addExtern<DAS_BIND_FUN(GetTreeRevision)>(*this, lib, "get_tree_revision", das::SideEffects::accessGlobal,
                                                      "GetTreeRevision");

        das::addExtern<DAS_BIND_FUN(RebuildAssetTrees)>(*this, lib, "rebuild_asset_trees",
                                                        das::SideEffects::accessGlobal, "RebuildAssetTrees");

        das::addExtern<DAS_BIND_FUN(RegisterCreatedAsset)>(*this, lib, "register_created_asset",
                                                           das::SideEffects::accessGlobal, "RegisterCreatedAsset");

        das::addExtern<DAS_BIND_FUN(AssetCreateFolder)>(*this, lib, "asset_create_folder",
                                                        das::SideEffects::accessGlobal, "AssetCreateFolder");

        das::addExtern<DAS_BIND_FUN(AssetMovePath)>(*this, lib, "asset_move_path", das::SideEffects::accessGlobal,
                                                    "AssetMovePath");

        das::addExtern<DAS_BIND_FUN(AssetCopyPath)>(*this, lib, "asset_copy_path", das::SideEffects::accessGlobal,
                                                    "AssetCopyPath");

        das::addExtern<DAS_BIND_FUN(AssetDeletePath)>(*this, lib, "asset_delete_path", das::SideEffects::accessGlobal,
                                                      "AssetDeletePath");

        das::addExtern<DAS_BIND_FUN(AssetPathExists)>(*this, lib, "asset_path_exists", das::SideEffects::accessGlobal,
                                                      "AssetPathExists");

        das::addExtern<DAS_BIND_FUN(AssetPathIsDir)>(*this, lib, "asset_path_is_dir", das::SideEffects::accessGlobal,
                                                     "AssetPathIsDir");

        das::addExtern<DAS_BIND_FUN(AssetWriteText)>(*this, lib, "asset_write_text", das::SideEffects::accessGlobal,
                                                     "AssetWriteText");

        das::addExtern<DAS_BIND_FUN(AssetReadText)>(*this, lib, "asset_read_text", das::SideEffects::accessGlobal,
                                                    "AssetReadText");

        das::addExtern<DAS_BIND_FUN(CreateImportedAsset)>(*this, lib, "create_imported_asset",
                                                          das::SideEffects::accessGlobal, "CreateImportedAsset");

        das::addExtern<DAS_BIND_FUN(CreateHeightmapAsset)>(*this, lib, "create_heightmap_asset",
                                                           das::SideEffects::accessGlobal, "CreateHeightmapAsset");

        das::addExtern<DAS_BIND_FUN(CreateHeightmapAssetFromHeights)>(*this, lib, "create_heightmap_asset_from_heights",
                                                                      das::SideEffects::accessGlobal,
                                                                      "CreateHeightmapAssetFromHeights");

        das::addExtern<DAS_BIND_FUN(AssetExtKey)>(*this, lib, "asset_ext_key", das::SideEffects::none, "AssetExtKey");

        das::addExtern<DAS_BIND_FUN(ReadAssetMeta)>(*this, lib, "ReadAssetMeta", das::SideEffects::accessGlobal,
                                                    "ReadAssetMeta");

        das::addExtern<DAS_BIND_FUN(SaveAssetMeta)>(*this, lib, "SaveAssetMeta", das::SideEffects::accessGlobal,
                                                    "SaveAssetMeta");

        das::addExtern<DAS_BIND_FUN(RequestReimport)>(*this, lib, "RequestReimport", das::SideEffects::accessGlobal,
                                                      "RequestReimport");

        das::addExtern<DAS_BIND_FUN(AssetReimportGeneration)>(
            *this, lib, "AssetReimportGeneration", das::SideEffects::accessGlobal, "AssetReimportGeneration");

        das::addExtern<DAS_BIND_FUN(CreateBuild)>(*this, lib, "CreateBuild", das::SideEffects::accessGlobal,
                                                  "CreateBuild");

        das::addExtern<DAS_BIND_FUN(ReloadLooseBundles)>(*this, lib, "ReloadLooseBundles",
                                                         das::SideEffects::accessGlobal, "ReloadLooseBundles");

        das::addExtern<DAS_BIND_FUN(ListBundleNames)>(*this, lib, "list_bundles", das::SideEffects::accessGlobal,
                                                      "ListBundleNames");

        das::addExtern<DAS_BIND_FUN(BundleUidConflicts)>(*this, lib, "bundle_uid_conflicts",
                                                         das::SideEffects::accessGlobal, "BundleUidConflicts");

        das::addExtern<DAS_BIND_FUN(LoadBundleText)>(*this, lib, "read_bundle_text", das::SideEffects::accessGlobal,
                                                     "LoadBundleText");

        das::addExtern<DAS_BIND_FUN(SaveBundleText)>(*this, lib, "write_bundle_text", das::SideEffects::accessGlobal,
                                                     "SaveBundleText");

        das::addExtern<DAS_BIND_FUN(BuildScriptPak)>(*this, lib, "BuildScriptPak", das::SideEffects::accessGlobal,
                                                     "BuildScriptPak");

        das::addExtern<DAS_BIND_FUN(TestCompileScriptPak)>(*this, lib, "TestCompileScriptPak",
                                                           das::SideEffects::accessGlobal, "TestCompileScriptPak");

        das::addExtern<DAS_BIND_FUN(ScriptsHealthy)>(*this, lib, "ScriptsHealthy", das::SideEffects::accessGlobal,
                                                     "ScriptsHealthy");

        tryeditor::RegisterScriptReloadBindings(*this, lib);

        verifyAotReady();
    }
};

REGISTER_DYN_MODULE(Module_TryEditor, Module_TryEditor);
REGISTER_MODULE(Module_TryEditor);