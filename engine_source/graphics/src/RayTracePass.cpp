#include "engine/graphics/RayTracePass.hpp"

#include <cmath>

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/OpaquePass.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

static_assert(sizeof(RayTracePass::MaterialRecord) == 20, "MaterialRecord must match TraceMaterial");
static_assert(sizeof(RayTracePass::InstanceRecord) == 192, "InstanceRecord must match TraceInstance");
static_assert(sizeof(RayTracePass::SceneRecord) == 256, "SceneRecord must match TraceScene");
static_assert(offsetof(RayTracePass::SceneRecord, history) == 208, "TraceScene.history offset");
static_assert(offsetof(RayTracePass::SceneRecord, history_sample) == 200, "TraceScene.historySample offset");
static_assert(offsetof(RayTracePass::SceneRecord, history_enabled) == 232, "TraceScene.historyEnabled offset");
static_assert(offsetof(RayTracePass::SceneRecord, sky) == 240, "TraceScene.sky offset");

//! Ray budget of one trace. The sample count itself is a `RenderSettings` field, so the View
//! menu can trade it against the frame time without a rebuild.
constexpr uint32_t kMinSamples = 1;
constexpr uint32_t kMaxSamples = 64;
constexpr uint32_t kMaxBounces = 4;

//! Stop accumulating after this many frames: the blend weight is already tiny, and the
//! index turns into a float in the shader.
constexpr uint32_t kMaxHistorySamples = 4096;

//! Uniform value of a material parameter, with a default when the shader does not declare it.
float MaterialFloat(const Material& material, const char* name, float fallback) {
    float value = fallback;
    if (!material.GetParamRaw(name, &value, sizeof(value)))
        return fallback;
    return value;
}

}  // namespace

void RayTracePass::Collect(CollectContext& ctx) {
    enabled_ = false;
    const bool was_enabled = was_enabled_;
    was_enabled_ = false;

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    if (settings == nullptr || !settings->ray_trace)
        return;
    const auto* ray_tracing = ctx.engine.TryGet<RayTracingScene>();
    if (ray_tracing == nullptr || !ray_tracing->Available())
        return;

    // The tracer is a consumer of the frame's acceleration structure even when the sun casts
    // no shadow ray, so the build is asked for before the pass that records it executes. A
    // stale structure would trace last frame's world, and a missing one skips this frame.
    if (ctx.cpu_bb.Has(RGTag_v<"TlasBuild">)) {
        const auto* request = ctx.cpu_bb.GetAs<TlasBuildRequest>(RGTag_v<"TlasBuild">);
        if (request != nullptr)
            ctx.cpu_bb.Put(RGTag_v<"TlasBuild">, TlasBuildRequest{request->draws, true});
    }

    // The shader is an engine asset: loaded once and kept for the lifetime of the pass, like
    // the sky shader. A missing asset logs once instead of retrying every frame.
    if (!load_requested_) {
        load_requested_ = true;
        auto& resources = ctx.engine.Get<resources::ResourceManager>();
        auto shader = resources.Get<Shader>(kShaderGuid);
        if (!shader.has_value()) {
            LogError(LogCategory::Graphics, "RayTrace: shader {} is not registered", kShaderGuid);
            return;
        }
        shader_ = eastl::move(*shader);
    }
    if (shader_.Get() == nullptr)
        return;

    const auto* camera = ctx.cpu_bb.GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* extent = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    if (camera == nullptr || extent == nullptr)
        return;
    // Before the first scene load the blackboard holds a zero projection; inverting it would
    // trace garbage.
    if (camera->proj.m[0].x == 0.0f)
        return;

    auto* opaque = ctx.graph.Get<OpaquePass>(scope_);
    if (opaque == nullptr)
        return;
    const auto queue = opaque->DrawQueue();
    if (queue.empty())
        return;

    // The TLAS handle of this frame slot. Its contents are rebuilt by the opaque pass in this
    // frame's command buffer; on the very first frame the handle is still null.
    tlas_ = ctx.engine.Get<RayTracingScene>().Tlas(ctx.frame_index);
    if (tlas_ == VK_NULL_HANDLE)
        return;

    camera_ = *camera;
    extent_ = *extent;
    sun_ = CollectDirectionalLight(ctx.engine);
    sky_ = settings->sky;

    draws_.assign(queue.begin(), queue.end());
    BuildTables();

    // Accumulation is a viewing mode of its own: the interactive tracer shows one frame, and
    // the history only exists while the user asks for a converged still. Without the flag the
    // pass never allocates the buffer and always renders a reset frame.
    accumulate_ = settings->ray_trace_accumulate;
    samples_ = std::clamp(settings->ray_trace_samples, kMinSamples, kMaxSamples);
    if (accumulate_) {
        // The history buffer is a persistent image-sized buffer, not a graph transient: it is
        // the tracer's accumulation target. Reallocating it (a viewport resize) resets the
        // history. The device is not an engine system: it belongs to the app and the graph
        // holds it.
        EnsureHistory(ctx.graph.GetDevice(), extent_.width, extent_.height);
        if (!history_valid_)
            return;
    }

    const uint64_t key = HistoryKey();
    if (!accumulate_ || !was_enabled || key != history_key_) {
        history_key_ = key;
        history_sample_ = 0;
    }
    was_enabled_ = true;
    enabled_ = true;
}

RayTracePass::~RayTracePass() {
    DestroyHistory();
}

void RayTracePass::EnsureHistory(VulkanDevice& device, uint32_t width, uint32_t height) {
    if (width == 0 || height == 0)
        return;
    if (history_valid_ && width == history_width_ && height == history_height_)
        return;

    DestroyHistory();

    VkBufferCreateInfo info{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    info.size = static_cast<VkDeviceSize>(width) * static_cast<VkDeviceSize>(height) * sizeof(das::float4);
    info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;

    VmaAllocationCreateInfo allocation_info{};
    allocation_info.usage = VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE;

    history_allocator_ = device.GetAllocator();
    if (vmaCreateBuffer(history_allocator_, &info, &allocation_info, &history_buffer_, &history_allocation_, nullptr) !=
        VK_SUCCESS) {
        LogError(LogCategory::Graphics, "RayTrace: failed to allocate the accumulation buffer ({}x{})", width, height);
        history_buffer_ = VK_NULL_HANDLE;
        history_allocation_ = VK_NULL_HANDLE;
        return;
    }

    VkBufferDeviceAddressInfo address_info{VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO};
    address_info.buffer = history_buffer_;
    history_address_ = vkGetBufferDeviceAddress(device.GetDevice(), &address_info);
    history_width_ = width;
    history_height_ = height;
    history_sample_ = 0;
    history_valid_ = true;
}

void RayTracePass::DestroyHistory() {
    if (history_buffer_ != VK_NULL_HANDLE && history_allocator_ != VK_NULL_HANDLE)
        vmaDestroyBuffer(history_allocator_, history_buffer_, history_allocation_);
    history_buffer_ = VK_NULL_HANDLE;
    history_allocation_ = VK_NULL_HANDLE;
    history_address_ = 0;
    history_width_ = 0;
    history_height_ = 0;
    history_valid_ = false;
}

uint64_t RayTracePass::HistoryKey() const {
    // FNV-1a over everything a still camera leaves unchanged: the camera, the sun and the
    // draw list. Any change invalidates the accumulated image.
    uint64_t hash = 1469598103934665603ull;
    const auto mix = [&hash](const void* data, size_t size) {
        const auto* bytes = static_cast<const uint8_t*>(data);
        for (size_t i = 0; i < size; ++i) {
            hash ^= bytes[i];
            hash *= 1099511628211ull;
        }
    };

    mix(&camera_, sizeof(camera_));
    mix(&sun_, sizeof(sun_));
    // Everything the sky is made of except its clock: the aurora moves every frame, and
    // hashing `time` would throw the accumulation away on every still frame. A slowly moving
    // aurora is allowed to smear into the history, the way a real exposure would.
    mix(&sky_, offsetof(SkySettings, time));
    const uint32_t count = static_cast<uint32_t>(draws_.size());
    mix(&count, sizeof(count));
    for (const MeshDrawCall& draw : draws_) {
        mix(&draw.mesh, sizeof(draw.mesh));
        mix(&draw.material, sizeof(draw.material));
        mix(&draw.model_matrix, sizeof(draw.model_matrix));
    }
    // The material coefficients are part of the image, and their pointer in the draw list is
    // not: editing roughness in the Inspector writes into the same material. Without them the
    // edit only ever reached the pixel with the 1/(n+1) blend weight, i.e. not at all.
    mix(materials_.data(), materials_.size() * sizeof(MaterialRecord));
    return hash;
}

void RayTracePass::BuildTables() {
    instances_.resize(draws_.size());
    materials_.resize(draws_.size());

    for (size_t i = 0; i < draws_.size(); ++i) {
        const MeshDrawCall& draw = draws_[i];
        InstanceRecord& instance = instances_[i];
        instance = InstanceRecord{};
        materials_[i] = MaterialRecord{};

        // Only rigid meshes are in the TLAS (see RayTracingScene), and a draw without a mesh
        // or material was never submitted; the entry stays invalid.
        if (draw.mesh == nullptr || draw.mesh->blas.handle == VK_NULL_HANDLE || draw.joint_count != 0 ||
            draw.material == nullptr)
            continue;

        const Mesh& mesh = *draw.mesh;
        instance.model = draw.model_matrix;
        instance.normal_matrix = das::float4x4_transpose(das::float4x4_inverse(draw.model_matrix));
        instance.positions = mesh.position_buffer_addr;
        instance.attributes = mesh.attribute_buffer_addr;
        // The same index buffer viewed at three widths; `index_width` picks the view. Imported
        // meshes of 255 vertices or fewer carry UInt8 indices, so a 16/32-only table would
        // misread every small mesh.
        instance.indices8 = mesh.index_buffer_addr;
        instance.indices16 = mesh.index_buffer_addr;
        instance.indices32 = mesh.index_buffer_addr;
        instance.attribute_flags = static_cast<uint32_t>(mesh.attribute_flags);
        instance.attribute_stride = mesh.attribute_stride;
        instance.index_width = mesh.index_type == VK_INDEX_TYPE_UINT8    ? 1u
                               : mesh.index_type == VK_INDEX_TYPE_UINT16 ? 2u
                                                                         : 4u;
        instance.material = static_cast<uint32_t>(i);
        instance.valid = 1;

        // The tracer reads the same material the raster path does, so the Inspector edits the
        // coefficients in one place. `ior` is zero in a fresh material: treat it as glass.
        MaterialRecord& material = materials_[i];
        if (!draw.material->GetParamRaw("albedo_color", &material.color, sizeof(material.color)))
            material.color = 0xFFFFFFFFu;
        material.roughness = MaterialFloat(*draw.material, "roughness", 0.5f);
        material.metallic = MaterialFloat(*draw.material, "metallic", 0.0f);
        const float ior = MaterialFloat(*draw.material, "ior", 0.0f);
        material.ior = ior > 1.0f ? std::fmin(ior, 3.0f) : 1.5f;
        material.transmission = std::fmin(std::fmax(MaterialFloat(*draw.material, "transmission", 0.0f), 0.0f), 1.0f);
    }
}

void RayTracePass::Setup(RenderGraphBuilder& builder) {
    // The tracer overwrites the finished image, so it runs after the upscaler and lives in
    // the target resolution: it produces display-referred pixels, not a scene to be upscaled.
    color_ = builder.Write(RGTag_v<"ForwardColor">, RGUsageHint::ColorAttachment);
}

void RayTracePass::Execute(RGExecuteContext& ctx) {
    if (!enabled_ || shader_.Get() == nullptr || instances_.empty())
        return;

    Shader* shader = shader_.Get();

    SceneRecord scene{};
    scene.view_inverse = das::float4x4_inverse(camera_.view);
    scene.proj_inverse = das::float4x4_inverse(camera_.proj);
    scene.camera_position = camera_.position;

    const das::float3 sun_direction = das::float3(sun_.direction.x, sun_.direction.y, sun_.direction.z);
    const float sun_length = std::sqrt(sun_direction.x * sun_direction.x + sun_direction.y * sun_direction.y +
                                       sun_direction.z * sun_direction.z);
    scene.sun_direction = sun_length > 1.0e-6f ? das::float3(sun_direction.x / sun_length, sun_direction.y / sun_length,
                                                             sun_direction.z / sun_length)
                                               : das::float3(0.0f, 0.0f, 1.0f);
    scene.sun_color = sun_.color;
    scene.sun_intensity = sun_.intensity;
    scene.screen_width = static_cast<float>(extent_.width);
    scene.screen_height = static_cast<float>(extent_.height);
    scene.samples = samples_;
    scene.max_bounces = kMaxBounces;
    scene.sun_shadows = sun_.cast_shadows > 0.5f ? 1u : 0u;
    // A fresh sample set per accumulated frame: the pass reuses the accumulation index as the
    // seed, so the noise of frame N is not the noise of frame N - 1 and the history actually
    // averages. Seeding from the frame slot instead repeated the same few paths forever, which
    // froze their noise into the image instead of converging.
    scene.seed = history_sample_;
    scene.history = history_address_;
    // A reset frame: the shader ignores the history and writes the current frame's value.
    scene.history_sample = history_sample_;
    scene.history_enabled = accumulate_ ? 1u : 0u;

    const size_t instance_bytes = sizeof(InstanceRecord) * instances_.size();
    const size_t material_bytes = sizeof(MaterialRecord) * materials_.size();
    TransientAllocation instances_alloc =
        ctx.AllocateTransient(instances_.data(), instance_bytes, alignof(InstanceRecord));
    TransientAllocation materials_alloc =
        ctx.AllocateTransient(materials_.data(), material_bytes, alignof(MaterialRecord));
    TransientAllocation sky_alloc = ctx.AllocateTransient(&sky_, sizeof(sky_), alignof(SkySettings));
    scene.instances = instances_alloc.bda_address;
    scene.materials = materials_alloc.bda_address;
    scene.sky = sky_alloc.bda_address;
    scene.instance_count = static_cast<uint32_t>(instances_.size());
    scene.material_count = static_cast<uint32_t>(materials_.size());
    TransientAllocation scene_alloc = ctx.AllocateTransient(&scene, sizeof(scene), alignof(SceneRecord));

    // The history buffer is written and read by the fragment shader across submissions; a
    // memory barrier orders this frame's access after the previous one in queue order.
    VkMemoryBarrier history_barrier{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
    history_barrier.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_SHADER_READ_BIT;
    history_barrier.dstAccessMask = VK_ACCESS_SHADER_WRITE_BIT | VK_ACCESS_SHADER_READ_BIT;
    vkCmdPipelineBarrier(ctx.cmd_buffer, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                         0, 1, &history_barrier, 0, nullptr, 0, nullptr);

    RGColorAttachment color_attachment{};
    color_attachment.handle = color_;
    color_attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    color_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    color_attachment.clear_value.color = {{0.0f, 0.0f, 0.0f, 1.0f}};

    const VkRect2D render_area{{0, 0}, extent_};
    ctx.BeginRendering({&color_attachment, 1}, nullptr, render_area);

    SetViewportScissor(ctx.cmd_buffer, extent_);
    ApplyRasterState(ctx.cmd_buffer, {.cull_mode = VK_CULL_MODE_NONE, .depth_test = false, .depth_write = false});

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};
    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    // The acceleration structure is a per-frame push descriptor for the same reason as in the
    // opaque pass: the structure is rebuilt every frame and cannot live in a material set.
    const ShaderReflectedBinding* as_binding = nullptr;
    for (const ShaderReflectedBinding& binding : shader->reflection.bindings) {
        if (binding.kind == ShaderResourceKind::AccelerationStructure) {
            as_binding = &binding;
            break;
        }
    }
    if (as_binding == nullptr) {
        LogError(LogCategory::Graphics, "RayTrace: shader has no acceleration structure binding");
        ctx.EndRendering();
        return;
    }

    VkAccelerationStructureKHR tlas = tlas_;
    VkWriteDescriptorSetAccelerationStructureKHR as_info{
        VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR};
    as_info.accelerationStructureCount = 1;
    as_info.pAccelerationStructures = &tlas;

    VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
    write.dstBinding = as_binding->binding;
    write.descriptorCount = 1;
    write.descriptorType = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
    write.pNext = &as_info;
    vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader->layout, as_binding->set, 1, &write);

    const VkDeviceAddress scene_address = scene_alloc.bda_address;
    vkCmdPushConstants(ctx.cmd_buffer, shader->layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                       sizeof(scene_address), &scene_address);

    // One full-screen triangle; the ray is built per fragment.
    vkCmdDraw(ctx.cmd_buffer, 3, 1, 0, 0);

    ctx.EndRendering();

    if (accumulate_ && history_sample_ < kMaxHistorySamples)
        ++history_sample_;
}

}  // namespace tryengine::graphics
