#pragma once

#include <EASTL/algorithm.h>
#include <EASTL/hash_map.h>
#include <EASTL/optional.h>
#include <EASTL/sort.h>
#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>
#include <mutex>

#include "engine/core/Log.hpp"
#include "engine/core/Random.hpp"
#include "engine/core/strings/Hash.hpp"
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

    // Вызывать до старта потоков. В game не вызывается.
    void SetMissHandler(IAssetMissHandler* h) {
        miss_handler_ = h;
    }

    bool TryDefer(uint64_t guid, eastl::function<void()> retry) {
        return miss_handler_ && miss_handler_->Defer(guid, std::move(retry));
    }

private:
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
    IAssetMissHandler* miss_handler_ = nullptr;
};

}  // namespace tryengine::resources
