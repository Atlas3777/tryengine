#pragma once

#ifndef VK_NO_PROTOTYPES
#define VK_NO_PROTOTYPES
#endif
#include <EASTL/fixed_vector.h>
#include <EASTL/hash_map.h>
#include <EASTL/optional.h>
#include <EASTL/span.h>
#include <EASTL/string.h>
#include <EASTL/string_view.h>
#include <EASTL/vector.h>
#include <algorithm>
#include <cstring>
#include <memory>
#include <type_traits>
#include <utility>
#include <vk_mem_alloc.h>
#include <volk.h>

#include "engine/core/Assert.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/TypeRegistry.hpp"
#include "engine/graphics/FrameConfig.hpp"
#include "engine/graphics/GpuProfiler.hpp"
#include "engine/graphics/rg/IRenderPass.hpp"
#include "engine/graphics/rg/RGTag.hpp"

namespace tryengine::core {
class Engine;
}

namespace tryengine::graphics {

class VulkanDevice;

struct RGResourceHandle {
    static constexpr uint32_t kInvalid = 0xFFFFFFFFu;
    uint32_t index = kInvalid;
    uint16_t version = 0;

    [[nodiscard]] constexpr bool IsValid() const {
        return index != kInvalid;
    }

    friend bool operator==(const RGResourceHandle&, const RGResourceHandle&) = default;
};

enum class RGResourceType : uint8_t { Texture, Buffer, ExternalTexture, ExternalBuffer };

struct RGTextureDesc {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t layers = 1;
    uint32_t mips = 1;
    VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
    VkImageUsageFlags usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    VkImageAspectFlags aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT;
    eastl::string debug_name;
};

struct RGBufferDesc {
    uint64_t size = 0;
    VkBufferUsageFlags usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    VmaMemoryUsage memory_usage = VMA_MEMORY_USAGE_AUTO;
    VmaAllocationCreateFlags alloc_flags = 0;
    eastl::string debug_name;
};

enum class RGAccessType : uint8_t { Read, Write, Create };
enum class RGUsageHint : uint32_t {
    None = 0,
    ColorAttachment = 1 << 0,
    DepthStencilAttachment = 1 << 1,
    DepthStencilReadOnly = 1 << 2,
    ShaderRead = 1 << 3,
    StorageRead = 1 << 4,
    StorageWrite = 1 << 5,
    StorageReadWrite = StorageRead | StorageWrite,
    TransferSrc = 1 << 6,
    TransferDst = 1 << 7,
    Present = 1 << 8,
    //! Depth attachment that is only tested against, never written. Distinct from
    //! `DepthStencilReadOnly` (sampled as a texture) and from `DepthStencilAttachment`
    //! (written): the layout is the attachment one, but the pass does not become the
    //! producer of the depth, so the graph orders it after the actual writer.
    DepthStencilAttachmentRead = 1 << 9
};

inline constexpr RGUsageHint operator|(RGUsageHint a, RGUsageHint b) {
    return static_cast<RGUsageHint>(static_cast<uint32_t>(a) | static_cast<uint32_t>(b));
}

inline constexpr bool operator&(RGUsageHint a, RGUsageHint b) {
    return (static_cast<uint32_t>(a) & static_cast<uint32_t>(b)) != 0;
}

struct RGResourceAccess {
    RGTag tag = 0;
    ScopeId view = 0;
    RGResourceHandle handle;
    RGAccessType access = RGAccessType::Read;
    RGUsageHint usage_hint = RGUsageHint::None;
};

struct TransientAllocation {
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceSize offset = 0;
    VkDeviceAddress bda_address = 0;
    uint8_t* mapped_ptr = nullptr;

    [[nodiscard]] bool IsValid() const {
        return buffer != VK_NULL_HANDLE;
    }
};

class Blackboard {
public:
    void Put(ScopeId view, RGTag tag, RGResourceHandle h) {
        entries_[MakeTagKey(view, tag)] = h;
    }

    [[nodiscard]] RGResourceHandle Get(ScopeId scope, RGTag tag) const {
        auto it = entries_.find(MakeTagKey(scope, tag));
        return it != entries_.end() ? it->second : RGResourceHandle{};
    }

    [[nodiscard]] RGResourceHandle GetWithFallback(ScopeId view, RGTag tag) const {
        auto it = entries_.find(MakeTagKey(view, tag));
        if (it != entries_.end())
            return it->second;
        if (view != kGlobalScope) {
            it = entries_.find(MakeTagKey(kGlobalScope, tag));
            if (it != entries_.end())
                return it->second;
        }
        return {};
    }

    [[nodiscard]] bool Has(ScopeId view, RGTag tag) const {
        return entries_.find(MakeTagKey(view, tag)) != entries_.end();
    }

    void Clear() {
        entries_.clear();
    }

private:
    eastl::hash_map<RGTagKey, RGResourceHandle> entries_;
};

class CPUBlackboard {
public:
    CPUBlackboard() = default;

    void Put(ScopeId scope, RGTag tag, const void* data, size_t size_bytes) {
        auto& buffer = entries_[MakeTagKey(scope, tag)];
        buffer.resize(size_bytes);
        if (data && size_bytes > 0)
            std::memcpy(buffer.data(), data, size_bytes);
    }

    template <typename T>
    void Put(ScopeId scope, RGTag tag, const T& data) {
        Put(scope, tag, &data, sizeof(T));
    }

    // Backward compatibility (kGlobalscope)
    // void Put(RGTag tag, const void* data, size_t size_bytes) { Put(kGlobalScope, tag, data, size_bytes); }
    // template <typename T>
    // // void Put(RGTag tag, const T& data) {
    // //     Put(kGlobalScope, tag, data);
    // // }

    [[nodiscard]] eastl::optional<eastl::span<const uint8_t>> GetSpan(ScopeId scope, RGTag tag) const {
        auto it = entries_.find(MakeTagKey(scope, tag));
        if (it != entries_.end())
            return eastl::span(it->second.data(), it->second.size());
        else
            return eastl::nullopt;
    }

    // [[nodiscard]] eastl::optional<eastl::span<const uint8_t>> GetSpan(RGTag tag) const {
    //     return GetSpan(kGlobalScope, tag);
    // }

    [[nodiscard]] eastl::optional<eastl::span<const uint8_t>> GetSpanWithFallback(ScopeId scope, RGTag tag) const {
        auto span = GetSpan(scope, tag);
        if (!span && scope != kGlobalScope)
            span = GetSpan(kGlobalScope, tag);
        if (!span)
            LogError("CPUBlackboard: Запись для тега {} не найдена.", GetRGTagName(tag));
        return span;
    }

    // [[nodiscard]] eastl::optional<eastl::span<const uint8_t>> GetSpanWithFallback(RGTag tag) const {
    //     return GetSpanWithFallback(kGlobalScope, tag);
    // }

    [[nodiscard]] const void* GetData(ScopeId scope, RGTag tag) const {
        auto s = GetSpanWithFallback(scope, tag);
        return s ? s->data() : nullptr;
    }

    [[nodiscard]] const void* GetData(RGTag tag) const {
        return GetData(kGlobalScope, tag);
    }

    [[nodiscard]] size_t GetSize(ScopeId scope, RGTag tag) const {
        auto s = GetSpanWithFallback(scope, tag);
        return s ? s->size() : 0;
    }

    [[nodiscard]] size_t GetSize(RGTag tag) const {
        return GetSize(kGlobalScope, tag);
    }

    template <typename T>
    [[nodiscard]] const T* GetAs(ScopeId scope, RGTag tag) const {
        auto s = GetSpanWithFallback(scope, tag);
        if (s && s->size() >= sizeof(T))
            return reinterpret_cast<const T*>(s->data());
        if (s)
            LogError("CPUBlackboard: Размер данных меньше запрашиваемой структуры.");
        return nullptr;
    }

    template <typename T>
    [[nodiscard]] const T* GetAs(RGTag tag) const {
        return GetAs<T>(kGlobalScope, tag);
    }

    [[nodiscard]] bool Has(ScopeId scope, RGTag tag) const {
        return entries_.find(MakeTagKey(scope, tag)) != entries_.end();
    }

    [[nodiscard]] bool Has(RGTag tag) const {
        return Has(kGlobalScope, tag);
    }

    void Clear() {
        entries_.clear();
    }

private:
    eastl::hash_map<RGTagKey, eastl::vector<uint8_t>> entries_;
};

class ScopedBlackboard {
public:
    ScopedBlackboard(Blackboard& bb, ScopeId scope) : bb_(bb), scope_(scope) {}

    void Put(RGTag tag, RGResourceHandle h) {
        bb_.Put(scope_, tag, h);
    }

    [[nodiscard]] RGResourceHandle Get(RGTag tag) const {
        return bb_.GetWithFallback(scope_, tag);
    }

    [[nodiscard]] bool Has(RGTag tag) const {
        return bb_.Has(scope_, tag) || (scope_ != kGlobalScope && bb_.Has(kGlobalScope, tag));
    }

private:
    Blackboard& bb_;
    ScopeId scope_;
};

class ScopedCPUBlackboard {
public:
    ScopedCPUBlackboard(CPUBlackboard& bb, ScopeId scope) : bb_(bb), scope_(scope) {}

    void Put(RGTag tag, const void* data, size_t size_bytes) {
        bb_.Put(scope_, tag, data, size_bytes);
    }

    template <typename T>
    void Put(RGTag tag, const T& data) {
        Put(tag, &data, sizeof(T));
    }

    [[nodiscard]] eastl::optional<eastl::span<const uint8_t>> GetSpan(RGTag tag) const {
        return bb_.GetSpanWithFallback(scope_, tag);
    }

    [[nodiscard]] const void* GetData(RGTag tag) const {
        return bb_.GetData(scope_, tag);
    }

    [[nodiscard]] size_t GetSize(RGTag tag) const {
        return bb_.GetSize(scope_, tag);
    }

    template <typename T>
    [[nodiscard]] const T* GetAs(RGTag tag) const {
        return bb_.GetAs<T>(scope_, tag);
    }

    [[nodiscard]] bool Has(RGTag tag) const {
        return bb_.Has(scope_, tag) || (scope_ != kGlobalScope && bb_.Has(kGlobalScope, tag));
    }

private:
    CPUBlackboard& bb_;
    ScopeId scope_;
};

class RenderGraph;

struct RGColorAttachment {
    RGResourceHandle handle;
    VkAttachmentLoadOp load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    VkAttachmentStoreOp store_op = VK_ATTACHMENT_STORE_OP_STORE;
    VkClearValue clear_value = {{{0.0f, 0.0f, 0.0f, 1.0f}}};
    VkImageView resolve_view = VK_NULL_HANDLE;
    VkAttachmentLoadOp resolve_load_op = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    VkAttachmentStoreOp resolve_store_op = VK_ATTACHMENT_STORE_OP_DONT_CARE;
};

struct RGDepthStencilAttachment {
    RGResourceHandle handle;
    //! Attachment view when it is not the resource's own view: one layer of an array texture,
    //! which a pass fills one slice at a time. The layout transition still covers the whole
    //! image, so the slices share the barrier.
    VkImageView view = VK_NULL_HANDLE;
    VkAttachmentLoadOp depth_load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    VkAttachmentStoreOp depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;
    VkClearValue clear_value = {.depthStencil = {1.0f, 0}};
    VkAttachmentLoadOp stencil_load_op = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    VkAttachmentStoreOp stencil_store_op = VK_ATTACHMENT_STORE_OP_DONT_CARE;
};

class RGExecuteContext {
public:
    VkDevice device = VK_NULL_HANDLE;
    VkCommandBuffer cmd_buffer = VK_NULL_HANDLE;
    ScopedBlackboard* frame_bb = nullptr;
    ScopedCPUBlackboard* cpu_bb = nullptr;
    [[nodiscard]] VkImage GetTexture(RGResourceHandle h) const;
    [[nodiscard]] VkImageView GetImageView(RGResourceHandle h) const;
    [[nodiscard]] VkBuffer GetBuffer(RGResourceHandle h) const;
    [[nodiscard]] void* GetBufferMappedPtr(RGResourceHandle h) const;
    [[nodiscard]] const RGTextureDesc& GetTextureDesc(RGResourceHandle h) const;
    void BeginRendering(eastl::span<const RGColorAttachment> color_attachments,
                        const RGDepthStencilAttachment* depth_attachment = nullptr, VkRect2D render_area = {},
                        uint32_t layer_count = 1);
    //! View of one layer of an array texture, for a pass that writes the layers one pass at a
    //! time. Vulkan cannot pick the attachment layer from a uniform, so a depth array is
    //! filled with one render pass per slice. Returns null for a single-layer texture.
    [[nodiscard]] VkImageView GetLayerImageView(RGResourceHandle h, uint32_t layer) const;
    //! Переименовать текущий отрезок GPU-времени пасса; нужен, чтобы пасс, который сам делит
    //! работу на части, назвал первую из них до первого `SplitGpuPass`.
    void RenameGpuPass(const char* name) const;
    //! Закрыть текущий отрезок GPU-времени и открыть следующий с этим именем. Отрезки не
    //! перекрываются и видны в профайлере как отдельные GPU-события; `RenderGraph::Execute`
    //! открывает и закрывает сам пасс, поэтому вызывающий не должен добавлять внешний.
    void SplitGpuPass(const char* name) const;
    void EndRendering();
    [[nodiscard]] TransientAllocation AllocateTransient(const void* data, VkDeviceSize size,
                                                        VkDeviceSize alignment = 256) const;

    void SetGraph(RenderGraph* graph) {
        graph_ = graph;
    }

private:
    RenderGraph* graph_ = nullptr;
};

struct CollectContext {
    core::Engine& engine;
    RenderGraph& graph;
    ScopedCPUBlackboard& cpu_bb;
    uint32_t frame_index;
};

inline constexpr uint32_t kRGNoPass = 0xFFFFFFFFu;

struct RGImageBarrier {
    VkImageMemoryBarrier2 barrier{};
    uint32_t resource = 0;
};

struct RGBufferBarrier {
    VkBufferMemoryBarrier2 barrier{};
    uint32_t resource = 0;
};

struct RGNode {
    std::unique_ptr<IRenderPass> pass;
    uint32_t type_id = 0;
    ScopeId scope_id = 0;
    bool active = true;
    bool culled = false;
    bool has_side_effect = false;
    eastl::fixed_vector<RGResourceAccess, 16> accesses;
    eastl::fixed_vector<uint32_t, 8> deps;
    eastl::vector<RGImageBarrier> image_barriers;
    eastl::vector<RGBufferBarrier> buffer_barriers;
};

class RenderGraphBuilder {
public:
    RenderGraphBuilder(RenderGraph& graph, uint32_t pass, ScopeId view, CPUBlackboard& cpu_bb)
        : graph_(graph), pass_(pass), view_(view), cpu_bb_proxy_(cpu_bb, view) {}

    RGResourceHandle CreateTexture(eastl::string_view dbg_name, const RGTextureDesc& desc);
    RGResourceHandle CreateBuffer(eastl::string_view dbg_name, const RGBufferDesc& desc);
    RGResourceHandle Read(RGResourceHandle h, RGUsageHint usage = RGUsageHint::ShaderRead);
    RGResourceHandle Read(RGTag tag, RGUsageHint usage = RGUsageHint::ShaderRead);
    RGResourceHandle Read(RGScopedTag scoped_tag, RGUsageHint usage = RGUsageHint::ShaderRead);
    RGResourceHandle Write(RGResourceHandle h, RGUsageHint usage = RGUsageHint::StorageWrite);
    RGResourceHandle Write(RGTag tag, RGUsageHint usage = RGUsageHint::StorageWrite);
    RGResourceHandle Write(RGScopedTag scoped_tag, RGUsageHint usage = RGUsageHint::StorageWrite);
    void Export(RGTag tag, RGResourceHandle h);
    RGResourceHandle Import(RGTag tag);
    RGResourceHandle Import(RGScopedTag scoped_tag);
    ScopedCPUBlackboard& GetCPUBlackboard();
    void MarkSideEffect();

private:
    RenderGraph& graph_;
    uint32_t pass_;
    ScopeId view_;
    ScopedCPUBlackboard cpu_bb_proxy_;
};

struct RGVirtualResource {
    eastl::string name;
    ScopeId scope_id = 0;
    RGResourceType type = RGResourceType::Texture;
    RGTextureDesc texture_desc;
    RGBufferDesc buffer_desc;
    VkImage physical_image = VK_NULL_HANDLE;
    VkImageView physical_image_view = VK_NULL_HANDLE;
    //! Attachment views of the slices of an array texture; owned by the pool, borrowed here
    //! for the lifetime of this graph generation.
    eastl::vector<VkImageView> physical_layer_views;
    VmaAllocation image_allocation = VK_NULL_HANDLE;
    VkBuffer physical_buffer = VK_NULL_HANDLE;
    VmaAllocation buffer_allocation = VK_NULL_HANDLE;
    void* mapped_ptr = nullptr;
    VkImageLayout current_layout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkPipelineStageFlags2 current_stage = VK_PIPELINE_STAGE_2_NONE;
    VkAccessFlags2 current_access = VK_ACCESS_2_NONE;
    uint32_t producer = kRGNoPass;
    uint32_t ref_count = 0;
    bool externally_exported = false;
    bool is_defined = false;
};

struct RGExternalResource {
    RGResourceType type = RGResourceType::ExternalTexture;
    ScopeId scope_id = 0;
    RGTextureDesc texture_desc;
    RGBufferDesc buffer_desc;
    VkImage image = VK_NULL_HANDLE;
    VkImageView view = VK_NULL_HANDLE;
    VkImageLayout initial_layout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkBuffer buffer = VK_NULL_HANDLE;
    void* mapped_ptr = nullptr;
    uint32_t resource = RGResourceHandle::kInvalid;
};

class RGResourcePool {
public:
    explicit RGResourcePool(VulkanDevice& device);
    ~RGResourcePool();

    struct PooledTexture {
        VkImage image = VK_NULL_HANDLE;
        VkImageView view = VK_NULL_HANDLE;
        //! One 2D view per array layer, empty for a single-layer texture. `view` is the whole
        //! array (2D_ARRAY) and stays the handle a shader samples; these are the attachment
        //! views of a pass that fills the slices one at a time.
        eastl::vector<VkImageView> layer_views;
        VmaAllocation allocation = VK_NULL_HANDLE;
        RGTextureDesc desc;
        bool in_use = false;
        /// Кадр, в котором ресурс перестал использоваться; нужен для отложенного
        /// уничтожения: записанный command buffer прошлых кадров ещё на него ссылается.
        uint64_t idle_since_frame = 0;
    };

    struct PooledBuffer {
        VkBuffer buffer = VK_NULL_HANDLE;
        VmaAllocation allocation = VK_NULL_HANDLE;
        void* mapped_ptr = nullptr;
        RGBufferDesc desc;
        bool in_use = false;
        uint64_t idle_since_frame = 0;
    };

    PooledTexture AcquireTexture(const RGTextureDesc& desc);
    PooledBuffer AcquireBuffer(const RGBufferDesc& desc);
    /// Освобождает все ресурсы и запоминает кадр, в котором они перестали использоваться.
    void ReleaseAll(uint64_t frame_number);
    /// Уничтожает свободные ресурсы, которые простояли kMaxFramesInFlight кадров:
    /// к этому моменту кадры, которые могли их читать, уже завершены GPU.
    void PurgeUnused(uint64_t frame_number);
    void DestroyAll();

private:
    VulkanDevice& device_;
    eastl::vector<PooledTexture> texture_pool_;
    eastl::vector<PooledBuffer> buffer_pool_;
};

struct TransientPage {
    VkBuffer buffer = VK_NULL_HANDLE;
    VmaAllocation allocation = VK_NULL_HANDLE;
    uint8_t* mapped_ptr = nullptr;
    VkDeviceSize size = 0;
    VkDeviceAddress bda_address = 0;
};

struct FrameTransientAllocator {
    eastl::vector<TransientPage> pages;
    size_t current_page_index = 0;
    VkDeviceSize current_offset = 0;
};

class RenderGraph {
public:
    static constexpr VkDeviceSize kDefaultTransientPageSize = 16 * 1024 * 1024;
    explicit RenderGraph(VulkanDevice& device);
    ~RenderGraph();

    template <typename T, typename... Args>
    T& AddNode(ScopeId view, Args&&... args) {
        static_assert(std::is_base_of_v<IRenderPass, T>, "T должен наследоваться от IRenderPass");
        const uint32_t id = core::ScopedTypeId<RenderGraph, T>::Value();
        const uint64_t key = (static_cast<uint64_t>(id) << 32) | static_cast<uint64_t>(view);
        TRY_ASSERT(node_lookup_.find(key) == node_lookup_.end(),
                   "AddPassIn: пасс этого типа уже добавлен в данный scope");
        auto& slot = nodes_.emplace_back();
        slot.pass = std::make_unique<T>(std::forward<Args>(args)...);
        slot.type_id = id;
        slot.scope_id = view;
        node_lookup_[key] = slot.pass.get();
        dirty_ = true;
        return static_cast<T&>(*slot.pass);
    }

    template <typename T>
    [[nodiscard]] T* Get(ScopeId view) const {
        const uint32_t id = core::ScopedTypeId<RenderGraph, T>::Value();
        const uint64_t key = (static_cast<uint64_t>(id) << 32) | static_cast<uint64_t>(view);
        auto it = node_lookup_.find(key);
        return it != node_lookup_.end() ? static_cast<T*>(it->second) : nullptr;
    }

    template <typename T>
    void RemoveNode(ScopeId view) {
        const uint32_t id = core::ScopedTypeId<RenderGraph, T>::Value();
        const uint64_t key = (static_cast<uint64_t>(id) << 32) | static_cast<uint64_t>(view);
        if (node_lookup_.find(key) != node_lookup_.end())
            DestroyPass(id, view);
    }

    const RGTextureDesc& GetTextureDesc(RGResourceHandle h) const;

    void Invalidate() {
        dirty_ = true;
    }

    void BeginFrame(uint32_t frame_index);
    void Collect(core::Engine& engine);
    void Compile();
    void Execute(VkCommandBuffer cmd);

    void ImportExternalTexture(ScopeId view, RGTag tag, VkImage image, VkImageView image_view,
                               const RGTextureDesc& desc, VkImageLayout initial_layout = VK_IMAGE_LAYOUT_UNDEFINED);
    void ImportExternalBuffer(ScopeId view, RGTag tag, VkBuffer buffer, const RGBufferDesc& desc,
                              void* mapped_ptr = nullptr);

    TransientAllocation AllocateTransient(const void* data, VkDeviceSize size, VkDeviceSize alignment = 256);

    template <typename T>
    void PutCPUData(ScopeId view, RGTag tag, const T& data) {
        cpu_bb_.Put(view, tag, data);
    }

    void PutCPUData(ScopeId view, RGTag tag, const void* data, size_t size_bytes) {
        cpu_bb_.Put(view, tag, data, size_bytes);
    }

    Blackboard& GetBlackboard() {
        return frame_bb_;
    }

    const Blackboard& GetBlackboard() const {
        return frame_bb_;
    }

    CPUBlackboard& GetCPUBlackboard() {
        return cpu_bb_;
    }

    const CPUBlackboard& GetCPUBlackboard() const {
        return cpu_bb_;
    }

    VkImage GetPhysicalImage(RGResourceHandle h) const;
    VkImageView GetPhysicalImageView(RGResourceHandle h) const;
    VkImageView GetPhysicalLayerImageView(RGResourceHandle h, uint32_t layer) const;
    VkBuffer GetPhysicalBuffer(RGResourceHandle h) const;
    [[nodiscard]] uint32_t ResolveHandleIndex(uint32_t index) const;
    [[nodiscard]] RGResourceHandle ResolveHandle(RGResourceHandle h) const;
    [[nodiscard]] void* GetBufferMappedPtr(RGResourceHandle h) const;

    VulkanDevice& GetDevice() const {
        return device_;
    }

    bool IsDirty() const {
        return dirty_;
    };

    //! Переименовать текущий отрезок GPU-времени выполняемого пасса.
    void RenameGpuPass(const char* name) {
        gpu_profiler_.RenamePass(name);
    }

    //! Закрыть текущий отрезок GPU-времени пасса и открыть следующий с этим именем.
    void SplitGpuPass(VkCommandBuffer cmd, const char* name) {
        gpu_profiler_.SplitPass(cmd, name);
    }

private:
    friend class RenderGraphBuilder;
    RGResourceHandle CreateTexture(uint32_t pass, ScopeId view, eastl::string_view dbg_name, const RGTextureDesc& desc);
    RGResourceHandle CreateBuffer(uint32_t pass, ScopeId view, eastl::string_view dbg_name, const RGBufferDesc& desc);
    RGResourceHandle RegisterRead(uint32_t pass, RGResourceHandle h, RGUsageHint usage);
    RGResourceHandle RegisterWrite(uint32_t pass, RGResourceHandle h, RGUsageHint usage);
    void ExportTag(ScopeId view, RGTag tag, RGResourceHandle h);
    RGResourceHandle ImportTag(uint32_t pass, ScopeId view, RGTag tag);

    void DestroyPass(uint32_t type_id, ScopeId view);
    void RefreshActive();
    void Rebuild();
    void BindExternals();
    void ResolveTagBindings();
    void CullNodes();
    void TopologicalSort();
    void AllocatePhysical();
    void BuildBarriers();
    void CleanupTransientAllocators();

    VulkanDevice& device_;
    eastl::vector<RGNode> nodes_;
    eastl::hash_map<uint64_t, IRenderPass*> node_lookup_;
    bool dirty_ = true;
    eastl::vector<RGVirtualResource> resources_;
    eastl::hash_map<RGTagKey, RGResourceHandle> tag_to_handle_;
    eastl::vector<uint32_t> handle_redirects_;
    eastl::fixed_vector<uint32_t, 128> sorted_order_;
    Blackboard frame_bb_;
    RGResourcePool pool_;
    eastl::hash_map<RGTagKey, RGExternalResource> externals_;
    CPUBlackboard cpu_bb_;
    uint32_t frame_index_ = 0;
    uint64_t frame_number_ = 0;
    FrameTransientAllocator transient_allocators_[kMaxFramesInFlight];
    GpuProfiler gpu_profiler_;
};

}  // namespace tryengine::graphics