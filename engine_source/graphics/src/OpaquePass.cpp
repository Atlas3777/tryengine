#include "engine/graphics/OpaquePass.hpp"

#include <algorithm>
#include <daScript/simulate/aot_builtin_matrix.h>

#include "engine/core/Engine.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/ShaderReflection.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

namespace {

struct DaslangDrawCall {
    das::float4x4 world_matrix;
    uint64_t mesh;
    uint64_t material;
    uint64_t entity_id;
    const das::float4x4* palette;  // совпадает с [cpp_layout] struct DrawCall в Render.das
    uint32_t joint_count;
    uint32_t _pad;
};

static_assert(sizeof(DaslangDrawCall) == 104);

struct GeometryPointers {
    VkDeviceAddress positions;   // BDA: Массив позиций (12 байт / вершина)
    VkDeviceAddress attributes;  // BDA: Сырой байтовый буфер упакованных атрибутов
    uint32_t attribute_flags;    // Битовая маска MeshAttributeFlags
    uint32_t attribute_stride;   // Полный размер атрибутов вершины (в байтах)
};

struct alignas(16) GPUObjectData {
    das::float4x4 model;
    das::float4x4 normalMatrix;
    GeometryPointers pointers;
    VkDeviceAddress palette;  // BDA: палитра скелета, 0 у жёсткого меша
    uint32_t joint_count;
    uint32_t _pad;
};

static_assert(sizeof(GPUObjectData) == 176, "GPUObjectData size must match Standard.slang layout");

struct alignas(16) FragmentDataGPU {
    VkDeviceAddress camera;  // BDA на CameraGPU
    VkDeviceAddress lights;  // BDA на массив PointLightGPU
    uint32_t light_count;
    uint32_t _pad[3];
    das::float4 ambient_color;
    das::float4 view_pos;
    // Хвост блока: шейдер, собранный до directional light'а, его не читает, а добавление
    // в конец не сдвигает ни одного поля, которое он уже видит.
    DirectionalLightGPU sun;
};

static_assert(sizeof(FragmentDataGPU) == 112, "FragmentDataGPU must match FragmentData in engine/opaque.slang");

struct PushConstants {
    VkDeviceAddress objects;   // BDA массив объектов GPUObjectData
    VkDeviceAddress fragment;  // BDA указатель на FragmentData (Camera, Lights)
};

eastl::vector<MeshDrawCall> CollectDrawable(core::Engine& engine, ProceduralMeshCache* procedural, uint64_t frame) {
    eastl::vector<MeshDrawCall> draw_calls;

    auto& script = engine.Get<core::ScriptSystem>();
    // Loading / failed first load: there is nothing to draw and a log line per frame would
    // bury the actual error in the ring buffer.
    if (!script.IsReady())
        return draw_calls;

    auto result = script.SimpleReturnUnsafe<"get_render_obj", das::Array*>();
    if (!result.has_value()) {
        LogError(result.error().Message());
        return draw_calls;
    }

    const auto array = *result;
    if (array == nullptr)
        return draw_calls;

    DaslangDrawCall* draws = reinterpret_cast<DaslangDrawCall*>(array->data);
    eastl::span draw_span(draws, array->size);

    for (const auto& draw_call : draw_span) {
        auto* mesh = reinterpret_cast<Mesh*>(draw_call.mesh);
        auto* material = reinterpret_cast<Material*>(draw_call.material);

        MeshDrawCall cmd{};
        cmd.mesh = mesh;
        cmd.material = material;
        cmd.model_matrix = draw_call.world_matrix;
        cmd.entity_id = draw_call.entity_id;
        cmd.palette = draw_call.palette;
        cmd.joint_count = draw_call.joint_count;

        const uint16_t shader_id = static_cast<uint16_t>(reinterpret_cast<uintptr_t>(&material->shader) & 0xFFFF);
        const uint16_t material_id = static_cast<uint16_t>(reinterpret_cast<uintptr_t>(material) & 0xFFFF);
        const uint16_t mesh_id = static_cast<uint16_t>(reinterpret_cast<uintptr_t>(mesh) & 0xFFFF);

        cmd.sorting_key = (static_cast<uint64_t>(shader_id) << 32) | (static_cast<uint64_t>(material_id) << 16) |
                          static_cast<uint64_t>(mesh_id);

        // Runtime-generated meshes are owned by their cache: a draw is what keeps one alive.
        if (procedural)
            procedural->Touch(mesh, frame);

        draw_calls.push_back(cmd);
    }

    return draw_calls;
}

}  // namespace

void OpaquePass::Collect(CollectContext& ctx) {
    auto camera = ctx.cpu_bb.GetAs<CameraData>(RGTag_v<"Camera">);
    const auto viewport_size = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    viewport_ = *viewport_size;

    GlobalLight light;
    light.ambient_color = das::float4(0.1f, 0.1f, 0.1f, 0.0f);
    light.view_pos = das::float4(camera->position.x, camera->position.y, camera->position.z, 0.0f);

    ctx.cpu_bb.Put(RGTag_v<"GlobalLightUBO">, light);

    point_lights_ = CollectLight(ctx.engine);
    sun_ = CollectDirectionalLight(ctx.engine);
    // Один TLAS на кадр на сцену: его строит первый Opaque-проход, который дошёл до записи
    // команд (в редакторе проходов два, но команда и сцена у них общие).
    ray_tracing_ = &ctx.engine.Get<RayTracingScene>();
    frame_index_ = ctx.frame_index;

    // Runtime meshes are freed when nothing draws them; the purge runs once per frame, and
    // touching a mesh below stamps it with this frame.
    auto* procedural = ctx.engine.TryGet<ProceduralMeshCache>();
    if (procedural)
        procedural->Purge(ctx.frame_index);
    if (auto* settings = ctx.engine.TryGet<RenderSettings>())
        wireframe_ = settings->wireframe;
    draw_queue_ = CollectDrawable(ctx.engine, procedural, ctx.frame_index);
    std::sort(draw_queue_.begin(), draw_queue_.end(),
              [](const MeshDrawCall& a, const MeshDrawCall& b) { return a.sorting_key < b.sorting_key; });
}

void OpaquePass::Setup(RenderGraphBuilder& builder) {
    RGTextureDesc scene_color_desc{
        .width = viewport_.width,
        .height = viewport_.height,
        .layers = 1,
        .mips = 1,
        .format = VK_FORMAT_R8G8B8A8_UNORM,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
        .debug_name = "SceneColor"};

    RGTextureDesc scene_depth_desc{.width = viewport_.width,
                                   .height = viewport_.height,
                                   .layers = 1,
                                   .mips = 1,
                                   .format = VK_FORMAT_D32_SFLOAT,
                                   .usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
                                   .aspect_mask = VK_IMAGE_ASPECT_DEPTH_BIT,
                                   .debug_name = "SceneDepth"};

    RGResourceHandle color_rt = builder.CreateTexture("SceneColor", scene_color_desc);
    RGResourceHandle depth_rt = builder.CreateTexture("SceneDepth", scene_depth_desc);

    color_ = builder.Write(color_rt, RGUsageHint::ColorAttachment);
    depth_ = builder.Write(depth_rt, RGUsageHint::DepthStencilAttachment);

    builder.Export(RGTag_v<"ForwardColor">, color_);
}

void OpaquePass::Execute(RGExecuteContext& ctx) {
    RGColorAttachment color_attachment{};
    color_attachment.handle = color_;
    color_attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    color_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    color_attachment.clear_value.color = {{0.1f, 0.1f, 0.12f, 1.0f}};

    RGDepthStencilAttachment depth_attachment{};
    depth_attachment.handle = depth_;
    depth_attachment.depth_load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;
    depth_attachment.clear_value.depthStencil = {1.0f, 0};

    // Сборка TLAS — команда, которая записывается до начала render pass: внутри него
    // vkCmdBuildAccelerationStructuresKHR запрещён.
    if (ray_tracing_)
        ray_tracing_->RecordBuild(ctx.cmd_buffer, frame_index_, draw_queue_);

    const VkRect2D render_area{{0, 0}, viewport_};
    ctx.BeginRendering({&color_attachment, 1}, &depth_attachment, render_area);

    SetViewportScissor(ctx.cmd_buffer, viewport_);
    RasterState raster{};
    raster.polygon_mode = wireframe_ ? VK_POLYGON_MODE_LINE : VK_POLYGON_MODE_FILL;
    ApplyRasterState(ctx.cmd_buffer, raster);

    RecordDraws(ctx);

    ctx.EndRendering();
}

void OpaquePass::RecordDraws(RGExecuteContext& ctx) {
    // if (draw_queue_.empty()) {
    // return;
    // }

    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* light_ubo = ctx.cpu_bb->GetAs<GlobalLight>(RGTag_v<"GlobalLightUBO">);
    TRY_ASSERT(camera_cpu && light_ubo, "Camera or LightUBO missing in CPUBlackboard!");

    CameraGPU camera_gpu{.view = camera_cpu->view, .proj = camera_cpu->proj};
    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera_gpu, sizeof(CameraGPU), alignof(CameraGPU));

    TransientAllocation lights_alloc = ctx.AllocateTransient(
        point_lights_.data(), sizeof(PointLightGPU) * point_lights_.size(), alignof(PointLightGPU));

    FragmentDataGPU frag_data{.camera = camera_alloc.bda_address,
                              .lights = lights_alloc.bda_address,
                              .light_count = static_cast<uint32_t>(point_lights_.size()),
                              .ambient_color = light_ubo->ambient_color,
                              .view_pos = light_ubo->view_pos,
                              .sun = sun_};
    TransientAllocation frag_alloc =
        ctx.AllocateTransient(&frag_data, sizeof(FragmentDataGPU), alignof(FragmentDataGPU));

    const auto& draw_queue = draw_queue_;

    TransientAllocation objects_alloc =
        ctx.AllocateTransient(nullptr, sizeof(GPUObjectData) * draw_queue.size(), alignof(GPUObjectData));
    GPUObjectData* mapped_objects = reinterpret_cast<GPUObjectData*>(objects_alloc.mapped_ptr);

    // Skin palettes live for one frame: they are copied from the script's matrices into this
    // transient buffer, and every skinned draw points at its own slice through the BDA.
    size_t total_joints = 0;
    for (const MeshDrawCall& queued : draw_queue)
        total_joints += queued.joint_count;
    TransientAllocation palette_alloc = ctx.AllocateTransient(
        nullptr, sizeof(das::float4x4) * (total_joints > 0 ? total_joints : 1), alignof(das::float4x4));
    auto* mapped_palette = reinterpret_cast<das::float4x4*>(palette_alloc.mapped_ptr);
    size_t palette_cursor = 0;

    // TLAS текущего слота кадра: его передаёт push-дескриптор set 0, потому что структура
    // перестраивается каждый кадр и в наборе материала жить не может.
    VkAccelerationStructureKHR tlas = ray_tracing_ ? ray_tracing_->Tlas(frame_index_) : VK_NULL_HANDLE;

    Shader* current_shader = nullptr;
    const Material* current_material = nullptr;
    // Binding of the shader's acceleration structure (set 0), null for shaders without one.
    const ShaderReflectedBinding* current_as_binding = nullptr;

    // One draw per object, with that object's slot in the push constants.
    //
    // The frame wants batching and used to do it: one `vkCmdDrawIndexedIndirect` with a command per
    // object in the batch. On an NVIDIA 3050 (driver 550.x) a batch of three hung the GPU —
    // `NVRM: Xid 109, CTX SWITCH TIMEOUT` — in every form tried: one indirect call with
    // `drawCount = N` and `instanceCount = 1`, and one with `drawCount = 1` and `instanceCount = N`.
    // Two objects batched fine, and a single object always drew. The object data, the struct
    // layouts (checked against the SPIR-V member offsets) and the draw parameters were all verified
    // correct, so the cause stayed inside the driver; a plain draw per object is the form that
    // works. Restore batching only with a measurement and a test on the driver in question.
    for (size_t i = 0; i < draw_queue.size(); ++i) {
        const auto& cmd = draw_queue[i];
        if (!cmd.mesh || !cmd.mesh->position_buffer_addr || !cmd.mesh->attribute_buffer_addr ||
            !cmd.mesh->index_buffer || !cmd.material) {
            continue;
        }

        Shader& shader = *cmd.material->shader;
        const Material& material = *cmd.material;
        const Mesh& mesh = *cmd.mesh;

        // Привязка шейдера
        if (&shader != current_shader) {
            VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
            VkShaderEXT shaders[] = {shader.vertex_shader, shader.fragment_shader};
            vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

            current_shader = &shader;
            current_material = nullptr;
            current_as_binding = nullptr;
            for (const ShaderReflectedBinding& binding : shader.reflection.bindings) {
                if (binding.kind == ShaderResourceKind::AccelerationStructure) {
                    current_as_binding = &binding;
                    break;
                }
            }
        }

        // A draw whose shader reads the acceleration structure cannot run without it: an
        // unbound push descriptor is a read of whatever the GPU finds at that address.
        if (current_as_binding && tlas == VK_NULL_HANDLE)
            continue;

        // Привязка материала
        if (&material != current_material) {
            if (shader.reflection.HasMaterialBindings() && material.descriptor_set != VK_NULL_HANDLE) {
                vkCmdBindDescriptorSets(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                        static_cast<uint32_t>(BindingScope::Material), 1, &material.descriptor_set, 0,
                                        nullptr);
            }
            current_material = &material;
        }

        // Записываем данные объекта прямо в маппленный транзиентный буфер.
        GPUObjectData& obj = mapped_objects[i];
        obj.model = cmd.model_matrix;
        obj.normalMatrix = das::float4x4_transpose(das::float4x4_inverse(cmd.model_matrix));
        obj.pointers = {cmd.mesh->position_buffer_addr, cmd.mesh->attribute_buffer_addr,
                        (uint32_t) cmd.mesh->attribute_flags, cmd.mesh->attribute_stride};
        obj.palette = 0;
        obj.joint_count = 0;
        obj._pad = 0;
        if (cmd.joint_count > 0 && cmd.palette != nullptr) {
            das::float4x4* dst = mapped_palette + palette_cursor;
            memcpy(dst, cmd.palette, sizeof(das::float4x4) * cmd.joint_count);
            obj.palette = palette_alloc.bda_address + palette_cursor * sizeof(das::float4x4);
            obj.joint_count = cmd.joint_count;
            palette_cursor += cmd.joint_count;
        }

        vkCmdBindIndexBuffer(ctx.cmd_buffer, mesh.index_buffer, 0, mesh.index_type);

        PushConstants pc{};
        pc.objects = objects_alloc.bda_address + (i * sizeof(GPUObjectData));
        pc.fragment = frag_alloc.bda_address;

        vkCmdPushConstants(ctx.cmd_buffer, shader.layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                           sizeof(PushConstants), &pc);

        if (current_as_binding) {
            VkWriteDescriptorSetAccelerationStructureKHR as_info{
                VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR};
            as_info.accelerationStructureCount = 1;
            as_info.pAccelerationStructures = &tlas;

            VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstBinding = current_as_binding->binding;
            write.descriptorCount = 1;
            write.descriptorType = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
            write.pNext = &as_info;

            vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                   current_as_binding->set, 1, &write);
        }

        vkCmdDrawIndexed(ctx.cmd_buffer, mesh.num_indices, 1, 0, 0, 0);
    }
}

}  // namespace tryengine::graphics