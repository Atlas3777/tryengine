#pragma once

#include <EASTL/algorithm.h>
#include <EASTL/hash_map.h>
#include <EASTL/hash_set.h>
#include <EASTL/optional.h>
#include <EASTL/sort.h>
#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>
#include <mutex>

#include "engine/core/Log.hpp"
#include "engine/core/Random.hpp"
#include "engine/core/strings/Hash.hpp"
#include "engine/resources/AssetCatalog.hpp"
#include "engine/resources/AssetLocation.hpp"
#include "engine/resources/AssetRef.hpp"
#include "engine/resources/AssetUid.hpp"

namespace tryengine::resources {

class IAssetMissHandler {
public:
    virtual ~IAssetMissHandler() = default;
    virtual bool Defer(uint64_t guid, eastl::function<void()> retry) = 0;
    virtual void OnRegistered(uint64_t guid) = 0;
};

namespace detail {

// Ключ индекса «авторский путь -> id» — строка, а не её хеш: хеш может лежать только
// внутри таблицы, но не быть идентичностью. Прозрачные функторы дают поиск по
// `eastl::string_view` без создания временной строки.
struct PathHash {
    using is_transparent = void;

    size_t operator()(eastl::string_view v) const noexcept {
        uint64_t h = 14695981039346656037ull;
        for (const char c : v) {
            h ^= static_cast<uint8_t>(c);
            h *= 1099511628211ull;
        }
        return static_cast<size_t>(h);
    }

    size_t operator()(const eastl::string& s) const noexcept {
        return (*this)(eastl::string_view(s.data(), s.size()));
    }

    size_t operator()(const char* s) const noexcept {
        return (*this)(eastl::string_view(s));
    }
};

struct PathEqual {
    using is_transparent = void;

    static bool Same(eastl::string_view a, eastl::string_view b) {
        return a.size() == b.size() && eastl::equal(a.begin(), a.end(), b.begin());
    }

    bool operator()(const eastl::string& a, const eastl::string& b) const noexcept {
        return Same(eastl::string_view(a.data(), a.size()), eastl::string_view(b.data(), b.size()));
    }

    bool operator()(const eastl::string& a, eastl::string_view b) const noexcept {
        return Same(eastl::string_view(a.data(), a.size()), b);
    }

    bool operator()(eastl::string_view a, const eastl::string& b) const noexcept {
        return Same(a, eastl::string_view(b.data(), b.size()));
    }

    bool operator()(eastl::string_view a, eastl::string_view b) const noexcept {
        return Same(a, b);
    }
};

}  // namespace detail

// Runtime тип, который используется в билде, в отличие от asset pipeline.
// Идентичность ресурса — uint64_t и ничего другого: у импортируемого ассета это guid из
// `.meta`, у авторитетного файла — uid из `<файл>.uid` рядом с ним. Путь в id переводит
// только этот реестр, и только как индекс: сам id от пути не зависит и переживает
// переименование.
class AssetRegistry {
public:
    // Авторитетный файл (content/data) регистрируется по своему uid из sidecar-файла.
    // Файл, у которого uid нет, получает его здесь же (редактор), поэтому вызывающему не
    // нужно помнить о sidecar. Идемпотентно.
    uint64_t RegisterAuthoritative(eastl::string_view path) {
        uint64_t uid = EnsureAssetUid(path);
        if (uid == 0)
            return 0;

        uid = AdoptUid(path, uid);
        if (uid == 0)
            return 0;

        {
            std::lock_guard lock(mutex_);
            locations_[uid] = LooseFileLocation{eastl::string(path.data(), path.size()), AssetOrigin::Authoritative};
            IndexPath(path, uid);
        }
        if (miss_handler_)
            miss_handler_->OnRegistered(uid);
        return uid;
    }

    // Content-чанк пака: идентичность — uid, путь едет в паке рядом, чтобы редактор и
    // документы, которые всё ещё адресуют файл путём, находили его в игре.
    void RegisterPakContent(uint64_t uid, eastl::string_view path, const PakChunkLocation& location) {
        if (uid == 0)
            return;
        {
            std::lock_guard lock(mutex_);
            locations_[uid] = location;
            if (!path.empty()) {
                IndexPath(path, uid);
                // Путь чанка — единственный способ вернуть документу путь по uid: в игре
                // content/... адресуется uid, а очередь загрузчика и кеш документов — путём.
                pak_paths_[uid] = eastl::string(path.data(), path.size());
            }
        }
        if (miss_handler_)
            miss_handler_->OnRegistered(uid);
    }

    // Импортируемый ассет: авторский исходник (`game/assets/...`) тоже становится ключом
    // пути, чтобы документ бандла мог назвать файл путём, а не только `guid:`. Артефакт
    // индексируется отдельно (`RegisterLooseArtifact`), поэтому оба пути ведут к одному id.
    void RegisterLooseSource(uint64_t id, eastl::string_view path) {
        if (id == 0 || path.empty())
            return;
        std::lock_guard lock(mutex_);
        IndexPath(path, id);
    }

    void RegisterLooseArtifact(uint64_t guid, eastl::string path) {
        {
            std::lock_guard lock(mutex_);
            IndexPath(eastl::string_view(path.data(), path.size()), guid);
            locations_[guid] = LooseFileLocation{std::move(path), AssetOrigin::Imported};
        }
        if (miss_handler_)
            miss_handler_->OnRegistered(guid);
    }

    // Артефакт без собственного guid (editor/<main>/<sub>): sub в нём — вид артефакта,
    // а не идентичность, и он повторяется у всех ассетов. Поэтому id выводится из пути,
    // как у авторитетного файла, но происхождение остаётся Imported.
    void RegisterLooseArtifactPath(eastl::string_view path) {
        const uint64_t id = core::PathId(path);
        {
            std::lock_guard lock(mutex_);
            IndexPath(path, id);
            locations_[id] = LooseFileLocation{eastl::string(path.data(), path.size()), AssetOrigin::Imported};
        }
        if (miss_handler_)
            miss_handler_->OnRegistered(id);
    }

    // Файл переименован/перемещён на диске. Индекс старого пути снимается, новый путь
    // получает тот же id; у авторитетного файла меняется и путь, по которому его читают.
    void NotifyPathMoved(eastl::string_view old_path, eastl::string_view new_path) {
        std::lock_guard lock(mutex_);
        auto it = path_index_.find(old_path);
        if (it == path_index_.end())
            return;
        const uint64_t id = it->second;
        path_index_.erase(it);
        IndexPath(new_path, id);
        auto location = locations_.find(id);
        if (location == locations_.end())
            return;
        auto* loose = eastl::get_if<LooseFileLocation>(&location->second);
        if (loose && loose->origin == AssetOrigin::Authoritative)
            loose->path = eastl::string(new_path.data(), new_path.size());
    }

    // Файл удалён с диска: путь больше не должен резолвиться в старый id.
    void NotifyPathDeleted(eastl::string_view path) {
        std::lock_guard lock(mutex_);
        auto it = path_index_.find(path);
        if (it == path_index_.end())
            return;
        const uint64_t id = it->second;
        path_index_.erase(it);
        auto location = locations_.find(id);
        if (location == locations_.end())
            return;
        auto* loose = eastl::get_if<LooseFileLocation>(&location->second);
        if (loose && loose->origin == AssetOrigin::Authoritative)
            locations_.erase(location);
    }

    // Авторский путь -> id. Единственный способ получить id из пути: редактор резолвит
    // ссылку из сцены, игра — путь из пак-таблицы.
    eastl::optional<uint64_t> ResolvePath(eastl::string_view path) const {
        std::lock_guard lock(mutex_);
        auto it = path_index_.find(path);
        if (it != path_index_.end())
            return it->second;
        return eastl::nullopt;
    }

    // Авторская ссылка -> id: "guid:<u64>" самодостаточен, всё остальное — по пути.
    // nullopt — ссылка не распознана (битый формат guid или неизвестный путь).
    eastl::optional<uint64_t> ResolveRef(eastl::string_view ref) const {
        uint64_t id = 0;
        if (IsGuidRef(ref)) {
            // guid самодостаточен: ресурс может быть ещё не зарегистрирован (импорт идёт
            // асинхронно), и RequestLoad отложится через miss handler, а не потеряется.
            if (!ParseGuidRef(ref, id) || id == 0)
                return eastl::nullopt;
            return id;
        }
        return ResolvePath(ref);
    }

    // id -> авторская ссылка. Авторитетный файл отдаётся путём, всё остальное — guid:
    // так сохранённая сцена не зависит от раскладки artifacts/.
    eastl::optional<eastl::string> AssetRefOf(uint64_t id) const {
        if (id == 0)
            return eastl::nullopt;
        std::lock_guard lock(mutex_);
        auto it = locations_.find(id);
        if (it != locations_.end()) {
            if (const auto* loose = eastl::get_if<LooseFileLocation>(&it->second))
                if (loose->origin == AssetOrigin::Authoritative)
                    return loose->path;
        }
        return MakeGuidRef(id);
    }

    // id -> путь, по которому лежат байты: loose-файл или чанк пака. Это не авторская
    // ссылка (см. AssetRefOf), а адрес для загрузчика: документ называет uid, а очередь
    // документов и кеш адресуются путём. nullopt — ресурс не зарегистрирован.
    eastl::optional<eastl::string> AssetPathOf(uint64_t id) const {
        if (id == 0)
            return eastl::nullopt;
        std::lock_guard lock(mutex_);
        auto it = locations_.find(id);
        if (it == locations_.end())
            return eastl::nullopt;
        if (const auto* loose = eastl::get_if<LooseFileLocation>(&it->second))
            return loose->path;
        auto pak = pak_paths_.find(id);
        if (pak != pak_paths_.end())
            return pak->second;
        return eastl::nullopt;
    }

    // Импортируемый ресурс (в том числе запечённый в pak) — производный, его нельзя править
    // как авторитетный файл.
    bool IsImported(uint64_t id) const {
        std::lock_guard lock(mutex_);
        auto it = locations_.find(id);
        if (it == locations_.end())
            return false;
        if (const auto* loose = eastl::get_if<LooseFileLocation>(&it->second))
            return loose->origin == AssetOrigin::Imported;
        return true;
    }

    void RegisterPakArtifact(uint64_t guid, const PakChunkLocation& location) {
        {
            std::lock_guard lock(mutex_);
            locations_[guid] = location;
        }
        if (miss_handler_)
            miss_handler_->OnRegistered(guid);
    }

    eastl::optional<AssetLocation> GetAssetLocation(uint64_t guid) const {
        std::lock_guard lock(mutex_);
        auto it = locations_.find(guid);
        if (it != locations_.end())
            return it->second;
        return eastl::nullopt;
    }

    // Список авторитетных файлов, которые знает редактор. Пак листинга не хранит: пути
    // едут отдельной таблицей пак-контента. Список нужен только сборщику редактора,
    // чтобы обойти content/data.
    eastl::vector<eastl::string> AuthoritativePaths() const {
        std::lock_guard lock(mutex_);
        eastl::vector<eastl::string> paths;
        paths.reserve(locations_.size());

        for (const auto& entry : locations_) {
            if (const auto* loose = eastl::get_if<LooseFileLocation>(&entry.second))
                if (loose->origin == AssetOrigin::Authoritative)
                    paths.push_back(loose->path);
        }

        eastl::sort(paths.begin(), paths.end());
        paths.erase(eastl::unique(paths.begin(), paths.end()), paths.end());
        return paths;
    }

    // --- Каталог бандлов -----------------------------------------------------
    // Имя ресурса — виртуальный путь внутри бандла. Ключ не является идентичностью и не
    // участвует в выводе id: он только индексирует уже известные uid. Каталог
    // регистрируется по записям бандла и становится видимым для резолва только после
    // `MountBundle`: пак может быть уже смонтирован, но его имена — нет.
    //
    // Резолв:
    //   `key`            — по всем видимым бандлам; если ключ объявляют несвязанные
    //                      бандлы, это ошибка (нужен скоуп), если предок и потомок —
    //                      выигрывает потомок;
    //   `bundle::key`    — по бандлу и его предкам, ближайший к `bundle` выигрывает.
    // Скоуп никогда не монтирует бандл: загрузка остаётся явной.
    void AddBundle(AssetBundle bundle) {
        if (bundle.name.empty()) {
            LogError("catalog: a bundle needs a non-empty name");
            return;
        }
        eastl::hash_set<eastl::string> seen;
        eastl::vector<AssetCatalogEntry> unique;
        unique.reserve(bundle.entries.size());
        for (auto& entry : bundle.entries) {
            if (!seen.insert(entry.key).second) {
                LogError("catalog: bundle '{}' declares key '{}' twice; the first one is kept", bundle.name.c_str(),
                         entry.key.c_str());
                continue;
            }
            unique.push_back(eastl::move(entry));
        }
        bundle.entries = eastl::move(unique);

        std::lock_guard lock(mutex_);
        bundles_[bundle.name] = eastl::move(bundle);
        visible_cache_dirty_ = true;
    }

    bool HasBundle(eastl::string_view name) const {
        std::lock_guard lock(mutex_);
        return bundles_.find(eastl::string(name.data(), name.size())) != bundles_.end();
    }

    // Делает бандл и всех его предков видимыми для резолва. Идемпотентно. False — бандла
    // нет, цепочка предков битая или глубже 64 (цикл).
    bool MountBundle(eastl::string_view name) {
        std::lock_guard lock(mutex_);
        return MountBundleLocked(eastl::string(name.data(), name.size()), 0);
    }

    // `ref` — `key` или `bundle::key`. `kind` — ожидаемый вид (`""` — любой). При неудаче
    // заполняет `error` (если передан) и возвращает nullopt.
    eastl::optional<uint64_t> ResolveCatalog(eastl::string_view ref, eastl::string_view kind,
                                             eastl::string* error = nullptr) const {
        const AssetCatalogEntry* entry = ResolveCatalogEntry(ref, kind, error);
        return entry ? eastl::optional<uint64_t>(entry->id) : eastl::nullopt;
    }

    eastl::optional<eastl::string> CatalogKindOf(eastl::string_view ref, eastl::string* error = nullptr) const {
        const AssetCatalogEntry* entry = ResolveCatalogEntry(ref, "", error);
        if (!entry)
            return eastl::nullopt;
        return entry->kind;
    }

    // Видимые записи каталога в порядке ключа: перечисление для загрузчика.
    size_t VisibleCatalogCount() const {
        std::lock_guard lock(mutex_);
        EnsureVisibleCacheLocked();
        return visible_cache_.size();
    }

    AssetCatalogEntry VisibleCatalogAt(size_t index) const {
        std::lock_guard lock(mutex_);
        EnsureVisibleCacheLocked();
        if (index >= visible_cache_.size())
            return AssetCatalogEntry{};
        return visible_cache_[index];
    }

    // Вызывать до старта потоков. В game не вызывается.
    void SetMissHandler(IAssetMissHandler* h) {
        miss_handler_ = h;
    }

    bool TryDefer(uint64_t guid, eastl::function<void()> retry) {
        return miss_handler_ && miss_handler_->Defer(guid, std::move(retry));
    }

private:
    struct Candidate {
        const eastl::string* bundle;
        const AssetCatalogEntry* entry;
    };

    static bool SameText(eastl::string_view a, eastl::string_view b) {
        return a.size() == b.size() && eastl::equal(a.begin(), a.end(), b.begin());
    }

    static size_t FindScope(eastl::string_view ref) {
        for (size_t i = 0; i + 1 < ref.size(); ++i)
            if (ref[i] == ':' && ref[i + 1] == ':')
                return i;
        return eastl::string_view::npos;
    }

    bool MountBundleLocked(const eastl::string& name, int depth) {
        if (depth > 64) {
            LogError("catalog: bundle '{}' hierarchy is deeper than 64 or contains a cycle", name.c_str());
            return false;
        }
        if (visible_bundles_.find(name) != visible_bundles_.end())
            return true;

        auto it = bundles_.find(name);
        if (it == bundles_.end()) {
            LogError("catalog: bundle '{}' is not known", name.c_str());
            return false;
        }
        for (const auto& required : it->second.requires_bundles)
            if (!MountBundleLocked(required, depth + 1))
                return false;

        visible_bundles_.insert(name);
        visible_cache_dirty_ = true;
        return true;
    }

    bool IsAncestorLocked(const eastl::string& ancestor, const eastl::string& of, int depth) const {
        if (depth > 64 || ancestor == of)
            return false;
        auto it = bundles_.find(of);
        if (it == bundles_.end())
            return false;
        for (const auto& required : it->second.requires_bundles) {
            if (required == ancestor)
                return true;
            if (IsAncestorLocked(ancestor, required, depth + 1))
                return true;
        }
        return false;
    }

    void EnsureVisibleCacheLocked() const {
        if (!visible_cache_dirty_)
            return;
        visible_cache_.clear();
        for (const auto& bundle : bundles_) {
            if (visible_bundles_.find(bundle.first) == visible_bundles_.end())
                continue;
            for (const auto& entry : bundle.second.entries)
                visible_cache_.push_back(entry);
        }
        eastl::sort(visible_cache_.begin(), visible_cache_.end(),
                    [](const AssetCatalogEntry& a, const AssetCatalogEntry& b) { return a.key < b.key; });
        visible_cache_dirty_ = false;
    }

    const AssetCatalogEntry* ResolveCatalogEntry(eastl::string_view ref, eastl::string_view kind,
                                                 eastl::string* error) const {
        std::lock_guard lock(mutex_);
        return ResolveCatalogEntryLocked(ref, kind, error);
    }

    const AssetCatalogEntry* ResolveCatalogEntryLocked(eastl::string_view ref, eastl::string_view kind,
                                                       eastl::string* error) const {
        eastl::string_view scope;
        eastl::string_view key = ref;
        const size_t separator = FindScope(ref);
        if (separator != eastl::string_view::npos) {
            scope = ref.substr(0, separator);
            key = ref.substr(separator + 2);
        }
        while (!key.empty() && key[0] == '/')
            key.remove_prefix(1);

        auto fail = [&](eastl::string message) -> const AssetCatalogEntry* {
            if (error)
                *error = eastl::move(message);
            return nullptr;
        };

        const eastl::string key_text(key.data(), key.size());
        if (key.empty())
            return fail("catalog key is empty");

        const eastl::string scope_name(scope.data(), scope.size());
        if (!scope.empty() && visible_bundles_.find(scope_name) == visible_bundles_.end())
            return fail(eastl::string("bundle '") + scope_name + "' is not loaded");

        eastl::vector<Candidate> candidates;
        for (const auto& bundle : bundles_) {
            if (visible_bundles_.find(bundle.first) == visible_bundles_.end())
                continue;
            if (!scope.empty() && bundle.first != scope_name && !IsAncestorLocked(bundle.first, scope_name, 0))
                continue;
            for (const auto& entry : bundle.second.entries)
                if (SameText(entry.key, key))
                    candidates.push_back(Candidate{&bundle.first, &entry});
        }

        if (candidates.empty()) {
            if (scope.empty())
                return fail(eastl::string("no asset '") + key_text + "' in the loaded bundles");
            return fail(eastl::string("bundle '") + scope_name + "' has no asset '" + key_text + "'");
        }

        // Предок с тем же ключом перекрыт потомком; если перекрытий нет и кандидатов
        // больше одного, ключ неоднозначен и нужен явный скоуп.
        eastl::vector<const Candidate*> winners;
        for (size_t i = 0; i < candidates.size(); ++i) {
            bool shadowed = false;
            for (size_t j = 0; j < candidates.size(); ++j) {
                if (i == j)
                    continue;
                if (IsAncestorLocked(*candidates[i].bundle, *candidates[j].bundle, 0)) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed)
                winners.push_back(&candidates[i]);
        }

        if (winners.empty())
            return fail(eastl::string("asset '") + key_text + "' has no winner; the bundle hierarchy contains a cycle");

        if (winners.size() > 1) {
            eastl::string message = eastl::string("asset '") + key_text + "' is ambiguous: ";
            for (size_t i = 0; i < winners.size(); ++i) {
                if (i != 0)
                    message += ", ";
                message += *winners[i]->bundle;
                message += "::";
                message += winners[i]->entry->key;
            }
            return fail(eastl::move(message));
        }

        const AssetCatalogEntry& entry = *winners[0]->entry;
        if (!kind.empty() && !SameText(entry.kind, kind))
            return fail(eastl::string("'") + key_text + "' is a " + entry.kind + ", not a " +
                        eastl::string(kind.data(), kind.size()));
        return &entry;
    }

    void IndexPath(eastl::string_view path, uint64_t id) {
        auto it = path_index_.find(path);
        if (it != path_index_.end()) {
            it->second = id;
            return;
        }
        path_index_.emplace(eastl::string(path.data(), path.size()), id);
    }

    bool IsUidTakenByOther(uint64_t uid, eastl::string_view path) const {
        std::lock_guard lock(mutex_);
        auto it = locations_.find(uid);
        if (it == locations_.end())
            return false;
        const auto* loose = eastl::get_if<LooseFileLocation>(&it->second);
        if (!loose)
            return true;  // чанк пака или импортируемый ресурс с тем же id
        return !detail::PathEqual::Same(eastl::string_view(loose->path.data(), loose->path.size()), path);
    }

    // Скопированный файл приносит чужой sidecar: uid повторяется, и два файла слились бы
    // в один ресурс. Владелец остаётся у первого, копия получает новый uid и новый sidecar.
    uint64_t AdoptUid(eastl::string_view path, uint64_t uid) {
        for (int attempt = 0; attempt < 8; ++attempt) {
            if (!IsUidTakenByOther(uid, path))
                return uid;
            LogError(LogCategory::Importer, "AssetUid: '{}' repeats uid {} of another file; assigning a new one",
                     eastl::string(path.data(), path.size()).c_str(), uid);
            uint64_t fresh = core::random::GenerateInt64();
            if (fresh == 0 || IsUidTakenByOther(fresh, path))
                continue;
            if (!WriteAssetUid(path, fresh))
                return 0;
            uid = fresh;
        }
        LogError(LogCategory::Importer, "AssetUid: cannot assign a unique uid to '{}'",
                 eastl::string(path.data(), path.size()).c_str());
        return 0;
    }

    mutable std::mutex mutex_;
    eastl::hash_map<uint64_t, AssetLocation> locations_;
    // Авторский путь -> id. Ключ — строка: хеш внутри таблицы не является идентичностью.
    eastl::hash_map<eastl::string, uint64_t, detail::PathHash, detail::PathEqual> path_index_;
    // uid -> путь чанка пака. Loose-файл свой путь уже держит в AssetLocation.
    eastl::hash_map<uint64_t, eastl::string> pak_paths_;
    // Каталог: зарегистрированные бандлы, видимые (загруженные) имена и кеш перечисления.
    // Записи хранятся по бандлам, а не одной таблицей: иерархия и скоуп — часть резолва.
    eastl::hash_map<eastl::string, AssetBundle> bundles_;
    eastl::hash_set<eastl::string> visible_bundles_;
    mutable eastl::vector<AssetCatalogEntry> visible_cache_;
    mutable bool visible_cache_dirty_ = true;
    IAssetMissHandler* miss_handler_ = nullptr;
};

}  // namespace tryengine::resources
