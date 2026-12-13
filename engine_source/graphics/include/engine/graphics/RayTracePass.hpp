#pragma once

#include <EASTL/vector.h>
#include <daScript/misc/vectypes.h>
#include <volk.h>

#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

class OpaquePass;
class VulkanDevice;

//! Ray-traced preview of the frame's scene (the laboratory tracer).
//!
//! It walks the same sorted draw list the opaque pass hands to the TLAS, so a hit's instance
//! custom index is the slot in that list: per-draw geometry and material records line up
//! without a second sort. The pass overwrites the finished image, so it runs after the
//! upscaler and every overlay writer of `ForwardColor`, and only when the display setting
//! asks for it.
class RayTracePass final : public IRenderPass {
public:
    explicit RayTracePass(ScopeId scope) : scope_(scope) {}

    ~RayTracePass() override;

    [[nodiscard]] const char* Name() const override {
        return "RayTrace";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

    static constexpr uint64_t kShaderGuid = 8545181194997312720ULL;

    // The mirrors are public for the size checks in the pass implementation.

    //! Mirrors TraceMaterial in RayTrace.slang. The colour is one packed word, so the record
    //! has no 16-byte member and its natural stride (20) is what the shader indexes with.
    struct MaterialRecord {
        uint32_t color = 0xFFFFFFFFu;  // packed sRGB RGBA8
        float roughness = 0.5f;
        float metallic = 0.0f;
        float ior = 1.5f;
        float transmission = 0.0f;
    };

    //! Mirrors TraceInstance in RayTrace.slang: the draw's object data plus the index stream.
    struct alignas(16) InstanceRecord {
        das::float4x4 model;
        das::float4x4 normal_matrix;
        VkDeviceAddress positions = 0;
        VkDeviceAddress attributes = 0;
        VkDeviceAddress indices8 = 0;
        VkDeviceAddress indices16 = 0;
        VkDeviceAddress indices32 = 0;
        uint32_t attribute_flags = 0;
        uint32_t attribute_stride = 0;
        uint32_t index_width = 4;
        uint32_t material = 0;
        uint32_t valid = 0;
        uint32_t _pad0 = 0;
    };

    //! Mirrors TraceScene in RayTrace.slang.
    struct alignas(16) SceneRecord {
        das::float4x4 view_inverse;
        das::float4x4 proj_inverse;
        das::float3 camera_position;
        float _pad0 = 0.0f;
        das::float3 sun_direction;
        float _pad1 = 0.0f;
        uint32_t sun_color = 0xFFFFFFFFu;  // packed sRGB RGBA8
        float sun_intensity = 0.0f;
        float screen_width = 0.0f;
        float screen_height = 0.0f;
        uint32_t samples = 4;
        uint32_t max_bounces = 4;
        uint32_t instance_count = 0;
        uint32_t material_count = 0;
        uint32_t sun_shadows = 0;
        uint32_t seed = 0;
        uint32_t history_sample = 0;  // 0 = ignore the history (a reset frame)
        VkDeviceAddress history = 0;  // one float4 of linear radiance per pixel
        VkDeviceAddress instances = 0;
        VkDeviceAddress materials = 0;
        //! The history buffer exists only while the pass accumulates; the shader guards both
        //! its read and its write with this flag.
        uint32_t history_enabled = 0;
        //! Atmosphere, weather, night sky and aurora of this frame, the same block the sky
        //! pass and the material read. The tracer evaluates it for escaping rays, so a night
        //! reflection shows the stars and the aurora instead of yesterday's gradient.
        VkDeviceAddress sky = 0;
        float _tail[2] = {0.0f, 0.0f};  // keeps the C++ mirror 16-byte sized
    };

    void BuildTables();

    //! The accumulation buffer is persistent across frames, not a graph transient: it is the
    //! tracer's history. It is reallocated when the viewport changes.
    void EnsureHistory(VulkanDevice& device, uint32_t width, uint32_t height);
    void DestroyHistory();

    //! Camera, sun and draw list of this frame. A different key means the history is stale.
    [[nodiscard]] uint64_t HistoryKey() const;

    ScopeId scope_;
    bool enabled_ = false;
    bool accumulate_ = false;
    bool load_requested_ = false;
    //! Rays per pixel this frame, from `RenderSettings::ray_trace_samples`.
    uint32_t samples_ = 4;

    VkAccelerationStructureKHR tlas_ = VK_NULL_HANDLE;
    resources::ResourceHandle<Shader> shader_;
    CameraData camera_{};
    DirectionalLightGPU sun_{};
    //! Atmosphere, weather and night sky of this frame, from `RenderSettings::sky`.
    SkySettings sky_{};
    VkExtent2D extent_{};

    VmaAllocation history_allocation_ = VK_NULL_HANDLE;
    VmaAllocator history_allocator_ = VK_NULL_HANDLE;
    VkBuffer history_buffer_ = VK_NULL_HANDLE;
    VkDeviceAddress history_address_ = 0;
    uint32_t history_width_ = 0;
    uint32_t history_height_ = 0;
    uint32_t history_sample_ = 0;
    uint64_t history_key_ = 0;
    bool history_valid_ = false;
    bool was_enabled_ = false;

    eastl::vector<MeshDrawCall> draws_;
    eastl::vector<InstanceRecord> instances_;
    eastl::vector<MaterialRecord> materials_;

    RGResourceHandle color_;
};

}  // namespace tryengine::graphics
