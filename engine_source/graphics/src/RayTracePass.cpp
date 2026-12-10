#include "engine/graphics/RayTracePass.hpp"

#include <cmath>

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/OpaquePass.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

static_assert(sizeof(RayTracePass::MaterialRecord) == 32, "MaterialRecord must match TraceMaterial");
static_assert(sizeof(RayTracePass::InstanceRecord) == 192, "InstanceRecord must match TraceInstance");
static_assert(sizeof(RayTracePass::SceneRecord) == 240, "SceneRecord must match TraceScene");

//! Samples per pixel per frame. Two keeps the preview interactive on a laptop GPU; the image
//! is still traced at full resolution, so this is the only quality knob the lab needs.
constexpr uint32_t kSamplesPerPixel = 4;
constexpr uint32_t kMaxBounces = 4;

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

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    if (settings == nullptr || !settings->ray_trace)
        return;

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
    frame_index_ = ctx.frame_index;
    sun_ = CollectDirectionalLight(ctx.engine);

    draws_.assign(queue.begin(), queue.end());
    BuildTables();
    enabled_ = true;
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
        if (!draw.material->GetParamRaw("albedo_color", &material.albedo, sizeof(material.albedo)))
            material.albedo = das::float4(1.0f, 1.0f, 1.0f, 1.0f);
        material.roughness = MaterialFloat(*draw.material, "roughness", 0.5f);
        material.metallic = MaterialFloat(*draw.material, "metallic", 0.0f);
        const float ior = MaterialFloat(*draw.material, "ior", 0.0f);
        material.ior = ior > 1.0f ? std::fmin(ior, 3.0f) : 1.5f;
        material.transmission = std::fmin(std::fmax(MaterialFloat(*draw.material, "transmission", 0.0f), 0.0f), 1.0f);
    }
}

void RayTracePass::Setup(RenderGraphBuilder& builder) {
    color_ = builder.Write(RGTag_v<"SceneColor">, RGUsageHint::ColorAttachment);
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
    scene.sun_color = das::float3(sun_.color_intensity.x, sun_.color_intensity.y, sun_.color_intensity.z);
    scene.sun_intensity = sun_.color_intensity.w;
    scene.ambient = das::float3(0.06f, 0.065f, 0.075f);
    scene.screen_width = static_cast<float>(extent_.width);
    scene.screen_height = static_cast<float>(extent_.height);
    scene.samples = kSamplesPerPixel;
    scene.max_bounces = kMaxBounces;
    scene.sun_shadows = sun_.params.x > 0.5f ? 1u : 0u;
    scene.seed = frame_index_;

    const size_t instance_bytes = sizeof(InstanceRecord) * instances_.size();
    const size_t material_bytes = sizeof(MaterialRecord) * materials_.size();
    TransientAllocation instances_alloc =
        ctx.AllocateTransient(instances_.data(), instance_bytes, alignof(InstanceRecord));
    TransientAllocation materials_alloc =
        ctx.AllocateTransient(materials_.data(), material_bytes, alignof(MaterialRecord));
    scene.instances = instances_alloc.bda_address;
    scene.materials = materials_alloc.bda_address;
    scene.instance_count = static_cast<uint32_t>(instances_.size());
    scene.material_count = static_cast<uint32_t>(materials_.size());
    TransientAllocation scene_alloc = ctx.AllocateTransient(&scene, sizeof(scene), alignof(SceneRecord));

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
}

}  // namespace tryengine::graphics
