#pragma once

#include <EASTL/hash_map.h>
#include <EASTL/string.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <utility>

#include "engine/async/GlobalExecutors.hpp"
#include "engine/async/RunAndForget.hpp"
#include "engine/async/Task.hpp"
#include "engine/core/Log.hpp"
#include "engine/resources/AssetBytes.hpp"

namespace tryengine::resources {

// Разовое асинхронное чтение байтов ассета. В отличие от типизированных кешей
// `ResourceManager` здесь ничего не остаётся после `Take`: скриптовый слой разбирает
// данные один раз и больше их отсюда не читает, поэтому кешировать нечего. Handle — это
// запрос, а не id ассета: два одновременных читателя одного файла получают два независимых
// чтения и не могут освободить данные друг друга.
//
// Хранятся именно байты, а не строка: анимационный артефакт — бинарный, и путь через `string`
// рвёт его на первом нуле (конверсия `string -> das_string` идёт через `char*`). `Take`
// оставлен для документов, `TakeBytes` — для бинарных артефактов.
class AssetRequests {
public:
    AssetRequests(AsyncFileManager& file_manager, AssetRegistry& registry) : state_(std::make_shared<Shared>()) {
        state_->file_manager = &file_manager;
        state_->registry = &registry;
    }

    AssetRequests(const AssetRequests&) = delete;
    AssetRequests& operator=(const AssetRequests&) = delete;

    //! Начинает одно чтение. Возвращает 0, если id неизвестен реестру.
    uint64_t Request(uint64_t asset_id) {
        const auto location =
            asset_id == 0 ? eastl::optional<AssetLocation>{} : state_->registry->GetAssetLocation(asset_id);
        if (!location)
            return 0;

        // Локация — единственное место, где видно, откуда реально придут байты: пустой
        // документ, пришедший «из ниоткуда» (чужой путь, чанк нулевой длины), иначе
        // приходится искать по одному логу на кадр.
        if (const auto* loose = eastl::get_if<LooseFileLocation>(&*location))
            LogTrace("asset request: asset {} reads loose '{}'", asset_id, loose->path.c_str());
        else if (const auto* pak = eastl::get_if<PakChunkLocation>(&*location))
            LogTrace("asset request: asset {} reads pak chunk ({} bytes at {})", asset_id, pak->size, pak->offset);
        else
            LogError("asset request: asset {} has an unsupported location", asset_id);

        uint64_t handle = 0;
        {
            std::lock_guard lock(state_->mutex);
            handle = state_->next_handle++;
            state_->entries[handle] = std::make_unique<Entry>();
            state_->entries[handle]->asset_id = asset_id;
        }

        async::RunAndForget(async::ThreadPool(), Load(state_, handle, asset_id));
        return handle;
    }

    [[nodiscard]] bool IsReady(uint64_t handle) const {
        return StateOf(handle) == EntryState::Ready;
    }

    [[nodiscard]] bool IsFailed(uint64_t handle) const {
        return StateOf(handle) == EntryState::Failed;
    }

    //! Забирает данные как текст и освобождает запрос. "" — для неизвестного или незавершённого.
    eastl::string Take(uint64_t handle) {
        std::lock_guard lock(state_->mutex);
        auto it = state_->entries.find(handle);
        if (it == state_->entries.end()) {
            // Запрос уже забрали/отменили, либо handle не наш. Молча вернуть "" нельзя: это
            // ровно тот случай, когда документ попадает в разбор пустым и формат рапортует
            // «unsupported version 0» вместо причины.
            LogError("text request {} is unknown (already taken or cancelled)", handle);
            return {};
        }

        eastl::string text;
        if (it->second->state.load(std::memory_order_acquire) == EntryState::Ready)
            text.assign(reinterpret_cast<const char*>(it->second->bytes.data()), it->second->bytes.size());
        const uint64_t asset_id = it->second->asset_id;
        state_->entries.erase(it);
        if (text.empty())
            LogError("asset request {} for asset {} is ready but empty", handle, asset_id);
        return text;
    }

    //! Забирает данные как байты и освобождает запрос. Пустой вектор — для неизвестного или
    //! незавершённого запроса (причина уже в логе).
    eastl::vector<uint8_t> TakeBytes(uint64_t handle) {
        std::lock_guard lock(state_->mutex);
        auto it = state_->entries.find(handle);
        if (it == state_->entries.end()) {
            LogError("asset request {} is unknown (already taken or cancelled)", handle);
            return {};
        }

        eastl::vector<uint8_t> bytes;
        if (it->second->state.load(std::memory_order_acquire) == EntryState::Ready)
            bytes = eastl::move(it->second->bytes);
        const uint64_t asset_id = it->second->asset_id;
        state_->entries.erase(it);
        if (bytes.empty())
            LogError("asset request {} for asset {} is ready but empty", handle, asset_id);
        return bytes;
    }

    //! Освобождает запрос, текст которого не будет прочитан (abort, ошибка).
    void Cancel(uint64_t handle) {
        std::lock_guard lock(state_->mutex);
        state_->entries.erase(handle);
    }

private:
    enum class EntryState : uint8_t { Unknown, Loading, Ready, Failed };

    struct Entry {
        std::atomic<EntryState> state{EntryState::Loading};
        eastl::vector<uint8_t> bytes;
        uint64_t asset_id{0};
    };

    struct Shared {
        AsyncFileManager* file_manager{nullptr};
        AssetRegistry* registry{nullptr};

        std::mutex mutex;
        eastl::hash_map<uint64_t, std::unique_ptr<Entry>> entries;
        uint64_t next_handle{1};
    };

    [[nodiscard]] EntryState StateOf(uint64_t handle) const {
        std::lock_guard lock(state_->mutex);
        auto it = state_->entries.find(handle);
        if (it == state_->entries.end())
            return EntryState::Unknown;
        return it->second->state.load(std::memory_order_acquire);
    }

    // Чтение живёт на пуле потоков и переживает `ResourceManager`: состояние держится
    // общим указателем, а запись в него идёт под тем же мьютексом, что и `Take`.
    static async::Task<void> Load(std::shared_ptr<Shared> shared, uint64_t handle, uint64_t asset_id) {
        auto bytes = co_await ReadAssetBytes(*shared->file_manager, *shared->registry, asset_id);

        std::lock_guard lock(shared->mutex);
        auto it = shared->entries.find(handle);
        if (it == shared->entries.end())
            co_return {};  // запрос отменён, пока чтение было в полёте

        if (!bytes.has_value()) {
            LogError("asset request {} for asset {} failed: {}", handle, asset_id, bytes.error().Message());
            it->second->state.store(EntryState::Failed, std::memory_order_release);
            co_return {};
        }
        if (bytes->empty()) {
            LogError("asset request {} for asset {} read 0 bytes", handle, asset_id);
            it->second->state.store(EntryState::Failed, std::memory_order_release);
            co_return {};
        }

        it->second->bytes = eastl::move(*bytes);
        it->second->state.store(EntryState::Ready, std::memory_order_release);
        co_return {};
    }

    std::shared_ptr<Shared> state_;
};

}  // namespace tryengine::resources
