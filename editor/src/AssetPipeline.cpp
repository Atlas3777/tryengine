#include "editor/AssetPipeline.hpp"

#include "../../engine_source/resources/include/engine/resources/Json.hpp"
#include "editor/UiTree.hpp"
#include "editor/import/IAssetImporter.hpp"
#include "editor/import/ImportStamp.hpp"
#include "editor/import/ImportSystem.hpp"
#include "editor/import/TextureBaker.hpp"
#include "editor/meta/AssetMetaHeader.hpp"
#include "engine/async/GlobalExecutors.hpp"
#include "engine/async/RunAndForget.hpp"
#include "engine/async/WhenAll.hpp"
#include "engine/core/FormatUtils.h"
#include "engine/core/MakeError.hpp"
#include "engine/core/Random.hpp"
#include "engine/core/strings/Hash.hpp"
#include "engine/platform/Directory.hpp"
#include "engine/resources/AssetRegistry.hpp"
#include "engine/resources/ReadFullFile.hpp"
#include "lodepng.h"

namespace tryeditor {

using namespace tryengine::resources;
using namespace tryengine::async;
using tryengine::core::Error;
using tryengine::core::PathId;
using tryengine::core::StringTable;
using tryengine::core::ToView;

const char* meta_ext = ".meta";

namespace {

//! Корни доменов — входные данные, а не производные события: шаблон проекта приносит game/*,
//! движковые каталоги идут с движком, корни артефактов заполняет импортёр. Пустой каталог git
//! не хранит, поэтому после клона корня может не быть — это норма проекта, а не ошибка. Один
//! проход при создании конвейера дешевле проверки на каждом сканировании.
void EnsureStorageRoots() {
    for (const StorageRoot& root : kStorageRoots) {
        tryengine::filesystem::CreateDirectories(root.dir);
        if (root.artifacts_dir)
            tryengine::filesystem::CreateDirectories(root.artifacts_dir);
    }
}

bool EndsWith(eastl::string_view text, eastl::string_view suffix) {
    return text.size() >= suffix.size() && text.substr(text.size() - suffix.size()) == suffix;
}

eastl::string ToString(eastl::string_view text) {
    return eastl::string(text.data(), text.size());
}

bool ReadFileBytes(eastl::string_view path, eastl::vector<uint8_t>& out) {
    return tryengine::filesystem::ReadFile(path, out);
}

bool WriteFileBytes(eastl::string_view path, const void* data, size_t size) {
    return tryengine::filesystem::WriteFile(path, eastl::string_view(static_cast<const char*>(data), size));
}

bool FileExistsOnDisk(eastl::string_view path) {
    return tryengine::filesystem::PathExists(path) && !tryengine::filesystem::IsDirectory(path);
}

bool FindStorageDomain(eastl::string_view path, StorageDomain& domain) {
    for (const StorageRoot& root : kStorageRoots) {
        const eastl::string_view dir(root.dir);
        if (path.size() > dir.size() && path.substr(0, dir.size()) == dir && path[dir.size()] == '/') {
            domain = root.domain;
            return true;
        }
    }
    return false;
}

bool PathUnderRoot(eastl::string_view path, eastl::string_view root) {
    return path.size() > root.size() && path.substr(0, root.size()) == root && path[root.size()] == '/';
}

eastl::string ParentPath(eastl::string_view path) {
    const size_t slash = path.find_last_of('/');
    if (slash == eastl::string_view::npos)
        return {};
    return ToString(path.substr(0, slash));
}

eastl::string FileNameOf(eastl::string_view path) {
    const size_t slash = path.find_last_of('/');
    if (slash == eastl::string_view::npos)
        return ToString(path);
    return ToString(path.substr(slash + 1));
}

bool CopyFileOnDisk(eastl::string_view source, eastl::string_view destination) {
    eastl::vector<uint8_t> bytes;
    if (!tryengine::filesystem::ReadFile(source, bytes))
        return false;
    return tryengine::filesystem::WriteFile(
        destination, eastl::string_view(reinterpret_cast<const char*>(bytes.data()), bytes.size()));
}

//! .meta копии: сохраняем настройки импорта, но новый главный guid и пустой список
//! суб-ассетов — импортёр построит их заново под новой идентичностью.
bool WriteFreshMeta(eastl::string_view source_meta, eastl::string_view destination_meta, uint64_t guid) {
    eastl::vector<uint8_t> bytes;
    if (!ReadFileBytes(source_meta, bytes))
        return false;
    auto parsed = ParseConfig(eastl::span<const uint8_t>(bytes.data(), bytes.size()));
    if (!parsed.has_value())
        return false;
    ConfigField* header_field = FindField(*parsed, "header");
    if (!header_field)
        return false;
    ConfigObject* header = GetObject(header_field->value);
    if (!header)
        return false;
    ConfigField* guid_field = FindField(*header, "guid");
    if (!guid_field)
        return false;
    guid_field->value = guid;
    if (ConfigField* sub_assets = FindField(*header, "sub_assets")) {
        if (ConfigArray* array = GetArray(sub_assets->value))
            array->elements.clear();
    }
    const eastl::string text = WriteConfig(*parsed);
    return WriteFileBytes(destination_meta, text.data(), text.size());
}

bool WriteMetaHeader(eastl::string_view meta_path, const char* importer_type, uint64_t guid) {
    AssetMetaHeader header;
    header.guid = guid;
    header.importer_type = importer_type;
    ConfigObject root;
    ConfigField header_field;
    header_field.name = "header";
    header_field.type_name = "AssetMetaHeader";
    header_field.value = eastl::make_unique<ConfigObject>(meta::MakeHeader(header));
    root.fields.push_back(eastl::move(header_field));
    const eastl::string text = WriteConfig(root);
    return WriteFileBytes(meta_path, text.data(), text.size());
}

struct TreePaths {
    eastl::vector<eastl::string> files;
    eastl::vector<eastl::string> directories;
};

TreePaths CollectTreePaths(eastl::string_view root) {
    TreePaths paths;
    if (!tryengine::filesystem::IsDirectory(root)) {
        if (tryengine::filesystem::PathExists(root))
            paths.files.push_back(ToString(root));
        return paths;
    }
    paths.directories.push_back(ToString(root));

    struct Visitor {
        TreePaths& paths;

        bool OnDirectoryEnter(eastl::string_view full, eastl::string_view) {
            paths.directories.push_back(ToString(full));
            return true;
        }

        void OnDirectoryLeave() {}

        void OnFile(eastl::string_view full, eastl::string_view) {
            paths.files.push_back(ToString(full));
        }
    } visitor{paths};

    tryengine::filesystem::Walk(root, visitor);
    return paths;
}

bool IsSidecarName(eastl::string_view name) {
    return EndsWith(name, meta_ext) || EndsWith(name, ".uid");
}

uint64_t FreshGuid(AssetRegistry& registry) {
    for (int attempt = 0; attempt < 16; ++attempt) {
        const uint64_t candidate = tryengine::core::random::GenerateInt64();
        if (candidate != 0 && !registry.GetAssetLocation(candidate).has_value())
            return candidate;
    }
    return 0;
}

}  // namespace

const StorageRoot& RootOf(StorageDomain domain) {
    for (const StorageRoot& root : kStorageRoots)
        if (root.domain == domain)
            return root;
    return kStorageRoots[0];  // домены и таблица объявлены рядом; сюда попасть нельзя
}

UiTree& AssetPipeline::Tree(StorageDomain domain) {
    switch (domain) {
        case StorageDomain::Engine:
            return engine_tree_;
        case StorageDomain::EngineShaders:
            return engine_shaders_tree_;
        case StorageDomain::Game:
            return game_tree_;
        case StorageDomain::GameShaders:
            return game_shaders_tree_;
        case StorageDomain::Content:
            return content_tree_;
        case StorageDomain::Data:
            return data_tree_;
        case StorageDomain::Editor:
            return editor_tree_;
    }
    return engine_tree_;
}

const UiTree& AssetPipeline::GetTree(StorageDomain domain) const {
    return const_cast<AssetPipeline*>(this)->Tree(domain);
}

const eastl::vector<UiFolder>& AssetPipeline::GetFolders(StorageDomain domain) const {
    return GetTree(domain).Folders();
}

uint64_t AssetPipeline::GetTreeRevision(StorageDomain domain) const {
    return GetTree(domain).Version();
}

eastl::string AssetPipeline::SourcePathOf(uint64_t guid) const {
    std::lock_guard lock(db_mutex_);
    auto it = guid_to_path_.find(guid);
    return it != guid_to_path_.end() ? it->second : eastl::string();
}

void AssetPipeline::BuildTreeFromDisk(StorageDomain domain) {
    ScanResult scan = AssetScanner::ScanDirectory(RootOf(domain).dir);
    eastl::hash_map<eastl::string, uint64_t> path_to_uid;
    if (!IsAssetDomain(domain)) {
        // Авторитетный файл не импортируется: его идентичность — uid из `<файл>.uid` рядом
        // с файлом (его заводит сам реестр). Регистрируем все файлы домена, чтобы ссылка из
        // сцены резолвилась через AssetRegistry, и отдаём дереву ту же пару путь -> id.
        path_to_uid.reserve(scan.entries.size());
        for (const ScanEntry& entry : scan.entries) {
            if (entry.is_dir)
                continue;
            const eastl::string_view path = scan.Path(entry);
            const uint64_t uid = registry_.RegisterAuthoritative(path);
            if (uid != 0)
                path_to_uid.emplace(eastl::string(path.data(), path.size()), uid);
        }
    }
    std::lock_guard lock(db_mutex_);
    Tree(domain).BuildFrom(scan, IsAssetDomain(domain) ? &path_to_guid_ : nullptr,
                           IsAssetDomain(domain) ? nullptr : &path_to_uid);
}

void AssetPipeline::BuildAuthoritativeTrees() {
    BuildTreeFromDisk(StorageDomain::Content);
    BuildTreeFromDisk(StorageDomain::Data);
    BuildTreeFromDisk(StorageDomain::Editor);
}

void AssetPipeline::RebuildTrees() {
    for (const StorageRoot& root : kStorageRoots)
        BuildTreeFromDisk(root.domain);
}

uint64_t AssetPipeline::RegisterCreatedAsset(eastl::string_view path) {
    if (path.empty())
        return 0;

    StorageDomain domain;
    if (!FindStorageDomain(path, domain)) {
        LogError(LogCategory::Importer, "created asset is outside the storage roots: '{}'", ToString(path).c_str());
        return 0;
    }

    uint64_t id = 0;
    if (IsAssetDomain(domain)) {
        eastl::string meta_path = ToString(path);
        meta_path.append(meta_ext);
        eastl::vector<uint8_t> meta_bytes;
        if (!ReadFileBytes(meta_path, meta_bytes)) {
            LogError(LogCategory::Importer, "created asset '{}' has no readable .meta", ToString(path).c_str());
            return 0;
        }

        const auto header =
            ParseMetaHeader(eastl::string_view(reinterpret_cast<const char*>(meta_bytes.data()), meta_bytes.size()));
        if (!header.has_value()) {
            LogError(LogCategory::Importer, "created asset '{}' has an unreadable .meta header",
                     ToString(path).c_str());
            return 0;
        }
        id = header->guid;
        registry_.RegisterLooseSource(id, path);
    } else {
        if (!FileExistsOnDisk(path)) {
            LogError(LogCategory::Importer, "created asset '{}' does not exist", ToString(path).c_str());
            return 0;
        }
        id = registry_.RegisterAuthoritative(path);
        if (id == 0) {
            LogError(LogCategory::Importer, "created asset '{}' got no uid", ToString(path).c_str());
            return 0;
        }
    }

    {
        std::lock_guard lock(db_mutex_);
        path_to_guid_[PathId(path)] = id;
        guid_to_path_[id] = ToString(path);
    }

    bool tree_missing = false;
    {
        std::lock_guard lock(db_mutex_);
        tree_missing = Tree(domain).FindFolder(RootOf(domain).dir) == kNoFolder;
    }
    if (tree_missing) {
        // Первичный асинхронный импорт мог ещё не закончиться. Собираем дерево из диска:
        // новая пара путь -> id уже в таблице, поэтому узел получит правильный guid.
        BuildTreeFromDisk(domain);
    }

    const size_t slash = path.find_last_of('/');
    if (slash == eastl::string_view::npos) {
        LogError(LogCategory::Importer, "created asset path has no folder: '{}'", ToString(path).c_str());
        return 0;
    }

    bool inserted = false;
    {
        // The background import also rebuilds the tree under this mutex; direct insertion must
        // take the same lock so the two never mutate one UiTree at once.
        std::lock_guard lock(db_mutex_);
        UiTree& tree = Tree(domain);
        const uint32_t folder = tree.EnsureFolder(path.substr(0, slash));
        if (folder != kNoFolder) {
            tree.AddFile(folder, path.substr(slash + 1), id);
            inserted = true;
        }
    }
    if (!inserted) {
        LogError(LogCategory::Importer, "created asset '{}' has no tree folder", ToString(path).c_str());
        return 0;
    }
    return id;
}

void AssetPipeline::MoveSourceBookkeeping(eastl::string_view old_path, eastl::string_view new_path) {
    {
        std::lock_guard lock(db_mutex_);
        auto it = path_to_guid_.find(PathId(old_path));
        if (it != path_to_guid_.end()) {
            const uint64_t guid = it->second;
            path_to_guid_.erase(it);
            path_to_guid_[PathId(new_path)] = guid;
            guid_to_path_[guid] = ToString(new_path);
        }
    }
    registry_.NotifyPathMoved(old_path, new_path);
}

void AssetPipeline::DeleteSourceBookkeeping(eastl::string_view path) {
    {
        std::lock_guard lock(db_mutex_);
        auto it = path_to_guid_.find(PathId(path));
        if (it != path_to_guid_.end()) {
            guid_to_path_.erase(it->second);
            path_to_guid_.erase(it);
        }
    }
    registry_.NotifyPathDeleted(path);
}

bool AssetPipeline::CreateAssetFolder(eastl::string_view path) {
    StorageDomain domain;
    if (path.empty() || !FindStorageDomain(path, domain)) {
        LogError(LogCategory::Importer, "folder is outside the storage roots: '{}'", ToString(path).c_str());
        return false;
    }
    if (tryengine::filesystem::PathExists(path)) {
        LogError(LogCategory::Importer, "folder already exists: '{}'", ToString(path).c_str());
        return false;
    }
    if (!tryengine::filesystem::CreateDirectories(path)) {
        LogError(LogCategory::Importer, "cannot create folder '{}'", ToString(path).c_str());
        return false;
    }
    BuildTreeFromDisk(domain);
    return true;
}

bool AssetPipeline::MoveAssetPath(eastl::string_view old_path, eastl::string_view new_path) {
    StorageDomain old_domain;
    StorageDomain new_domain;
    if (old_path.empty() || new_path.empty() || old_path == new_path || !FindStorageDomain(old_path, old_domain) ||
        !FindStorageDomain(new_path, new_domain) || old_domain != new_domain) {
        LogError(LogCategory::Importer, "move '{}' -> '{}': paths must be in the same storage domain",
                 ToString(old_path).c_str(), ToString(new_path).c_str());
        return false;
    }
    const bool is_directory = tryengine::filesystem::IsDirectory(old_path);
    if (!is_directory && !tryengine::filesystem::PathExists(old_path)) {
        LogError(LogCategory::Importer, "move source does not exist: '{}'", ToString(old_path).c_str());
        return false;
    }
    if (tryengine::filesystem::PathExists(new_path)) {
        LogError(LogCategory::Importer, "move destination already exists: '{}'", ToString(new_path).c_str());
        return false;
    }
    if (is_directory && PathUnderRoot(new_path, old_path)) {
        LogError(LogCategory::Importer, "cannot move folder '{}' into itself", ToString(old_path).c_str());
        return false;
    }
    if (!tryengine::filesystem::CreateDirectories(ParentPath(new_path))) {
        LogError(LogCategory::Importer, "cannot create destination folder for '{}'", ToString(new_path).c_str());
        return false;
    }

    TreePaths source = CollectTreePaths(old_path);
    if (!tryengine::filesystem::RenamePath(old_path, new_path)) {
        LogError(LogCategory::Importer, "cannot move '{}' -> '{}'", ToString(old_path).c_str(),
                 ToString(new_path).c_str());
        return false;
    }

    if (!is_directory) {
        const eastl::string_view sidecar_ext =
            IsAssetDomain(old_domain) ? eastl::string_view(meta_ext) : eastl::string_view(".uid");
        eastl::string old_sidecar(old_path.data(), old_path.size());
        old_sidecar.append(sidecar_ext.data(), sidecar_ext.size());
        eastl::string new_sidecar(new_path.data(), new_path.size());
        new_sidecar.append(sidecar_ext.data(), sidecar_ext.size());
        if (tryengine::filesystem::PathExists(old_sidecar) &&
            !tryengine::filesystem::RenamePath(old_sidecar, new_sidecar)) {
            LogError(LogCategory::Importer, "cannot move sidecar '{}'", old_sidecar.c_str());
            return false;
        }
    }

    for (const eastl::string& old_file : source.files) {
        const eastl::string_view name = FileNameOf(old_file);
        if (IsSidecarName(name))
            continue;
        eastl::string new_file(new_path.data(), new_path.size());
        if (is_directory)
            new_file.append(old_file.data() + old_path.size(), old_file.size() - old_path.size());
        MoveSourceBookkeeping(ToView(old_file), ToView(new_file));
    }

    BuildTreeFromDisk(old_domain);
    return true;
}

bool AssetPipeline::CopyAssetPath(eastl::string_view old_path, eastl::string_view new_path,
                                  AsyncFileManager& file_manager) {
    StorageDomain old_domain;
    StorageDomain new_domain;
    if (old_path.empty() || new_path.empty() || old_path == new_path || !FindStorageDomain(old_path, old_domain) ||
        !FindStorageDomain(new_path, new_domain) || old_domain != new_domain) {
        LogError(LogCategory::Importer, "copy '{}' -> '{}': paths must be in the same storage domain",
                 ToString(old_path).c_str(), ToString(new_path).c_str());
        return false;
    }
    const bool is_directory = tryengine::filesystem::IsDirectory(old_path);
    if (!is_directory && !tryengine::filesystem::PathExists(old_path)) {
        LogError(LogCategory::Importer, "copy source does not exist: '{}'", ToString(old_path).c_str());
        return false;
    }
    if (tryengine::filesystem::PathExists(new_path)) {
        LogError(LogCategory::Importer, "copy destination already exists: '{}'", ToString(new_path).c_str());
        return false;
    }
    if (is_directory && PathUnderRoot(new_path, old_path)) {
        LogError(LogCategory::Importer, "cannot copy folder '{}' into itself", ToString(old_path).c_str());
        return false;
    }
    if (!tryengine::filesystem::CreateDirectories(ParentPath(new_path))) {
        LogError(LogCategory::Importer, "cannot create destination folder for '{}'", ToString(new_path).c_str());
        return false;
    }

    TreePaths source = CollectTreePaths(old_path);
    eastl::vector<eastl::string> reimport_paths;

    if (is_directory) {
        for (const eastl::string& old_dir : source.directories) {
            eastl::string new_dir(new_path.data(), new_path.size());
            new_dir.append(old_dir.data() + old_path.size(), old_dir.size() - old_path.size());
            if (!tryengine::filesystem::CreateDirectories(new_dir)) {
                LogError(LogCategory::Importer, "cannot create copied folder '{}'", new_dir.c_str());
                return false;
            }
        }
    }

    for (const eastl::string& old_file : source.files) {
        const eastl::string_view file_name = FileNameOf(old_file);
        if (IsSidecarName(file_name))
            continue;
        eastl::string new_file;
        if (is_directory) {
            new_file.assign(new_path.data(), new_path.size());
            new_file.append(old_file.data() + old_path.size(), old_file.size() - old_path.size());
        } else {
            new_file.assign(new_path.data(), new_path.size());
        }
        if (!CopyFileOnDisk(ToView(old_file), ToView(new_file))) {
            LogError(LogCategory::Importer, "cannot copy '{}' -> '{}'", old_file.c_str(), new_file.c_str());
            return false;
        }

        if (IsAssetDomain(old_domain)) {
            eastl::string source_meta(old_file.data(), old_file.size());
            source_meta.append(meta_ext);
            if (tryengine::filesystem::PathExists(source_meta)) {
                eastl::string dest_meta(new_file.data(), new_file.size());
                dest_meta.append(meta_ext);
                const uint64_t guid = FreshGuid(registry_);
                if (guid == 0 || !WriteFreshMeta(source_meta, dest_meta, guid)) {
                    LogError(LogCategory::Importer, "cannot create meta for copied asset '{}'", new_file.c_str());
                    return false;
                }
                if (RegisterCreatedAsset(ToView(new_file)) == 0)
                    return false;
                reimport_paths.push_back(eastl::string(new_file));
            }
        } else {
            if (RegisterCreatedAsset(ToView(new_file)) == 0)
                return false;
        }
    }

    BuildTreeFromDisk(old_domain);
    for (const eastl::string& new_file : reimport_paths)
        RequestReimport(ToView(new_file), file_manager);
    return true;
}

bool AssetPipeline::DeleteAssetPath(eastl::string_view path) {
    StorageDomain domain;
    if (path.empty() || !FindStorageDomain(path, domain)) {
        LogError(LogCategory::Importer, "delete path is outside the storage roots: '{}'", ToString(path).c_str());
        return false;
    }
    if (!tryengine::filesystem::PathExists(path)) {
        LogError(LogCategory::Importer, "delete path does not exist: '{}'", ToString(path).c_str());
        return false;
    }
    const bool is_directory = tryengine::filesystem::IsDirectory(path);
    TreePaths source = CollectTreePaths(path);
    for (const eastl::string& file : source.files) {
        if (IsSidecarName(FileNameOf(file)))
            continue;
        DeleteSourceBookkeeping(ToView(file));
    }
    if (!is_directory) {
        eastl::string meta(path.data(), path.size());
        meta.append(meta_ext);
        eastl::string uid(path.data(), path.size());
        uid.append(".uid");
        if (tryengine::filesystem::PathExists(meta))
            tryengine::filesystem::RemoveFile(ToView(meta));
        if (tryengine::filesystem::PathExists(uid))
            tryengine::filesystem::RemoveFile(ToView(uid));
    }
    for (const eastl::string& file : source.files)
        tryengine::filesystem::RemoveFile(ToView(file));
    for (size_t i = source.directories.size(); i > 0; --i)
        tryengine::filesystem::RemoveDirectory(ToView(source.directories[i - 1]));
    BuildTreeFromDisk(domain);
    return true;
}

uint64_t AssetPipeline::CreateImportedAsset(eastl::string_view path, AsyncFileManager& file_manager) {
    StorageDomain domain;
    if (path.empty() || !FindStorageDomain(path, domain) || !IsAssetDomain(domain)) {
        LogError(LogCategory::Importer, "imported asset must be under an asset root: '{}'", ToString(path).c_str());
        return 0;
    }
    if (!tryengine::filesystem::PathExists(path)) {
        LogError(LogCategory::Importer, "imported asset source does not exist: '{}'", ToString(path).c_str());
        return 0;
    }
    eastl::string meta_path(path.data(), path.size());
    meta_path.append(meta_ext);
    if (tryengine::filesystem::PathExists(meta_path)) {
        LogError(LogCategory::Importer, "imported asset already has a .meta: '{}'", ToString(path).c_str());
        return 0;
    }
    const size_t dot = path.find_last_of('.');
    if (dot == eastl::string_view::npos) {
        LogError(LogCategory::Importer, "imported asset has no extension: '{}'", ToString(path).c_str());
        return 0;
    }
    const eastl::string_view ext_view = path.substr(dot);
    eastl::string ext(ext_view.data(), ext_view.size());
    IAssetImporter* importer = import_system_.GetImporterByExtension(ext.c_str());
    if (!importer) {
        LogError(LogCategory::Importer, "no importer for '{}'", ToString(path).c_str());
        return 0;
    }
    const uint64_t guid = FreshGuid(registry_);
    if (guid == 0) {
        LogError(LogCategory::Importer, "no guid for imported asset '{}'", ToString(path).c_str());
        return 0;
    }
    const eastl::string_view importer_name = importer->GetName();
    eastl::string importer_text(importer_name.data(), importer_name.size());
    if (!WriteMetaHeader(ToView(meta_path), importer_text.c_str(), guid)) {
        LogError(LogCategory::Importer, "cannot write meta '{}'", meta_path.c_str());
        return 0;
    }
    const uint64_t id = RegisterCreatedAsset(path);
    if (id == 0)
        return 0;
    RequestReimport(path, file_manager);
    return id;
}

uint64_t AssetPipeline::CreateHeightmapAsset(eastl::string_view path, uint32_t width, uint32_t height,
                                             AsyncFileManager& file_manager, const float* heights) {
    if (path.empty() || width == 0 || height == 0 || width > 4096 || height > 4096) {
        LogError(LogCategory::Importer, "heightmap size is invalid: {}x{}", width, height);
        return 0;
    }

    StorageDomain domain;
    if (!FindStorageDomain(path, domain) || !IsAssetDomain(domain)) {
        LogError(LogCategory::Importer, "heightmap must be created under an asset root: '{}'", ToString(path).c_str());
        return 0;
    }
    if (!EndsWith(path, ".png")) {
        LogError(LogCategory::Importer, "heightmap source must be a .png: '{}'", ToString(path).c_str());
        return 0;
    }

    const eastl::string asset_path = ToString(path);
    eastl::string meta_path = asset_path;
    meta_path.append(meta_ext);
    if (FileExistsOnDisk(path) || FileExistsOnDisk(meta_path)) {
        LogError(LogCategory::Importer, "heightmap '{}' already exists", asset_path.c_str());
        return 0;
    }

    const size_t slash = path.find_last_of('/');
    if (slash == eastl::string_view::npos || !tryengine::filesystem::CreateDirectories(path.substr(0, slash))) {
        LogError(LogCategory::Importer, "heightmap folder cannot be created for '{}'", asset_path.c_str());
        return 0;
    }

    AssetMeta<TextureImportSettings> meta;
    meta.header.importer_type = "TextureImporter";
    meta.settings.format = "r16";
    meta.settings.generate_mips = false;
    meta.settings.filter = "linear";
    meta.settings.wrap = "clamp";
    for (int attempt = 0; attempt < 8 && meta.header.guid == 0; ++attempt) {
        const uint64_t candidate = tryengine::core::random::GenerateInt64();
        if (candidate != 0 && !registry_.GetAssetLocation(candidate).has_value())
            meta.header.guid = candidate;
    }
    if (meta.header.guid == 0) {
        LogError(LogCategory::Importer, "heightmap '{}' got no guid", asset_path.c_str());
        return 0;
    }

    const eastl::vector<uint8_t> meta_bytes = WriteAssetMeta(meta);
    if (!WriteFileBytes(meta_path, meta_bytes.data(), meta_bytes.size())) {
        LogError(LogCategory::Importer, "cannot write heightmap meta '{}'", meta_path.c_str());
        return 0;
    }

    // Heightmap — 16-битный big-endian, именно так его кодирует lodepng. Сгенерированная карта
    // отдаёт нормированные высоты, а ровная создаётся из середины диапазона: до первого
    // сохранения кисть может и поднимать, и опускать.
    eastl::vector<uint8_t> image(static_cast<size_t>(width) * height * 2);
    for (size_t pixel = 0; pixel < static_cast<size_t>(width) * height; ++pixel) {
        const float value = heights != nullptr ? heights[pixel] : 0.5f;
        const float clamped = value < 0.0f ? 0.0f : (value > 1.0f ? 1.0f : value);
        const uint16_t sample = static_cast<uint16_t>(clamped * 65535.0f + 0.5f);
        image[pixel * 2] = static_cast<uint8_t>(sample >> 8u);
        image[pixel * 2 + 1] = static_cast<uint8_t>(sample & 0xffu);
    }
    unsigned char* encoded = nullptr;
    size_t encoded_size = 0;
    const unsigned error = lodepng_encode_memory(&encoded, &encoded_size, image.data(), width, height, LCT_GREY, 16);
    if (error != 0) {
        LogError(LogCategory::Importer, "heightmap PNG encode failed: {}", lodepng_error_text(error));
        return 0;
    }
    const bool png_written = WriteFileBytes(path, encoded, encoded_size);
    free(encoded);
    if (!png_written) {
        LogError(LogCategory::Importer, "cannot write heightmap source '{}'", asset_path.c_str());
        return 0;
    }

    const uint64_t id = RegisterCreatedAsset(path);
    if (id == 0)
        return 0;
    RequestReimport(path, file_manager);
    return id;
}

AssetPipeline::AssetPipeline(AssetRegistry& registry) : registry_(registry) {}

void AssetPipeline::RegisterArtifactPaths(const AssetMountPoint& mount, uint64_t main_guid,
                                          const eastl::vector<uint64_t>& sub_assets) const {
    LogTrace(LogCategory::Importer, "add to registry: main guid - {}", main_guid);
    if (sub_assets.empty()) {
        registry_.RegisterLooseArtifact(
            main_guid, tryengine::fmt::format("{}/runtime/{}/0", mount.artifacts_dir.c_str(), main_guid));
        return;
    }

    for (uint64_t sub_guid : sub_assets) {
        registry_.RegisterLooseArtifact(
            sub_guid, tryengine::fmt::format("{}/runtime/{}/{}", mount.artifacts_dir.c_str(), main_guid, sub_guid));
    }
}

void AssetPipeline::RegisterEditorArtifactPaths(const AssetMountPoint& mount,
                                                const eastl::vector<eastl::string>& rel_paths) const {
    for (const eastl::string& rel_path : rel_paths) {
        const eastl::string_view view(rel_path.data(), rel_path.size());
        if (!view.starts_with("editor/"))
            continue;

        registry_.RegisterLooseArtifactPath(
            tryengine::fmt::format("{}/{}", mount.artifacts_dir.c_str(), rel_path.c_str()));
    }
}

Task<void> AssetPipeline::ImportDomain(StorageDomain domain, AsyncFileManager& file_manager) {
    const StorageRoot& root = RootOf(domain);

    LogInfo(LogCategory::Importer, "{} scanning...", root.dir);
    ScanResult scan_data = AssetScanner::ScanDirectory(root.dir);

    AssetMountPoint mount{.name = root.dir, .assets_dir = root.dir, .artifacts_dir = root.artifacts_dir};

    LogInfo(LogCategory::Importer, "{} processing...", root.dir);
    co_await ProcessDomain(mount, eastl::move(scan_data), file_manager, domain);

    // Вотчеры пока заглушка, но новый корень должен попасть в будущий список наблюдения.
    if (domain == StorageDomain::Game || domain == StorageDomain::GameShaders)
        file_watcher_.WatchDirrectory(mount.assets_dir.c_str());

    LogInfo(LogCategory::Importer, "{} Ready!", root.dir);
    co_return {};
}

Task<void> AssetPipeline::ImportEngineContent(AsyncFileManager& file_manager) {
    // Шейдеры идут тем же конвейером, но своим корнем: источник — engine_content/shaders,
    // артефакты — общий engine_content/artifacts. ImportEngineContent блокирующий на старте,
    // поэтому к моменту создания EditorRender все guid'ы шейдеров уже зарегистрированы.
    co_await ImportDomain(StorageDomain::Engine, file_manager);
    co_await ImportDomain(StorageDomain::EngineShaders, file_manager);
    co_return {};
}

Task<void> AssetPipeline::ImportGameContent(AsyncFileManager& file_manager) {
    co_await ImportDomain(StorageDomain::Game, file_manager);
    co_await ImportDomain(StorageDomain::GameShaders, file_manager);
    co_return {};
}

Task<void> AssetPipeline::ProcessDomain(const AssetMountPoint& mount, ScanResult scan_data,
                                        AsyncFileManager& file_manager, StorageDomain domain) {
    eastl::vector<Task<void>> tasks;
    tasks.reserve(scan_data.matched_assets.size() + scan_data.orphan_assets.size());

    // 1. Фаза чтения метафайлов и проверки актуальности существующих ассетов
    for (auto& pair : scan_data.matched_assets)
        tasks.push_back(ProcessExistingAsset(eastl::move(pair), mount, file_manager));

    // 2. Фаза импорта ассетов-сирот (создаются .meta и генерируются валидные GUID).
    //    Файл без зарегистрированного импортёра — не ассет, а соседний файл в папке
    //    (README.md рядом с ассетами и т.п.), поэтому его пропускаем, а не считаем ошибкой.
    for (auto& orphan : scan_data.orphan_assets) {
        const size_t dot = orphan.rfind('.');
        const bool importable = dot != eastl::string::npos && dot + 1 < orphan.size() &&
                                import_system_.GetImporterByExtension(
                                    eastl::string_view(orphan.data() + dot, orphan.size() - dot)) != nullptr;
        if (!importable)
            continue;
        tasks.push_back(ImportOrphanAsset(eastl::move(orphan), mount, file_manager));
    }

    auto expecteds = co_await WhenAll(ThreadPool(), eastl::move(tasks));

    if (!expecteds.has_value())
        co_return LogAndMakeError("Ошибка при асинхронной обработке ассетов");

    // 3. Фаза построения UI-дерева (все GUID 100% гарантированно зарегистрированы).
    // Первичная загрузка: вызывать, пока das не рисует это дерево (старт редактора).
    {
        std::lock_guard lock(db_mutex_);
        Tree(domain).BuildFrom(scan_data, &path_to_guid_);
    }

    co_return {};
}

namespace {

eastl::string MakeStampPath(const AssetMountPoint& mount, uint64_t guid) {
    return tryengine::fmt::format("{}/stamps/{}.json", mount.artifacts_dir.c_str(), guid);
}

// Путь артефакта относительно artifacts_dir. Один и тот же формат у записи и у штампа.
eastl::string MakeArtifactRelPath(uint64_t main_guid, const ProducedArtifact& artifact) {
    const char* sub_folder = (artifact.target == ArtifactTarget::Runtime) ? "runtime" : "editor";
    return tryengine::fmt::format("{}/{}/{}", sub_folder, main_guid, artifact.sub_guid);
}

eastl::string MakeArtifactPath(const AssetMountPoint& mount, uint64_t main_guid, const ProducedArtifact& artifact) {
    return tryengine::fmt::format("{}/{}", mount.artifacts_dir.c_str(),
                                  MakeArtifactRelPath(main_guid, artifact).c_str());
}

uint64_t HashBytes(eastl::span<const uint8_t> bytes) {
    return tryengine::core::Hash64(eastl::string_view(reinterpret_cast<const char*>(bytes.data()), bytes.size()));
}

eastl::vector<uint64_t> CollectRuntimeSubGuids(const ImportResult& res) {
    eastl::vector<uint64_t> guids;
    guids.reserve(res.artifacts.size());
    for (const auto& artifact : res.artifacts)
        if (artifact.target == ArtifactTarget::Runtime)
            guids.push_back(artifact.sub_guid);
    return guids;
}

eastl::vector<eastl::string> CollectArtifactPaths(const ImportResult& res) {
    eastl::vector<eastl::string> paths;
    paths.reserve(res.artifacts.size());
    for (const auto& artifact : res.artifacts)
        paths.push_back(MakeArtifactRelPath(res.main_guid, artifact));
    return paths;
}

// На холодном старте реестр наполняется из `header.sub_assets` меты, а не из штампа: артефакт,
// которого там нет, живёт только до перезапуска, и ссылка на него (например `Skeleton.clips`)
// после старта указывает в никуда. Импортёр обязан перечислить всё, что произвёл.
void CheckRuntimeArtifactsIndexed(const ImportResult& res, const eastl::string& asset_path) {
    if (res.meta_bytes.empty())
        return;
    const auto header = ParseMetaHeader(eastl::span<const uint8_t>(res.meta_bytes.data(), res.meta_bytes.size()));
    if (!header.has_value())
        return;
    for (const ProducedArtifact& artifact : res.artifacts) {
        // `sub_guid == 0` — импортёр с единственным артефактом: ресурс адресуется guid'ом
        // самого ассета, и в `sub_assets` ему места нет (шрифт, скомпилированный шейдер).
        if (artifact.target != ArtifactTarget::Runtime || artifact.sub_guid == 0)
            continue;
        bool listed = false;
        for (uint64_t sub : header->sub_assets)
            listed = listed || sub == artifact.sub_guid;
        if (!listed)
            LogWarn(LogCategory::Importer,
                    "artifact {} of {} is not listed in the meta sub_assets: it will be unknown after a restart",
                    artifact.sub_guid, asset_path.c_str());
    }
}

// Stat внешних зависимостей импорта (модулей Slang, include-файлов). Ошибка stat не
// фатальна: зависимость останется в штампе с нулевым размером, и следующий запуск
// переимпортирует ассет.
Task<eastl::vector<ImportDependency>> CollectDependencyStats(const eastl::vector<ImportDependencyRef>& refs,
                                                             AsyncFileManager& file_manager) {
    eastl::vector<ImportDependency> dependencies;
    dependencies.reserve(refs.size());
    if (refs.empty())
        co_return dependencies;

    eastl::vector<FileHandle> stat_handles;
    stat_handles.reserve(refs.size());
    for (const auto& ref : refs)
        stat_handles.push_back(file_manager.GetStatAsyncCopy(ref.path));

    co_await WaitAllFiles(stat_handles);

    for (size_t i = 0; i < refs.size(); ++i) {
        ImportDependency dependency{};
        dependency.name = refs[i].name;
        dependency.path = refs[i].path;

        if (stat_handles[i].IsFailed()) {
            LogWarn(LogCategory::Importer, "Не удалось получить stat зависимости {}", dependency.path.c_str());
        } else {
            dependency.size = stat_handles[i].GetFileSize();
            const FileTime mtime = stat_handles[i].GetMtime();
            dependency.mtime_sec = mtime.sec;
            dependency.mtime_nsec = mtime.nsec;
        }

        dependencies.push_back(eastl::move(dependency));
    }

    co_return dependencies;
}

// Проверяет, что внешние зависимости не изменились с момента импорта.
Task<bool> DependenciesMatch(const ImportStamp& stamp, AsyncFileManager& file_manager) {
    if (stamp.dependencies.empty())
        co_return true;

    eastl::vector<FileHandle> stat_handles;
    stat_handles.reserve(stamp.dependencies.size());
    for (const auto& dependency : stamp.dependencies)
        stat_handles.push_back(file_manager.GetStatAsyncCopy(dependency.path));

    co_await WaitAllFiles(stat_handles);

    for (size_t i = 0; i < stamp.dependencies.size(); ++i) {
        if (stat_handles[i].IsFailed())
            co_return false;

        const ImportDependency& dependency = stamp.dependencies[i];
        if (stat_handles[i].GetFileSize() != dependency.size)
            co_return false;

        const FileTime mtime = stat_handles[i].GetMtime();
        if (mtime.sec != dependency.mtime_sec || mtime.nsec != dependency.mtime_nsec)
            co_return false;
    }

    co_return true;
}

// Записывает все артефакты импорта и дожидается их завершения.
Task<void> WriteArtifacts(const AssetMountPoint& mount, const ImportResult& res, AsyncFileManager& file_manager) {
    eastl::vector<FileHandle> write_handles;
    write_handles.reserve(res.artifacts.size());

    for (const auto& artifact : res.artifacts) {
        auto path = MakeArtifactPath(mount, res.main_guid, artifact);
        LogTrace(LogCategory::Importer, "Write Path artifact: {}", path.c_str());
        write_handles.push_back(file_manager.WriteChunkAsyncCopy(path.c_str(), artifact.bytes));
    }

    co_await WaitAllFiles(write_handles);

    for (const auto& write_handle : write_handles)
        if (write_handle.IsFailed())
            co_return LogAndMakeError("Не удалось записать артефакт: {}", write_handle.GetPath().data());
    co_return {};
}

Task<bool> AllArtifactsExist(const AssetMountPoint& mount, const eastl::vector<eastl::string>& rel_paths,
                             AsyncFileManager& file_manager) {
    if (rel_paths.empty())
        co_return false;

    eastl::vector<FileHandle> stat_handles;
    stat_handles.reserve(rel_paths.size());
    for (const auto& rel_path : rel_paths) {
        auto path = tryengine::fmt::format("{}/{}", mount.artifacts_dir.c_str(), rel_path.c_str());
        stat_handles.push_back(file_manager.GetStatAsyncCopy(path));
    }

    co_await WaitAllFiles(stat_handles);

    for (const auto& stat_handle : stat_handles)
        if (stat_handle.IsFailed())
            co_return false;
    co_return true;
}

Task<eastl::optional<ImportStamp>> ReadStamp(const AssetMountPoint& mount, uint64_t guid,
                                             AsyncFileManager& file_manager) {
    auto stamp_path = MakeStampPath(mount, guid);

    FileHandle stat_handle = file_manager.GetStatAsyncCopy(stamp_path);
    co_await stat_handle;
    if (stat_handle.IsFailed())
        co_return eastl::nullopt;

    FileHandle read_handle = file_manager.ReadChunkAsyncCopy(stamp_path, 0, stat_handle.GetFileSize());
    co_await read_handle;
    if (read_handle.IsFailed())
        co_return eastl::nullopt;

    co_return Json::DeserializePartial<ImportStamp>(read_handle.GetData());
}

bool StampMatches(const ImportStamp& stamp, const IAssetImporter& importer, const FileHandle& asset_stat,
                  eastl::span<const uint8_t> meta_bytes) {
    if (stamp.format_version != kImportStampVersion)
        return false;
    if (tryengine::core::ToView(stamp.importer) != importer.GetName() ||
        stamp.importer_version != importer.GetVersion())
        return false;

    // Размер + mtime исходника. Это вход конвейера, его пишет пользователь, а не конвейер,
    // поэтому порядок асинхронных записей на эту проверку не влияет.
    if (stamp.source_size != asset_stat.GetFileSize())
        return false;
    const FileTime asset_mtime = asset_stat.GetMtime();
    if (stamp.source_mtime_sec != asset_mtime.sec || stamp.source_mtime_nsec != asset_mtime.nsec)
        return false;

    // Единственный content-hash: мета уже прочитана, а именно её правка означает
    // "пользователь поменял настройки импорта".
    return stamp.meta_hash == HashBytes(meta_bytes);
}

ImportStamp MakeStamp(const IAssetImporter& importer, uint64_t source_size, FileTime source_mtime, uint64_t meta_hash,
                      const ImportResult& res, eastl::vector<ImportDependency> dependencies) {
    ImportStamp stamp;
    stamp.format_version = kImportStampVersion;
    stamp.importer = eastl::string(importer.GetName().data(), importer.GetName().size());
    stamp.importer_version = importer.GetVersion();
    stamp.source_size = source_size;
    stamp.source_mtime_sec = source_mtime.sec;
    stamp.source_mtime_nsec = source_mtime.nsec;
    stamp.meta_hash = meta_hash;
    stamp.artifacts = CollectArtifactPaths(res);
    stamp.dependencies = eastl::move(dependencies);
    return stamp;
}

Task<void> WriteStamp(const AssetMountPoint& mount, uint64_t guid, const ImportStamp& stamp,
                      AsyncFileManager& file_manager) {
    auto bytes = Json::Serialize(stamp);
    if (!bytes.has_value())
        co_return LogAndMakeError("Не удалось сериализовать штамп импорта");

    auto stamp_path = MakeStampPath(mount, guid);
    FileHandle write_handle = file_manager.WriteChunkAsyncCopy(stamp_path.c_str(), bytes.value());
    co_await write_handle;
    if (write_handle.IsFailed())
        co_return LogAndMakeError("Не удалось записать штамп импорта: {}", stamp_path.c_str());
    co_return {};
}

}  // namespace

Task<void> AssetPipeline::ImportOrphanAsset(eastl::string asset_path, AssetMountPoint mount,
                                            AsyncFileManager& file_manager) {
    // 1. Получение размера файла
    FileHandle stat_handle = file_manager.GetStatAsyncCopy(asset_path);
    co_await stat_handle;

    if (stat_handle.IsFailed())
        co_return LogAndMakeError("Не удалось получить stat для ассета-сироты: {}", asset_path.c_str());

    // 2. Чтение ассета
    FileHandle read_handle = file_manager.ReadChunkAsyncCopy(asset_path, 0, stat_handle.GetFileSize());
    co_await read_handle;

    if (read_handle.IsFailed())
        co_return LogAndMakeError("Не удалось прочитать ассет-сироту: {}", asset_path.c_str());

    // 3. Поиск импортера
    const size_t dot_pos = asset_path.rfind('.');
    if (dot_pos == eastl::string::npos)
        co_return LogAndMakeError("Файл не имеет расширения: {}", asset_path.c_str());

    const auto ext = asset_path.substr(dot_pos);
    IAssetImporter* importer = import_system_.GetImporterByExtension(ext.c_str());
    if (!importer)
        co_return LogAndMakeError("Не найден импортер для расширения: {}", asset_path.c_str());

    // 4. Импорт
    ImportContext ctx(asset_path, read_handle.GetData());
    auto import_res = co_await importer->Import(ctx);
    if (!import_res.has_value()) {
        LogError(LogCategory::Importer, "Ошибка импорта ассета-сироты {}: {}", asset_path.c_str(),
                 import_res.error().Message());
        co_return eastl::move(import_res.error());
    }

    const auto& res = *import_res;

    // 5. Запись артефактов и мета-файла
    auto artifacts_result = co_await WriteArtifacts(mount, res, file_manager);
    if (!artifacts_result.has_value())
        co_return eastl::move(artifacts_result.error());

    bool meta_written = false;
    uint64_t meta_hash = 0;
    if (!res.meta_bytes.empty()) {
        auto meta_path = tryengine::fmt::format("{}{}", asset_path.c_str(), meta_ext);
        FileHandle meta_write = file_manager.WriteChunkAsyncCopy(meta_path.c_str(), res.meta_bytes);
        co_await meta_write;

        if (meta_write.IsFailed())
            co_return LogAndMakeError("Не удалось записать мета-файл: {}", meta_path.c_str());

        meta_written = true;
        meta_hash = HashBytes(res.meta_bytes);
    }
    CheckRuntimeArtifactsIndexed(res, asset_path);

    // 6. Штамп импорта — запись о том, что именно лежит на диске. Порядок записей не важен:
    //    в следующий раз штамп сравнивается по содержимому, а не по mtime.
    if (meta_written) {
        auto dependencies_result = co_await CollectDependencyStats(res.dependencies, file_manager);
        if (!dependencies_result.has_value())
            co_return eastl::move(dependencies_result.error());

        const ImportStamp stamp = MakeStamp(*importer, stat_handle.GetFileSize(), stat_handle.GetMtime(), meta_hash,
                                            res, eastl::move(*dependencies_result));
        auto stamp_result = co_await WriteStamp(mount, res.main_guid, stamp, file_manager);
        if (!stamp_result.has_value())
            co_return eastl::move(stamp_result.error());
    } else {
        // Без меты guid не сохранился: при следующем сканировании ассет снова будет сиротой.
        LogError(LogCategory::Importer, "Импортер не выдал мету для {}: штамп не записан", asset_path.c_str());
    }

    // 7. Регистрация артефактов и обновление карт под мьютексом
    RegisterArtifactPaths(mount, res.main_guid, CollectRuntimeSubGuids(res));
    RegisterEditorArtifactPaths(mount, CollectArtifactPaths(res));
    registry_.RegisterLooseSource(res.main_guid, asset_path);

    {
        std::lock_guard lock(db_mutex_);
        path_to_guid_[PathId(ToView(asset_path))] = res.main_guid;
        guid_to_path_[res.main_guid] = asset_path;
    }

    LogInfo(LogCategory::Importer, "Ассет-сирота успешно импортирован: {}", asset_path.c_str());
    co_return {};
}

bool AssetPipeline::RequestReimport(eastl::string_view path, AsyncFileManager& file_manager) {
    for (const StorageRoot& root : kStorageRoots) {
        if (!IsAssetDomain(root.domain))
            continue;

        const eastl::string_view dir(root.dir);
        if (path.size() <= dir.size() || path.substr(0, dir.size()) != dir || path[dir.size()] != '/')
            continue;

        LogInfo(LogCategory::Importer, "Reimport requested: {}", eastl::string(path.data(), path.size()).c_str());
        RunAndForget(ThreadPool(), ReimportAsset(root.domain, eastl::string(path.data(), path.size()), file_manager));
        return true;
    }

    LogError(LogCategory::Importer,
             "Reimport: '{}' is not under an asset domain; content/data files have no .meta or importer",
             eastl::string(path.data(), path.size()).c_str());
    return false;
}

Task<void> AssetPipeline::ReimportAsset(StorageDomain domain, eastl::string asset_path,
                                        AsyncFileManager& file_manager) {
    const StorageRoot& root = RootOf(domain);
    AssetMountPoint mount{.name = root.dir, .assets_dir = root.dir, .artifacts_dir = root.artifacts_dir};

    eastl::string meta_path(asset_path);
    meta_path.append(meta_ext);
    DiscoveredAssetPair pair{asset_path, meta_path};
    co_await ProcessExistingAsset(eastl::move(pair), mount, file_manager, /*force=*/true);
    co_return {};
}

Task<void> AssetPipeline::ProcessExistingAsset(DiscoveredAssetPair asset_pair, AssetMountPoint mount,
                                               AsyncFileManager& file_manager, bool force) {
    const eastl::string& asset_path = asset_pair.asset_path;
    const eastl::string& meta_path = asset_pair.meta_path;

    // 1. Stat ассета и мета-файла
    FileHandle asset_stat = file_manager.GetStatAsyncCopy(asset_path);
    FileHandle meta_stat = file_manager.GetStatAsyncCopy(meta_path);

    co_await WaitAllFiles(asset_stat, meta_stat);

    if (asset_stat.IsFailed() || meta_stat.IsFailed())
        co_return LogAndMakeError("Не удалось получить stat для: {}", asset_path.c_str());

    // 2. Чтение мета-файла
    FileHandle meta_read = file_manager.ReadChunkAsyncCopy(meta_path, 0, meta_stat.GetFileSize());
    co_await meta_read;

    if (meta_read.IsFailed())
        co_return LogAndMakeError("Не удалось прочитать мета-файл: {}", meta_path.c_str());

    auto header_res = ParseMetaHeader(meta_read.GetData());
    if (!header_res.has_value())
        co_return LogAndMakeError("Ошибка парсинга заголовка мета-файла: {}", meta_path.c_str());

    const auto& header = *header_res;

    {
        std::lock_guard lock(db_mutex_);
        path_to_guid_[PathId(ToView(asset_path))] = header.guid;
        guid_to_path_[header.guid] = asset_path;
    }

    RegisterArtifactPaths(mount, header.guid, header.sub_assets);
    registry_.RegisterLooseSource(header.guid, asset_path);

    IAssetImporter* importer = import_system_.GetImporterByName(header.importer_type);
    if (!importer)
        co_return LogAndMakeError("Не найден импортер для типа: {}, путь {}", header.importer_type.c_str(), asset_path);

    // 3. Проверка актуальности. Сравниваем входы с записанными в штампе импорта; mtime
    //    меты и артефактов не участвует — их пишем мы сами, асинхронно и в любом порядке.
    // force == true — явный переимпорт из редактора: не сравниваем штамп, а пересобираем
    // артефакт из того, что сейчас лежит на диске (пользователь мог только что поправить
    // .meta и ещё не тронул исходник).
    bool need_reimport = force;

    auto stamp_result = co_await ReadStamp(mount, header.guid, file_manager);
    if (!stamp_result.has_value())
        co_return eastl::move(stamp_result.error());

    const eastl::optional<ImportStamp>& stamp = *stamp_result;
    // Editor-артефакты регистрируются до проверки реимпорта: они нужны редактору и на
    // обычном старте, когда ни один ассет не переимпортируется.
    if (stamp.has_value())
        RegisterEditorArtifactPaths(mount, stamp->artifacts);
    if (!stamp.has_value()) {
        need_reimport = true;
        LogInfo(LogCategory::Importer, "Reimport {}: нет штампа импорта", asset_path.c_str());
    } else if (!StampMatches(*stamp, *importer, asset_stat, meta_read.GetData())) {
        need_reimport = true;
        LogInfo(LogCategory::Importer, "Reimport {}: изменился исходник, мета или версия импортера",
                asset_path.c_str());
    } else {
        auto artifacts_exist_result = co_await AllArtifactsExist(mount, stamp->artifacts, file_manager);
        if (!artifacts_exist_result.has_value())
            co_return eastl::move(artifacts_exist_result.error());

        if (!*artifacts_exist_result) {
            need_reimport = true;
            LogInfo(LogCategory::Importer, "Reimport {}: не хватает артефакта", asset_path.c_str());
        } else {
            auto dependencies_match = co_await DependenciesMatch(*stamp, file_manager);
            if (!dependencies_match.has_value())
                co_return eastl::move(dependencies_match.error());

            if (!*dependencies_match) {
                need_reimport = true;
                LogInfo(LogCategory::Importer, "Reimport {}: изменилась внешняя зависимость", asset_path.c_str());
            }
        }
    }

    if (!need_reimport)
        co_return {};

    // 4. Повторный импорт устаревшего ассета
    FileHandle asset_read = file_manager.ReadChunkAsyncCopy(asset_path, 0, asset_stat.GetFileSize());
    co_await asset_read;

    if (asset_read.IsFailed())
        co_return LogAndMakeError("Не удалось прочитать файл ассета для реимпорта: {}", asset_path.c_str());

    ImportContext ctx(asset_path, asset_read.GetData(), meta_read.GetData());
    auto import_res = co_await importer->Import(ctx);

    if (!import_res.has_value()) {
        LogError(LogCategory::Importer, "Ошибка реимпорта для {}: {}", asset_path.c_str(),
                 import_res.error().Message());
        co_return eastl::move(import_res.error());
    }

    const auto& res = *import_res;

    auto artifacts_result = co_await WriteArtifacts(mount, res, file_manager);
    if (!artifacts_result.has_value())
        co_return eastl::move(artifacts_result.error());

    // 5. Мета — тоже выход импорта (в ней, например, обновляется список sub_assets). Пишем
    //    только когда содержимое реально изменилось, и только если импортёр сохранил guid:
    //    иначе перезапись потеряла бы пользовательские настройки и адресацию ассета.
    uint64_t meta_hash = HashBytes(meta_read.GetData());
    if (!res.meta_bytes.empty() && HashBytes(res.meta_bytes) != meta_hash) {
        if (res.main_guid != header.guid) {
            LogError(LogCategory::Importer, "Импортер сменил guid при реимпорте {} ({} -> {}): мета не перезаписана",
                     asset_path.c_str(), header.guid, res.main_guid);
        } else {
            FileHandle meta_write = file_manager.WriteChunkAsyncCopy(meta_path, res.meta_bytes);
            co_await meta_write;
            if (meta_write.IsFailed())
                co_return LogAndMakeError("Не удалось записать мета-файл: {}", meta_path.c_str());

            meta_hash = HashBytes(res.meta_bytes);
        }
    }
    CheckRuntimeArtifactsIndexed(res, asset_path);

    // 6. Штамп. Хеш меты — тот, что теперь лежит на диске. Штамп сравнивается по
    //    содержимому, поэтому порядок его записи относительно артефактов и меты не важен.
    auto dependencies_result = co_await CollectDependencyStats(res.dependencies, file_manager);
    if (!dependencies_result.has_value())
        co_return eastl::move(dependencies_result.error());

    const ImportStamp new_stamp = MakeStamp(*importer, asset_stat.GetFileSize(), asset_stat.GetMtime(), meta_hash, res,
                                            eastl::move(*dependencies_result));
    auto stamp_write_result = co_await WriteStamp(mount, res.main_guid, new_stamp, file_manager);
    if (!stamp_write_result.has_value())
        co_return eastl::move(stamp_write_result.error());

    {
        std::lock_guard lock(db_mutex_);
        path_to_guid_[PathId(ToView(asset_path))] = res.main_guid;
        guid_to_path_[res.main_guid] = asset_path;
    }

    RegisterArtifactPaths(mount, res.main_guid, CollectRuntimeSubGuids(res));
    RegisterEditorArtifactPaths(mount, CollectArtifactPaths(res));
    registry_.RegisterLooseSource(res.main_guid, asset_path);

    if (force)
        Post(TreeCommand::Kind::Reimported, asset_path, {}, res.main_guid);
    co_return {};
}

// ============================================================================
// Мутация дерева от FileWatcher: потоки-источники только кладут команды в очередь,
// а применяет их main thread в ApplyPendingTreeChanges() (начало кадра).
// ============================================================================

namespace {

struct PathParts {
    eastl::string_view parent;
    eastl::string_view name;
};

PathParts SplitPath(eastl::string_view full) {
    while (full.size() > 1 && (full.back() == '/' || full.back() == '\\'))
        full.remove_suffix(1);
    const size_t slash = full.find_last_of("\\/");
    if (slash == eastl::string_view::npos)
        return {eastl::string_view(), full};
    return {full.substr(0, slash), full.substr(slash + 1)};
}

}  // namespace

void AssetPipeline::Post(TreeCommand::Kind kind, eastl::string_view a, eastl::string_view b, uint64_t guid) {
    TreeCommand cmd{kind, strings_.Intern(a), b.empty() ? nullptr : strings_.Intern(b), guid};
    std::lock_guard lock(pending_mutex_);
    pending_.push_back(cmd);
}

void AssetPipeline::OnFileCreatedOrModified(const char* path) {
    // TODO: новый/изменённый файл => импорт (создание .meta, guid) => PostAssetReady(path, guid).
    // Дерево нельзя пополнять до того, как известен guid.
    (void) path;
}

void AssetPipeline::OnFileDeleted(const char* path) {
    Post(TreeCommand::Kind::Deleted, eastl::string_view(path), {}, 0);
}

void AssetPipeline::OnFileRenamed(const char* old_path, const char* new_path) {
    Post(TreeCommand::Kind::Renamed, eastl::string_view(old_path), eastl::string_view(new_path), 0);
}

void AssetPipeline::PostAssetReady(const char* path, uint64_t guid) {
    Post(TreeCommand::Kind::AssetReady, eastl::string_view(path), {}, guid);
}

eastl::vector<uint64_t> AssetPipeline::ApplyPendingTreeChanges() {
    eastl::vector<uint64_t> reimported;
    eastl::vector<TreeCommand> batch;
    {
        std::lock_guard lock(pending_mutex_);
        batch.swap(pending_);
    }
    if (batch.empty())
        return reimported;

    UiTree::Changes changes;
    for (const TreeCommand& cmd : batch) {
        switch (cmd.kind) {
            case TreeCommand::Kind::Deleted:
                ApplyDeleted(StringTable::View(cmd.a), changes);
                break;
            case TreeCommand::Kind::Renamed:
                ApplyRenamed(StringTable::View(cmd.a), StringTable::View(cmd.b), changes);
                break;
            case TreeCommand::Kind::AssetReady:
                ApplyAssetReady(StringTable::View(cmd.a), cmd.guid, changes);
                break;
            case TreeCommand::Kind::Reimported:
                reimported.push_back(cmd.guid);
                ++reimport_generation_;
                break;
        }
        ApplyPathChanges(changes);  // после КАЖДОЙ команды: следующая может зависеть от предыдущей
        strings_.Release(cmd.a);
        strings_.Release(cmd.b);
    }
    return reimported;
}

bool AssetPipeline::LocateFolder(eastl::string_view path, UiTree*& tree, uint32_t& idx) {
    for (UiTree* t : {&engine_tree_, &engine_shaders_tree_, &game_tree_, &game_shaders_tree_, &content_tree_,
                      &data_tree_, &editor_tree_}) {
        const uint32_t i = t->FindFolder(path);
        if (i != kNoFolder) {
            tree = t;
            idx = i;
            return true;
        }
    }
    return false;
}

void AssetPipeline::ApplyDeleted(eastl::string_view path, UiTree::Changes& changes) {
    UiTree* tree = nullptr;
    uint32_t idx = kNoFolder;

    if (LocateFolder(path, tree, idx)) {  // удалена папка
        tree->RemoveFolder(idx, &changes);
        return;
    }
    const PathParts p = SplitPath(path);  // удалён файл
    if (LocateFolder(p.parent, tree, idx))
        tree->RemoveFile(idx, p.name, &changes);
}

void AssetPipeline::ApplyRenamed(eastl::string_view old_path, eastl::string_view new_path, UiTree::Changes& changes) {
    const PathParts from = SplitPath(old_path);
    const PathParts to = SplitPath(new_path);
    const bool same_parent = PathId(from.parent) == PathId(to.parent);

    UiTree* tree = nullptr;
    uint32_t idx = kNoFolder;

    if (LocateFolder(old_path, tree, idx)) {  // папка
        if (!same_parent) {
            const uint32_t new_parent = tree->EnsureFolder(to.parent);
            if (new_parent == kNoFolder || !tree->MoveFolder(idx, new_parent, &changes))
                return;
        }
        tree->RenameFolder(idx, to.name, &changes);
        return;
    }

    if (!LocateFolder(from.parent, tree, idx))  // файл
        return;
    const uint32_t src_folder = idx;
    if (!same_parent) {
        const uint32_t dst_folder = tree->EnsureFolder(to.parent);
        if (dst_folder == kNoFolder || !tree->MoveFile(src_folder, from.name, dst_folder, &changes))
            return;
        idx = dst_folder;
    }
    tree->RenameFile(idx, from.name, to.name, &changes);
}

void AssetPipeline::ApplyAssetReady(eastl::string_view path, uint64_t guid, UiTree::Changes&) {
    const PathParts p = SplitPath(path);
    // Только ассеты: у авторитетных файлов (content, data) нет guid.
    for (UiTree* t : {&game_tree_, &engine_tree_, &game_shaders_tree_, &engine_shaders_tree_}) {
        const uint32_t folder = t->EnsureFolder(p.parent);  // kNoFolder, если путь не из этого дерева
        if (folder == kNoFolder)
            continue;
        t->AddFile(folder, p.name, guid);
        std::lock_guard lock(db_mutex_);
        path_to_guid_[PathId(path)] = guid;
        guid_to_path_[guid] = eastl::string(path.data(), path.size());
        return;
    }
}

// Синхронизирует path_to_guid_ с тем, что дерево переименовало/удалило.
void AssetPipeline::ApplyPathChanges(UiTree::Changes& changes) {
    if (changes.empty())
        return;
    {
        std::lock_guard lock(db_mutex_);
        for (const UiTree::PathChange& c : changes) {
            auto it = path_to_guid_.find(c.old_hash);
            if (it == path_to_guid_.end())
                continue;
            const uint64_t guid = it->second;
            path_to_guid_.erase(it);
            if (c.new_hash != 0)
                path_to_guid_[c.new_hash] = guid;
        }
    }
    changes.clear();
}

}  // namespace tryeditor