#include "editor/BuildSystem.hpp"

#include <EASTL/algorithm.h>
#include <EASTL/hash_map.h>
#include <EASTL/hash_set.h>
#include <EASTL/string_view.h>
#include <cerrno>
#include <cstdio>
#include <fstream>

#if defined(_WIN32)
#include <direct.h>
#else
#include <sys/stat.h>
#endif

#include "engine/graphics/MaterialConfig.hpp"
#include "engine/platform/Directory.hpp"
#include "engine/resources/AssetBytes.hpp"
#include "engine/resources/ConfigFormat.hpp"
#include "engine/resources/ContentAssets.hpp"
#include "engine/resources/binary/AssetPakBinary.hpp"
#include "engine/resources/binary/MeshBinary.hpp"

namespace tryeditor {
namespace {

using namespace tryengine::resources;
using tryengine::async::Task;

constexpr uint64_t BUNDLE_VERSION = 1;

bool StartsWith(eastl::string_view value, eastl::string_view prefix) {
    return value.size() >= prefix.size() && value.substr(0, prefix.size()) == prefix;
}

bool EndsWith(eastl::string_view value, eastl::string_view suffix) {
    return value.size() >= suffix.size() && value.substr(value.size() - suffix.size()) == suffix;
}

// Авторский путь из бандла (`content/...`, `assets/...`) в ключ реестра: `game/...`.
// Идентичность всё равно uid; путь здесь — только способ его найти на сборке. Путь,
// который уже называет слой (`game/...`, `engine_content/...`), остаётся как есть.
eastl::string RepoPath(eastl::string_view path) {
    if (path.empty())
        return {};
    if (path[0] == '/' || StartsWith(path, "game/") || StartsWith(path, "engine_content/"))
        return eastl::string(path);
    eastl::string result("game/");
    result.append(path.data(), path.size());
    return result;
}

// Вид ресурса выводится из расширения источника: это единственное место, где он задан.
eastl::string KindOfSource(eastl::string_view path) {
    if (EndsWith(path, ".scene"))
        return "scene";
    if (EndsWith(path, ".prefab"))
        return "prefab";
    if (EndsWith(path, ".png") || EndsWith(path, ".jpg") || EndsWith(path, ".jpeg"))
        return "texture";
    if (EndsWith(path, ".ttf"))
        return "font";
    if (EndsWith(path, ".mat"))
        return "material";
    if (EndsWith(path, ".mesh"))
        return "mesh";
    if (EndsWith(path, ".slang"))
        return "shader";
    return {};
}

bool IsDocumentKind(eastl::string_view kind) {
    return kind == "scene" || kind == "prefab";
}

eastl::string ReadTextFile(const eastl::string& path) {
    std::ifstream file(path.c_str(), std::ios::binary);
    if (!file.is_open())
        return {};
    file.seekg(0, std::ios::end);
    const std::streamoff size = file.tellg();
    file.seekg(0, std::ios::beg);
    if (size <= 0)
        return {};
    eastl::string text(static_cast<size_t>(size), '\0');
    file.read(text.data(), size);
    if (!file.good())
        return {};
    return text;
}

bool EnsureDirectory(const eastl::string& path) {
#if defined(_WIN32)
    if (_mkdir(path.c_str()) == 0)
        return true;
#else
    if (mkdir(path.c_str(), 0755) == 0)
        return true;
#endif
    // Уже существует — тоже успех.
    return errno == EEXIST;
}

// Имя бандла — имя файла и имя пака: `game/bundles/<имя>.bundle` -> `<имя>.pak`. Набор
// символов узкий, потому что по этому имени окно редактора пишет файл.
bool IsPlainBundleName(eastl::string_view name) {
    if (name.empty() || name.size() > 128 || name[0] == '.')
        return false;
    for (const char c : name) {
        const bool ok =
            (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
        if (!ok)
            return false;
    }
    return true;
}

struct BundleScan {
    eastl::vector<eastl::string> files;          // game/bundles/<name>.bundle
    eastl::vector<eastl::string> uid_conflicts;  // game/bundles/<name>.bundle.uid
};

// Единственный обход `game/bundles`: его делят сборка, Play (loose-бандлы) и окно бандлов,
// поэтому проверка «у бандла нет .uid» живёт здесь, а не только в сборке.
bool ScanBundles(BundleScan& scan) {
    const bool readable = tryengine::filesystem::ReadDirectory(
        "game/bundles", [&](eastl::string_view name, tryengine::filesystem::EntryKind kind) {
            if (kind != tryengine::filesystem::EntryKind::File)
                return;
            eastl::string path("game/bundles/");
            path.append(name.data(), name.size());
            if (EndsWith(name, ".uid")) {
                scan.uid_conflicts.push_back(eastl::move(path));
                return;
            }
            if (EndsWith(name, ".bundle"))
                scan.files.push_back(eastl::move(path));
        });
    eastl::sort(scan.files.begin(), scan.files.end());
    eastl::sort(scan.uid_conflicts.begin(), scan.uid_conflicts.end());
    return readable;
}

// "game/bundles/game.bundle" -> "game"
eastl::string BundleStemOf(eastl::string_view file) {
    const size_t slash = file.rfind('/');
    eastl::string_view name = slash == eastl::string_view::npos ? file : file.substr(slash + 1);
    if (EndsWith(name, ".bundle"))
        name = name.substr(0, name.size() - 7);
    return eastl::string(name.data(), name.size());
}

eastl::string BundleFilePath(eastl::string_view name) {
    eastl::string path("game/bundles/");
    path.append(name.data(), name.size());
    path += ".bundle";
    return path;
}

eastl::string ConfigString(const ConfigField* field) {
    if (!field)
        return {};
    if (const auto* value = eastl::get_if<eastl::string>(&field->value))
        return *value;
    return {};
}

struct BundleRef {
    eastl::string key;
    // Авторский путь в том виде, в каком его написал бандл (`content/...`, `assets/...`).
    eastl::string path;
    eastl::string kind;
    uint64_t id = 0;
};

struct BundleDoc {
    eastl::string file;
    eastl::string name;
    eastl::vector<eastl::string> requires_bundles;
    eastl::vector<BundleRef> documents;
    eastl::vector<BundleRef> assets;
};

enum class ResKind { Content, Material, Mesh, Shader, Texture, Font, Clip };

struct Plan {
    BundleDoc doc;
    eastl::hash_map<uint64_t, ResKind> needs;
    // Вложенные префабы этого бандла: проверяются после раскладки, а не пакуются здесь.
    eastl::vector<uint64_t> prefab_deps;
};

bool ParseBundle(const eastl::string& path, const eastl::string& text, AssetRegistry& registry, BundleDoc& out,
                 eastl::string& error) {
    auto parsed = ParseConfig(eastl::string_view(text.data(), text.size()));
    if (!parsed.has_value()) {
        error = tryengine::fmt::format("parse: {}", parsed.error().Message());
        return false;
    }

    out.file = path;

    const uint64_t version = content_detail::ConfigUInt64(FindField(*parsed, "version"));
    if (version != BUNDLE_VERSION) {
        error = tryengine::fmt::format("unsupported version {} (expected {})", version, BUNDLE_VERSION);
        return false;
    }

    out.name = ConfigString(FindField(*parsed, "name"));
    if (out.name.empty()) {
        error = "a bundle needs a non-empty 'name'";
        return false;
    }
    if (out.name.size() > 128 || out.name[0] == '.') {
        error = tryengine::fmt::format("invalid bundle name '{}'", out.name.c_str());
        return false;
    }

    if (const ConfigField* requires_field = FindField(*parsed, "requires")) {
        const ConfigArray* requires_array = GetArray(requires_field->value);
        if (!requires_array) {
            error = "'requires' must be an array";
            return false;
        }
        for (const auto& element : requires_array->elements) {
            const eastl::string required = ConfigString(&element);
            if (required.empty() || required == out.name) {
                error = "every 'requires' entry must be a non-empty bundle name, not itself";
                return false;
            }
            if (eastl::find(out.requires_bundles.begin(), out.requires_bundles.end(), required) ==
                out.requires_bundles.end())
                out.requires_bundles.push_back(required);
        }
    }

    auto parse_list = [&](const char* field_name, bool documents, eastl::vector<BundleRef>& refs) -> bool {
        const ConfigField* field = FindField(*parsed, field_name);
        if (!field)
            return true;
        const ConfigArray* array = GetArray(field->value);
        if (!array) {
            error = tryengine::fmt::format("'{}' must be an array", field_name);
            return false;
        }

        for (const auto& element : array->elements) {
            const ConfigObject* object = GetObject(element.value);
            if (!object) {
                error = tryengine::fmt::format("every '{}' entry must be an object", field_name);
                return false;
            }

            BundleRef ref;
            ref.key = ConfigString(FindField(*object, "key"));
            ref.path = ConfigString(FindField(*object, "path"));
            if (ref.key.empty() || ref.path.empty()) {
                error = tryengine::fmt::format("every '{}' entry needs 'key' and 'path'", field_name);
                return false;
            }

            ref.kind = KindOfSource(ref.path);
            if (ref.kind.empty()) {
                error = tryengine::fmt::format(
                    "'{}' has an unknown extension; expected scene, prefab, png, ttf, mat or mesh", ref.path.c_str());
                return false;
            }
            if (documents != IsDocumentKind(ref.kind)) {
                error = tryengine::fmt::format("'{}' is a {}, which does not belong in '{}'", ref.path.c_str(),
                                               ref.kind.c_str(), field_name);
                return false;
            }

            const auto id = registry.ResolvePath(RepoPath(ref.path));
            if (!id.has_value() || *id == 0) {
                error = tryengine::fmt::format("'{}' is not a registered asset", ref.path.c_str());
                return false;
            }
            ref.id = *id;
            refs.push_back(eastl::move(ref));
        }
        return true;
    };

    if (!parse_list("documents", true, out.documents))
        return false;
    if (!parse_list("assets", false, out.assets))
        return false;

    // Каталог бандла — одно пространство ключей: документ и ассет не могут делить ключ.
    eastl::hash_set<eastl::string> keys;
    for (const auto& ref : out.documents) {
        if (!keys.insert(ref.key).second) {
            error = tryengine::fmt::format("key '{}' is declared twice", ref.key.c_str());
            return false;
        }
    }
    for (const auto& ref : out.assets) {
        if (!keys.insert(ref.key).second) {
            error = tryengine::fmt::format("key '{}' is declared twice", ref.key.c_str());
            return false;
        }
    }

    return true;
}

// Топологический порядок с глубиной; одновременно проверяет существование родителей и
// отсутствие циклов. Глубина нужна, чтобы выбрать ближайшего общего предка при раскладке.
bool OrderPlans(eastl::vector<Plan>& plans, eastl::vector<int>& depth, eastl::string& error) {
    const size_t count = plans.size();
    depth.assign(count, 0);

    eastl::hash_map<eastl::string, size_t> index;
    for (size_t i = 0; i < count; ++i) {
        auto inserted = index.emplace(plans[i].doc.name, i);
        if (!inserted.second) {
            error = tryengine::fmt::format("bundle '{}' is declared twice", plans[i].doc.name.c_str());
            return false;
        }
    }

    for (const auto& plan : plans) {
        for (const auto& required : plan.doc.requires_bundles) {
            if (index.find(required) == index.end()) {
                error = tryengine::fmt::format("bundle '{}' requires unknown bundle '{}'", plan.doc.name.c_str(),
                                               required.c_str());
                return false;
            }
        }
    }

    eastl::vector<uint8_t> color(count, 0);
    auto visit = [&](auto&& self, size_t i) -> bool {
        if (color[i] == 1) {
            error = tryengine::fmt::format("bundle '{}' is part of a 'requires' cycle", plans[i].doc.name.c_str());
            return false;
        }
        if (color[i] == 2)
            return true;

        color[i] = 1;
        int deepest = 0;
        for (const auto& required : plans[i].doc.requires_bundles) {
            const size_t j = index[required];
            if (!self(self, j))
                return false;
            deepest = eastl::max(deepest, depth[j] + 1);
        }
        color[i] = 2;
        depth[i] = deepest;
        return true;
    };

    for (size_t i = 0; i < count; ++i)
        if (!visit(visit, i))
            return false;
    return true;
}

void BuildAncestors(const eastl::vector<Plan>& plans, eastl::vector<eastl::vector<uint8_t>>& ancestors) {
    const size_t count = plans.size();
    ancestors.assign(count, eastl::vector<uint8_t>(count, 0));

    eastl::hash_map<eastl::string, size_t> index;
    for (size_t i = 0; i < count; ++i)
        index.emplace(plans[i].doc.name, i);

    for (size_t i = 0; i < count; ++i) {
        eastl::vector<size_t> stack{i};
        while (!stack.empty()) {
            const size_t current = stack.back();
            stack.pop_back();
            if (ancestors[i][current] != 0)
                continue;
            ancestors[i][current] = 1;
            for (const auto& required : plans[current].doc.requires_bundles)
                stack.push_back(index[required]);
        }
    }
}

void AddNeed(Plan& plan, uint64_t id, ResKind kind) {
    if (id != 0)
        plan.needs[id] = kind;
}

// Материал по умолчанию из артефакта меша (0, если его нет или артефакт не читается).
Task<uint64_t> ReadMeshDefaultMaterial(AsyncFileManager& file_manager, AssetRegistry& registry, uint64_t mesh_id) {
    auto bytes = co_await ReadAssetBytes(file_manager, registry, mesh_id);
    if (!bytes.has_value())
        co_return 0;

    auto header = MeshBinary::UnpackHeader(eastl::span<const uint8_t>(bytes->data(), bytes->size()));
    if (!header.has_value())
        co_return 0;

    co_return header->default_material;
}

}  // namespace

eastl::vector<eastl::string> BuildSystem::ListBundles(eastl::vector<eastl::string>* uid_conflicts) {
    BundleScan scan;
    if (!ScanBundles(scan))
        LogError(LogCategory::Importer, "cannot open 'game/bundles'");
    if (uid_conflicts)
        *uid_conflicts = eastl::move(scan.uid_conflicts);

    eastl::vector<eastl::string> names;
    names.reserve(scan.files.size());
    for (const auto& file : scan.files)
        names.push_back(BundleStemOf(file));
    return names;
}

bool BuildSystem::ReadBundleText(eastl::string_view name, eastl::string& out) {
    if (!IsPlainBundleName(name))
        return false;
    out = ReadTextFile(BundleFilePath(name));
    return !out.empty();
}

bool BuildSystem::WriteBundleText(eastl::string_view name, eastl::string_view text) {
    if (!IsPlainBundleName(name) || text.empty())
        return false;
    if (!EnsureDirectory("game/bundles"))
        return false;

    std::ofstream file(BundleFilePath(name).c_str(), std::ios::binary | std::ios::trunc);
    if (!file.is_open())
        return false;
    file.write(text.data(), static_cast<std::streamsize>(text.size()));
    return file.good();
}

void BuildSystem::RegisterLooseBundles() {
    auto& registry = res_m_.GetAssetRegistry();

    BundleScan scan;
    if (!ScanBundles(scan)) {
        LogError(LogCategory::Importer, "cannot open 'game/bundles'");
        return;
    }
    for (const auto& uid_file : scan.uid_conflicts)
        LogError(LogCategory::Importer, "bundles/ must not have uid sidecars: '{}'", uid_file.c_str());

    const eastl::vector<eastl::string>& bundle_files = scan.files;
    for (const auto& file : bundle_files) {
        const eastl::string text = ReadTextFile(file);
        if (text.empty()) {
            LogError(LogCategory::Importer, "bundle '{}' is empty or unreadable", file.c_str());
            continue;
        }

        BundleDoc doc;
        eastl::string error;
        if (!ParseBundle(file, text, registry, doc, error)) {
            LogError(LogCategory::Importer, "bundle '{}': {}", file.c_str(), error.c_str());
            continue;
        }

        AssetBundle bundle;
        bundle.name = doc.name;
        bundle.requires_bundles = doc.requires_bundles;
        for (const auto& ref : doc.documents)
            bundle.entries.push_back(AssetCatalogEntry{ref.key, ref.kind, ref.id, ref.path});
        for (const auto& ref : doc.assets)
            bundle.entries.push_back(AssetCatalogEntry{ref.key, ref.kind, ref.id, ref.path});
        registry.AddBundle(eastl::move(bundle));
    }

    LogInfo(LogCategory::Importer, "registered {} loose bundle(s) from game/bundles", bundle_files.size());
}

Task<void> BuildSystem::Build(const char* build_directory, ContentDependencySchema schema) {
    if (!build_directory || !*build_directory)
        co_return LogAndMakeError("BuildSystem: build directory is empty");
    if (schema.fields.empty())
        co_return LogAndMakeError("BuildSystem: scripts exported no content dependency schema");

    auto& registry = res_m_.GetAssetRegistry();

    // 1. Единственный вход сборки — `game/bundles/*.bundle`. Список сцен в настройках
    // редактора больше не участвует: что грузится, решает бандл.
    BundleScan scan;
    if (!ScanBundles(scan))
        co_return LogAndMakeError("BuildSystem: cannot open 'game/bundles'");
    // У бандла нет идентичности: `.uid` рядом с ним означает, что файл зарегистрировали
    // как контент. Сборка не догадывается, что с ним делать, и останавливается.
    if (!scan.uid_conflicts.empty()) {
        for (const auto& uid_file : scan.uid_conflicts)
            LogError(LogCategory::Importer, "bundles/ must not have uid sidecars: '{}'", uid_file.c_str());
        co_return LogAndMakeError("BuildSystem: {} uid sidecar(s) under game/bundles", scan.uid_conflicts.size());
    }

    const eastl::vector<eastl::string>& bundle_files = scan.files;
    if (bundle_files.empty())
        co_return LogAndMakeError("BuildSystem: no *.bundle files under game/bundles");

    eastl::vector<Plan> plans;
    plans.reserve(bundle_files.size());
    for (const auto& file : bundle_files) {
        const eastl::string text = ReadTextFile(file);
        if (text.empty()) {
            LogError(LogCategory::Importer, "bundle '{}' is empty or unreadable", file.c_str());
            co_return LogAndMakeError("BuildSystem: bundle '{}' is unreadable", file.c_str());
        }

        Plan plan;
        eastl::string error;
        if (!ParseBundle(file, text, registry, plan.doc, error)) {
            LogError(LogCategory::Importer, "bundle '{}': {}", file.c_str(), error.c_str());
            co_return LogAndMakeError("BuildSystem: bundle '{}' is invalid", file.c_str());
        }
        plans.push_back(eastl::move(plan));
    }

    // 2. Иерархия: имена существуют, циклов нет; глубина понадобится для раскладки.
    eastl::vector<int> depth;
    eastl::string order_error;
    if (!OrderPlans(plans, depth, order_error)) {
        LogError(LogCategory::Importer, "{}", order_error.c_str());
        co_return LogAndMakeError("BuildSystem: bundle hierarchy is invalid");
    }

    // 3. Документы и ассеты: читаем тексты, собираем прямые зависимости.
    //    Текст документа понадобится и при упаковке, поэтому держим его здесь.
    eastl::hash_map<uint64_t, eastl::vector<uint8_t>> document_bytes;
    eastl::hash_set<uint64_t> material_ids;
    eastl::hash_set<uint64_t> mesh_ids;

    for (auto& plan : plans) {
        for (const auto& ref : plan.doc.documents) {
            auto bytes = co_await ReadAssetBytes(file_m_, registry, ref.id);
            if (!bytes.has_value()) {
                LogError(LogCategory::Importer, "bundle '{}': '{}' is not readable", plan.doc.name.c_str(),
                         ref.path.c_str());
                co_return LogAndMakeError("BuildSystem: document '{}' is not readable", ref.path.c_str());
            }

            ContentDependencies deps;
            CollectContentDependencies(eastl::string_view(reinterpret_cast<const char*>(bytes->data()), bytes->size()),
                                       schema, deps);
            for (const uint64_t mesh : deps.meshes) {
                AddNeed(plan, mesh, ResKind::Mesh);
                mesh_ids.insert(mesh);
            }
            for (const uint64_t material : deps.materials) {
                AddNeed(plan, material, ResKind::Material);
                material_ids.insert(material);
            }
            for (const uint64_t heightmap : deps.heightmaps)
                AddNeed(plan, heightmap, ResKind::Texture);
            for (const uint64_t clips : deps.clips)
                AddNeed(plan, clips, ResKind::Clip);
            for (const uint64_t prefab : deps.prefabs)
                plan.prefab_deps.push_back(prefab);

            document_bytes[ref.id] = eastl::move(*bytes);
            AddNeed(plan, ref.id, ResKind::Content);
        }

        for (const auto& ref : plan.doc.assets) {
            if (ref.kind == "material") {
                AddNeed(plan, ref.id, ResKind::Material);
                material_ids.insert(ref.id);
            } else if (ref.kind == "mesh") {
                AddNeed(plan, ref.id, ResKind::Mesh);
                mesh_ids.insert(ref.id);
            } else if (ref.kind == "texture") {
                AddNeed(plan, ref.id, ResKind::Texture);
            } else if (ref.kind == "font") {
                AddNeed(plan, ref.id, ResKind::Font);
            } else if (ref.kind == "shader") {
                AddNeed(plan, ref.id, ResKind::Shader);
            }
        }
    }

    // 4. Меши тянут материал по умолчанию; материалы — шейдер и текстуры. Материал
    //    добавляется в те бандлы, которые нуждаются в меше/материале, и дальше
    //    раскладывается общим предком вместе с ними.
    eastl::hash_map<uint64_t, uint64_t> mesh_default_material;
    for (const uint64_t mesh : mesh_ids) {
        auto material_result = co_await ReadMeshDefaultMaterial(file_m_, registry, mesh);
        if (!material_result.has_value() || *material_result == 0)
            continue;
        const uint64_t material = *material_result;
        mesh_default_material[mesh] = material;
        material_ids.insert(material);
    }

    for (auto& plan : plans) {
        eastl::vector<uint64_t> default_materials;
        for (const auto& need : plan.needs) {
            if (need.second != ResKind::Mesh)
                continue;
            auto it = mesh_default_material.find(need.first);
            if (it != mesh_default_material.end())
                default_materials.push_back(it->second);
        }
        for (const uint64_t material : default_materials)
            if (plan.needs.find(material) == plan.needs.end())
                AddNeed(plan, material, ResKind::Material);
    }

    struct MaterialDeps {
        uint64_t shader = 0;
        eastl::vector<uint64_t> textures;
    };

    eastl::hash_map<uint64_t, MaterialDeps> material_deps;
    for (const uint64_t material : material_ids) {
        auto bytes = co_await ReadAssetBytes(file_m_, registry, material);
        if (!bytes.has_value()) {
            LogError(LogCategory::Importer, "material {} is not readable", material);
            co_return LogAndMakeError("BuildSystem: material {} is not readable", material);
        }

        auto config =
            tryengine::graphics::ParseMaterialConfig(eastl::span<const uint8_t>(bytes->data(), bytes->size()));
        if (!config.has_value()) {
            LogError(LogCategory::Importer, "material {}: {}", material, config.error().Message());
            co_return LogAndMakeError("BuildSystem: material {} is invalid", material);
        }

        MaterialDeps deps;
        deps.shader = config->shader;
        for (const auto& field : config->textures.fields)
            if (const auto* texture = eastl::get_if<uint64_t>(&field.value); texture && *texture != 0)
                deps.textures.push_back(*texture);
        material_deps[material] = eastl::move(deps);
    }

    for (auto& plan : plans) {
        eastl::vector<uint64_t> materials;
        for (const auto& need : plan.needs)
            if (need.second == ResKind::Material)
                materials.push_back(need.first);

        for (const uint64_t material : materials) {
            auto it = material_deps.find(material);
            if (it == material_deps.end())
                continue;
            for (const uint64_t texture : it->second.textures)
                AddNeed(plan, texture, ResKind::Texture);
            if (it->second.shader != 0)
                AddNeed(plan, it->second.shader, ResKind::Shader);
        }
    }

    // 5. Раскладка: ресурс уезжает в ближайшего общего предка всех его потребителей.
    //    Нет общего предка — два несвязанных бандла делят ресурс, и это ошибка сборки,
    //    которую пользователь чинит, подняв ресурс в общий бандл или связав бандлы.
    eastl::vector<eastl::vector<uint8_t>> ancestors;
    BuildAncestors(plans, ancestors);

    eastl::hash_map<uint64_t, ResKind> union_needs;
    for (const auto& plan : plans)
        for (const auto& need : plan.needs)
            union_needs[need.first] = need.second;

    eastl::hash_map<uint64_t, size_t> home;
    eastl::hash_map<uint64_t, eastl::vector<size_t>> consumers_by_id;
    for (size_t i = 0; i < plans.size(); ++i)
        for (const auto& need : plans[i].needs)
            consumers_by_id[need.first].push_back(i);

    for (const auto& entry : union_needs) {
        const uint64_t id = entry.first;
        const auto& consumers = consumers_by_id[id];

        size_t best = plans.size();
        int best_depth = -1;
        for (size_t candidate = 0; candidate < plans.size(); ++candidate) {
            bool common = true;
            for (const size_t consumer : consumers) {
                if (ancestors[consumer][candidate] == 0) {
                    common = false;
                    break;
                }
            }
            if (common && depth[candidate] > best_depth) {
                best = candidate;
                best_depth = depth[candidate];
            }
        }

        if (best == plans.size()) {
            eastl::string names;
            for (const size_t consumer : consumers) {
                if (!names.empty())
                    names += ", ";
                names += plans[consumer].doc.name;
            }
            LogError(LogCategory::Importer,
                     "asset {} is needed by unrelated bundles ({}); declare it in a bundle both require", id,
                     names.c_str());
            co_return LogAndMakeError("BuildSystem: asset {} has no common bundle", id);
        }
        home[id] = best;
    }

    // 6. Вложенный префаб обязан приехать в самом бандле или у его предка: иначе сцена
    //    ссылается на документ, которого в загруженном наборе нет.
    for (size_t consumer = 0; consumer < plans.size(); ++consumer) {
        for (const uint64_t prefab : plans[consumer].prefab_deps) {
            bool satisfied = false;
            for (size_t declaring = 0; declaring < plans.size() && !satisfied; ++declaring) {
                if (ancestors[consumer][declaring] == 0)
                    continue;
                satisfied = eastl::any_of(plans[declaring].doc.documents.begin(), plans[declaring].doc.documents.end(),
                                          [prefab](const BundleRef& ref) { return ref.id == prefab; });
            }
            if (!satisfied) {
                LogError(LogCategory::Importer, "bundle '{}' instantiates prefab uid {} that no loaded bundle declares",
                         plans[consumer].doc.name.c_str(), prefab);
                co_return LogAndMakeError("BuildSystem: bundle '{}' has an unsatisfied prefab reference",
                                          plans[consumer].doc.name.c_str());
            }
        }
    }

    // 7. Пишем по одному паку на бандл. Каталог остаётся там, где бандл его объявил;
    //    байты ресурса — там, куда его положил общий предок.
    const eastl::string output_dir = tryengine::fmt::format("{}/bundles", build_directory);
    if (!EnsureDirectory(build_directory) || !EnsureDirectory(output_dir))
        co_return LogAndMakeError("BuildSystem: cannot create '{}'", output_dir.c_str());

    for (size_t i = 0; i < plans.size(); ++i) {
        AssetPak pak;
        pak.name = plans[i].doc.name;
        pak.requires_bundles = plans[i].doc.requires_bundles;

        for (const auto& ref : plans[i].doc.documents)
            pak.catalog.push_back(AssetCatalogEntry{ref.key, ref.kind, ref.id, ref.path});
        for (const auto& ref : plans[i].doc.assets)
            pak.catalog.push_back(AssetCatalogEntry{ref.key, ref.kind, ref.id, ref.path});

        eastl::vector<uint64_t> placed;
        placed.reserve(plans[i].needs.size());
        for (const auto& need : plans[i].needs)
            if (home[need.first] == i)
                placed.push_back(need.first);
        eastl::sort(placed.begin(), placed.end());

        for (const uint64_t id : placed) {
            const ResKind kind = plans[i].needs[id];

            if (kind == ResKind::Content) {
                auto it = document_bytes.find(id);
                if (it == document_bytes.end())
                    co_return LogAndMakeError("BuildSystem: document {} was not read", id);
                pak.contents.push_back(id);
                pak.contents_data.push_back(eastl::move(it->second));
                document_bytes.erase(it);
                if (auto source = registry.AssetPathOf(id); source.has_value())
                    pak.paths.push_back(AssetPakContentPath{id, eastl::move(*source)});
                continue;
            }

            auto bytes = co_await ReadAssetBytes(file_m_, registry, id);
            if (!bytes.has_value()) {
                LogError(LogCategory::Importer, "bundle '{}': asset {} is not readable", pak.name.c_str(), id);
                co_return LogAndMakeError("BuildSystem: asset {} is not readable", id);
            }

            if (auto source = registry.AssetPathOf(id); source.has_value())
                pak.paths.push_back(AssetPakContentPath{id, eastl::move(*source)});

            switch (kind) {
                case ResKind::Material:
                    pak.mats.push_back(id);
                    pak.mats_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Mesh:
                    pak.meshes.push_back(id);
                    pak.meshes_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Shader:
                    pak.shaders.push_back(id);
                    pak.shaders_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Texture:
                    pak.textures.push_back(id);
                    pak.textures_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Font:
                    pak.fonts.push_back(id);
                    pak.fonts_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Clip:
                    pak.clips.push_back(id);
                    pak.clips_data.push_back(eastl::move(*bytes));
                    break;
                case ResKind::Content:
                    break;
            }
        }

        auto pak_binary = AssetPakBinary::Pack(pak);
        const eastl::string pak_path = tryengine::fmt::format("{}/{}.pak", output_dir.c_str(), pak.name.c_str());
        tryengine::resources::FileHandle handle = file_m_.WriteChunkAsync(pak_path, pak_binary);
        co_await handle;
        if (handle.IsFailed()) {
            LogError(LogCategory::Importer, "bundle '{}': failed to write '{}'", pak.name.c_str(), pak_path.c_str());
            co_return LogAndMakeError("BuildSystem: failed to write '{}'", pak_path.c_str());
        }

        LogInfo(LogCategory::Importer, "bundle '{}': {} documents, {} assets, {} meshes, {} materials",
                pak.name.c_str(), pak.contents.size(), pak.catalog.size(), pak.meshes.size(), pak.mats.size());
    }

    LogInfo(LogCategory::Importer, "BuildSystem: {} bundle(s) written to '{}'", plans.size(), output_dir.c_str());
    co_return {};
}

}  // namespace tryeditor
