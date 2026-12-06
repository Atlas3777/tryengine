#pragma once

#include <EASTL/vector.h>
#include <memory>
#include <mutex>

#include "engine/async/Task.hpp"
#include "engine/core/MakeError.hpp"
#include "engine/core/TypeRegistry.hpp"
#include "engine/resources/AssetRequests.hpp"
#include "engine/resources/AsyncFileManager.hpp"
#include "engine/resources/ResourceCache.hpp"

namespace tryengine::resources {

class ResourceManager {
public:
    ResourceManager(AsyncFileManager& file_manager, AssetRegistry& registry)
        : file_manager_(file_manager), registry_(registry), asset_requests_(file_manager, registry) {}

    ~ResourceManager() {
        LogInfo("Resource manager destructor");
    };

    template <typename T, typename Loader>
    void RegisterType(Loader&& loader) {
        auto type_id = core::ScopedTypeId<ResourceManager, T>::Value();

        std::lock_guard lock(mutex_);

        if (type_id >= caches_.size())
            caches_.resize(type_id + 1);

        caches_[type_id] = std::make_unique<ResourceCache<T, std::decay_t<Loader>>>(file_manager_, registry_,
                                                                                    std::forward<Loader>(loader));
    }

    template <typename T>
    async::Task<ResourceHandle<T>> GetAsync(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        if (!cache)
            co_return LogAndMakeError("Loader Not Registered in ResourceManager guid {}", guid);

        co_return co_await cache->GetOrLoadAsync(guid);
    }

    template <typename T>
    Result<ResourceHandle<T>> Get(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        if (!cache)
            return LogAndMakeError("Loader Not Registered in ResourceManager guid {}", guid);

        return cache->Get(guid);
    }

    // --- daslang / ecs API ---

    template <typename T>
    void RequestLoad(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        TRY_ASSERT(cache, "Cache for type not registered");
        cache->RequestLoad(guid);
    }

    template <typename T>
    bool IsReady(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        return cache ? cache->IsReady(guid) : false;
    }

    template <typename T>
    bool IsLoading(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        return cache ? cache->IsLoading(guid) : false;
    }

    template <typename T>
    bool IsFailed(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        return cache ? cache->IsFailed(guid) : false;
    }

    template <typename T>
    void* GetPointer(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        TRY_ASSERT(cache, "Cache for type not registered");

        void* raw_ptr = cache->GetRawPointer(guid);
        return raw_ptr;
    }

    template <typename T>
    T* GetPointerExplicit(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        TRY_ASSERT(cache, "Cache for type not registered");

        void* raw_ptr = cache->GetRawPointer(guid);
        return static_cast<T*>(raw_ptr);
    }

    // Сбрасывает закешированный ресурс, не разрушая старые данные. Следующий
    // RequestLoad/GetAsync создаст ресурс заново (редактор, горячая перезагрузка).
    template <typename T>
    bool Invalidate(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        return cache ? cache->Invalidate(guid) : false;
    }

    //! Сбрасывает все загруженные ресурсы типа. После переимпорта текстуры или шейдера
    //! материалы обязаны пересоздаться: их дескрипторы и указатель на Shader относятся к
    //! старым данным. Старые ресурсы остаются жить до конца кеша, поэтому кадр, который
    //! уже держит указатели, не повисает.
    template <typename T>
    size_t InvalidateAll() {
        auto* cache = GetTypedCache<T>();
        if (!cache)
            return 0;

        eastl::vector<uint64_t> guids;
        cache->CollectGuids(guids);
        size_t invalidated = 0;
        for (const uint64_t guid : guids)
            if (cache->Invalidate(guid))
                ++invalidated;
        return invalidated;
    }

    template <typename T>
    void Release(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        if (cache)
            cache->Release(guid);
    }

    //! Takes a reference to a resource that is already resident; never loads. False means the
    //! resource was not preloaded by the loader, which runtime code reports instead of reading
    //! the disk from the frame path.
    template <typename T>
    bool Hold(uint64_t guid) {
        auto* cache = GetTypedCache<T>();
        return cache ? cache->Hold(guid) : false;
    }

    void Purge() {
        std::lock_guard lock(mutex_);
        for (auto& cache : caches_)
            if (cache)
                cache->Purge();
    }

    AssetRegistry& GetAssetRegistry() {
        return registry_;
    }

    //! Разовые чтения ассетов (не кеш): скрипт разбирает данные один раз, и держать их копию
    //! в C++ больше не нужно. Текст документа и бинарный артефакт идут одним путём.
    AssetRequests& GetAssetRequests() {
        return asset_requests_;
    }

private:
    template <typename T>
    IResourceCache<T>* GetTypedCache() {
        std::lock_guard lock(mutex_);
        auto type_id = core::ScopedTypeId<ResourceManager, T>::Value();
        if (type_id < caches_.size())
            return static_cast<IResourceCache<T>*>(caches_[type_id].get());
        return nullptr;
    }

    std::mutex mutex_;
    AsyncFileManager& file_manager_;
    AssetRegistry& registry_;
    eastl::vector<std::unique_ptr<ICacheBase>> caches_;
    AssetRequests asset_requests_;
};

}  // namespace tryengine::resources