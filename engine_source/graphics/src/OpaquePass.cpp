#include "engine/graphics/OpaquePass.hpp"

#include <algorithm>
#include <daScript/simulate/aot_builtin_matrix.h>

#include "engine/core/Engine.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/graphics/OpaqueData.hpp"
#include "engine/graphics/ProceduralMesh.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RayTracing.hpp"
#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/ShaderReflection.hpp"
#include "engine/graphics/UpscalePass.hpp"
#include "engine/graphics/VulkanDevice.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"

namespace tryengine::graphics {

namespace {

struct DaslangDrawCall {
    das::float4x4 world_matrix;
    das::float4x4 prev_world_matrix;
    uint64_t mesh;
    uint64_t material;
    uint64_t entity_id;
    const das::float4x4* palette;  // совпадает с [cpp_layout] struct DrawCall в Render.das
    const das::float4x4* prev_palette;
    uint32_t joint_count;
    //! DrawCall.flags: bit 0 marks a generated terrain chunk.
    uint32_t flags;
};

static_assert(sizeof(DaslangDrawCall) == 176);

//! Отрицательный сдвиг уровня мипа для рендера ниже целевого разрешения: аппаратные
//! производные в меньшем таргете крупнее, поэтому выборка уезжает на более грубый мип и
//! апскейлер получает уже потерянную деталь. `log2(render / target)` возвращает уровень на
//! место; зажим — защита от бессмысленных значений при экстремальном апскейле.
float MipBias(VkExtent2D render, VkExtent2D target) {
    if (render.width == 0 || target.width == 0 || render.width >= target.width)
        return 0.0f;
    const float bias = std::log2(static_cast<float>(render.width) / static_cast<float>(target.width));
    return std::max(bias, -3.0f);
}

struct FrustumPlane {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float w = 0.0f;
};

//! Six clip-space planes of a row-vector view-projection matrix. Vulkan's depth range is 0..1,
//! so the near plane is `z >= 0` and the far plane is `z <= w`; the y flip of the projection
//! does not change the extraction (the planes are just columns of the matrix).
void ExtractFrustum(const das::float4x4& m, FrustumPlane out[6]) {
    auto cell = [&m](int row, int col) -> float {
        const das::float4& r = m.m[row];
        switch (col) {
            case 0:
                return r.x;
            case 1:
                return r.y;
            case 2:
                return r.z;
            default:
                return r.w;
        }
    };
    auto column = [&cell](int col) -> FrustumPlane {
        return FrustumPlane{cell(0, col), cell(1, col), cell(2, col), cell(3, col)};
    };
    auto add = [](const FrustumPlane& a, const FrustumPlane& b) -> FrustumPlane {
        return FrustumPlane{a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w};
    };
    auto sub = [](const FrustumPlane& a, const FrustumPlane& b) -> FrustumPlane {
        return FrustumPlane{a.x - b.x, a.y - b.y, a.z - b.z, a.w - b.w};
    };
    const FrustumPlane c0 = column(0);
    const FrustumPlane c1 = column(1);
    const FrustumPlane c2 = column(2);
    const FrustumPlane c3 = column(3);
    out[0] = add(c0, c3);
    out[1] = sub(c3, c0);
    out[2] = add(c1, c3);
    out[3] = sub(c3, c1);
    out[4] = c2;
    out[5] = sub(c3, c2);
}

//! AABB of the draw in world space. Skinned draws carry a palette and an identity model
//! matrix, so their mesh bounds say nothing about where the skin lands; they are never culled.
//! A draw whose mesh has no real bounds is kept as well: culling must not be able to create a
//! hole, only remove work that is provably off screen.
bool VisibleInFrustum(const MeshDrawCall& draw, const FrustumPlane planes[6]) {
    if (draw.mesh == nullptr || draw.joint_count > 0)
        return true;
    const Mesh& mesh = *draw.mesh;
    if (mesh.bbox_min[0] > mesh.bbox_max[0] || mesh.bbox_min[1] > mesh.bbox_max[1] ||
        mesh.bbox_min[2] > mesh.bbox_max[2])
        return true;

    float box_min[3] = {1.0e30f, 1.0e30f, 1.0e30f};
    float box_max[3] = {-1.0e30f, -1.0e30f, -1.0e30f};
    for (int mask = 0; mask < 8; ++mask) {
        const float lx = (mask & 1) != 0 ? mesh.bbox_max[0] : mesh.bbox_min[0];
        const float ly = (mask & 2) != 0 ? mesh.bbox_max[1] : mesh.bbox_min[1];
        const float lz = (mask & 4) != 0 ? mesh.bbox_max[2] : mesh.bbox_min[2];
        const das::float4x4& m = draw.model_matrix;
        const float wx = lx * m.m[0].x + ly * m.m[1].x + lz * m.m[2].x + m.m[3].x;
        const float wy = lx * m.m[0].y + ly * m.m[1].y + lz * m.m[2].y + m.m[3].y;
        const float wz = lx * m.m[0].z + ly * m.m[1].z + lz * m.m[2].z + m.m[3].z;
        box_min[0] = std::min(box_min[0], wx);
        box_min[1] = std::min(box_min[1], wy);
        box_min[2] = std::min(box_min[2], wz);
        box_max[0] = std::max(box_max[0], wx);
        box_max[1] = std::max(box_max[1], wy);
        box_max[2] = std::max(box_max[2], wz);
    }

    for (int i = 0; i < 6; ++i) {
        const FrustumPlane& plane = planes[i];
        const float px = plane.x >= 0.0f ? box_max[0] : box_min[0];
        const float py = plane.y >= 0.0f ? box_max[1] : box_min[1];
        const float pz = plane.z >= 0.0f ? box_max[2] : box_min[2];
        if (plane.x * px + plane.y * py + plane.z * pz + plane.w < 0.0f)
            return false;
    }
    return true;
}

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
        cmd.prev_model_matrix = draw_call.prev_world_matrix;
        cmd.entity_id = draw_call.entity_id;
        cmd.palette = draw_call.palette;
        cmd.prev_palette = draw_call.prev_palette;
        cmd.joint_count = draw_call.joint_count;
        cmd.terrain = (draw_call.flags & 1u) != 0u;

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

//! Point sampler of the sun's shadow map: nearest, clamp to edge, one mip. The material does
//! its own 3x3 filter, so a linear filter over depth would only blur two surfaces into a
//! distance neither of them has.
bool CreateShadowSampler(VkDevice device, VkSampler& sampler) {
    if (sampler != VK_NULL_HANDLE)
        return true;

    VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    info.magFilter = VK_FILTER_NEAREST;
    info.minFilter = VK_FILTER_NEAREST;
    info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
    info.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.maxLod = 0.0f;
    if (vkCreateSampler(device, &info, nullptr, &sampler) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Opaque: failed to create the shadow sampler");
        sampler = VK_NULL_HANDLE;
        return false;
    }
    return true;
}

bool CreateEnvSampler(VkDevice device, VkSampler& sampler) {
    if (sampler != VK_NULL_HANDLE)
        return true;

    VkSamplerCreateInfo info{VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO};
    info.magFilter = VK_FILTER_LINEAR;
    info.minFilter = VK_FILTER_LINEAR;
    info.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
    info.addressModeU = VK_SAMPLER_ADDRESS_MODE_REPEAT;
    info.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    info.maxLod = 0.0f;
    if (vkCreateSampler(device, &info, nullptr, &sampler) != VK_SUCCESS) {
        LogError(LogCategory::Graphics, "Opaque: failed to create the environment sampler");
        sampler = VK_NULL_HANDLE;
        return false;
    }
    return true;
}

}  // namespace

OpaquePass::~OpaquePass() {
    if (device_ != nullptr && shadow_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), shadow_sampler_, nullptr);
    if (device_ != nullptr && env_sampler_ != VK_NULL_HANDLE)
        vkDestroySampler(device_->GetDevice(), env_sampler_, nullptr);
}

void OpaquePass::Collect(CollectContext& ctx) {
    TRY_PROFILE_SCOPE("Opaque.Collect");
    auto camera = ctx.cpu_bb.GetAs<CameraData>(RGTag_v<"Camera">);
    const auto viewport_size = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"RenderSize">);
    viewport_ = *viewport_size;
    const auto* target_size = ctx.cpu_bb.GetAs<VkExtent2D>(RGTag_v<"ViewportSize">);
    target_ = target_size != nullptr ? *target_size : viewport_;

    // Камера этого кадра в форме апскейлера. Проекция без сдвига — то, из чего считаются
    // векторы движения; сдвиг прошлого кадра нужен там же, поэтому история хранится здесь,
    // а не в каждом проходе сцены по своей копии.
    CameraMotion motion{};
    motion.view_proj = das::float4x4_mul(camera->proj, camera->view);
    motion.prev_view_proj = prev_view_proj_.m[0].x != 0.0f ? prev_view_proj_ : motion.view_proj;
    prev_view_proj_ = motion.view_proj;
    // Сцена сдвигается только тогда, когда этот сдвиг кто-то прочитает: субпиксельная сетка
    // нужна разрешению с историей (DLSS или TAA), а без неё это ровно одно пиксельное
    // дрожание всей картинки на кадр — оно и было видно как «камеру трясёт» при
    // `--upscaler off`. `prev_jitter` нужен TAA: история прошлого кадра лежит в его
    // джиттер-пространстве, и без поправки она уезжает на разницу сдвигов.
    const bool temporal = TemporalUpscaleActive(ctx.engine);
    // Motion vectors are a property of a temporal consumer: with no upscaler keeping a history
    // the target is written by every shaded pixel and read by nobody. The pass leaves it out
    // of the attachment list instead of paying a full-resolution write for nothing.
    temporal_ = temporal;
    const das::float2 jitter = temporal ? HaltonJitter(jitter_frame_++) : das::float2(0.0f, 0.0f);
    if (!temporal)
        jitter_frame_ = 0;
    motion.jitter_x = jitter.x;
    motion.jitter_y = jitter.y;
    motion.prev_jitter_x = (temporal && had_jitter_) ? prev_jitter_x_ : 0.0f;
    motion.prev_jitter_y = (temporal && had_jitter_) ? prev_jitter_y_ : 0.0f;
    prev_jitter_x_ = jitter.x;
    prev_jitter_y_ = jitter.y;
    had_jitter_ = temporal;
    // Сдвиг проекции кладётся в саму матрицу: сцена рисуется с ним, а `view_proj` без него
    // остаётся тем, из чего шейдер считает векторы движения. Считается он здесь, потому что
    // дальше его использует ещё и небо: у неба та же картинка, и полпикселя разницы с
    // геометрией NGX прочитать не может.
    //
    // У перспективной матрицы `m[2].w == -1`, то есть `clip.w == -z`, поэтому прибавление
    // `2 * пикселя / размер` к `m[2]` смещает отсчёт на `-пиксель`. NGX же сообщают
    // `+пиксель` — он вычитает сдвиг при перепроецировании истории. Знак поэтому минус:
    // тогда смещение отсчёта совпадает с сообщённым, и история не уезжает на пиксель.
    motion.jittered_proj = camera->proj;
    motion.jittered_proj.m[2].x -= 2.0f * jitter.x / static_cast<float>(viewport_.width);
    motion.jittered_proj.m[2].y -= 2.0f * jitter.y / static_cast<float>(viewport_.height);
    ctx.cpu_bb.Put(RGTag_v<"CameraMotion">, motion);

    GlobalLight light;
    light.ambient_color = das::float4(0.1f, 0.1f, 0.1f, 0.0f);
    light.view_pos = das::float4(camera->position.x, camera->position.y, camera->position.z, 0.0f);

    ctx.cpu_bb.Put(RGTag_v<"GlobalLightUBO">, light);

    point_lights_ = CollectLight(ctx.engine);
    sun_ = CollectDirectionalLight(ctx.engine);
    ray_tracing_ = ctx.engine.TryGet<RayTracingScene>();
    frame_index_ = ctx.frame_index;

    // Runtime meshes are freed when nothing draws them; the purge runs once per frame, and
    // touching a mesh below stamps it with this frame.
    auto* procedural = ctx.engine.TryGet<ProceduralMeshCache>();
    if (procedural)
        procedural->Purge(ctx.frame_index);
    if (const auto* settings = ctx.engine.TryGet<RenderSettings>()) {
        wireframe_ = settings->wireframe;
        // The sky block is read by the material's ambient and reflections; the app filled it
        // from the scene's `Sky` component this frame. No copy means the clear-sky defaults.
        sky_ = settings->sky;
    }
    // Published by `DepthPrepass::Collect`, which runs earlier in the node order.
    const auto* prepass = ctx.cpu_bb.GetAs<bool>(RGTag_v<"PrepassActive">);
    prepass_ = prepass != nullptr && *prepass;
    // The depth target's role changes with the prepass: with one it is only tested, without
    // one this pass clears and writes it. The graph caches the access list, so a flip has to
    // rebuild it once; a rebuild per frame is not needed, the mode is stable in practice.
    if (prepass_ != setup_prepass_) {
        setup_prepass_ = prepass_;
        ctx.graph.Invalidate();
    }
    ao_sampler_ = ctx.graph.GetDevice().GetDefaultWhiteTexture().sampler;
    // Published by `CsmPass::Collect`, which also runs earlier: the graph collects every node
    // before it executes any. An empty block means "the material takes the ray-query path".
    if (const auto* shadows = ctx.cpu_bb.GetAs<ShadowDataGPU>(RGTag_v<"ShadowData">))
        shadows_ = *shadows;
    else
        shadows_ = ShadowDataGPU{};
    device_ = &ctx.graph.GetDevice();
    {
        TRY_PROFILE_SCOPE("Opaque.SceneRead");
        draw_queue_ = CollectDrawable(ctx.engine, procedural, ctx.frame_index);
    }
    {
        TRY_PROFILE_SCOPE("Opaque.Sort");
        std::sort(draw_queue_.begin(), draw_queue_.end(),
                  [](const MeshDrawCall& a, const MeshDrawCall& b) { return a.sorting_key < b.sorting_key; });
    }
    {
        TRY_PROFILE_SCOPE("Opaque.Cull");
        FrustumPlane planes[6];
        ExtractFrustum(das::float4x4_mul(motion.jittered_proj, camera->view), planes);
        raster_queue_.clear();
        opaque_queue_.clear();
        terrain_queue_.clear();
        raster_queue_.reserve(draw_queue_.size());
        opaque_queue_.reserve(draw_queue_.size());
        for (const MeshDrawCall& draw : draw_queue_) {
            if (!VisibleInFrustum(draw, planes))
                continue;
            raster_queue_.push_back(draw);
            if (draw.terrain)
                terrain_queue_.push_back(draw);
            else
                opaque_queue_.push_back(draw);
        }
        ctx.cpu_bb.Put(RGTag_v<"RasterDraws">,
                       RasterDrawRequest{eastl::span<const MeshDrawCall>(raster_queue_.data(), raster_queue_.size())});
    }

    // The TLAS pass instantiates exactly this list. The span stays valid until the next
    // Collect, and every Collect of the frame runs before any Execute, so the pass that builds
    // the structure may execute before this pass does.
    //
    // A ray is traced only when the sun has no cascade to compare against: with a map fitted,
    // `sunShadow` returns before the ray query, and the structure would be built for a binding
    // the material never reads (0.13 ms of a 2.83 ms frame on the 3050 at 1920x1080). The build
    // is skipped then, and the slot's handle stays bindable. It has to be *current*, though:
    // the ray path reads it the moment cascades are turned off (live reload, a scene change),
    // and a structure from before a rebuild traces a world that no longer exists. A slot with
    // no structure at all builds one, which is the first frame of the process.
    const auto* ray_tracing = ctx.engine.TryGet<RayTracingScene>();
    const bool ray_shadows = sun_.cast_shadows > 0.5f && shadows_.count == 0;
    const bool has_structure = ray_tracing != nullptr && ray_tracing->Tlas(ctx.frame_index) != VK_NULL_HANDLE;
    ctx.cpu_bb.Put(RGTag_v<"TlasBuild">,
                   TlasBuildRequest{eastl::span<const MeshDrawCall>(draw_queue_.data(), draw_queue_.size()),
                                    ray_shadows || !has_structure});
}

void OpaquePass::Setup(RenderGraphBuilder& builder) {
    RGTextureDesc scene_color_desc{
        .width = viewport_.width,
        .height = viewport_.height,
        .layers = 1,
        .mips = 1,
        // Полу-float, а не 8 бит: солнце и спекуляр дают значения больше единицы, и только
        // здесь они ещё пересветы. Тонмаппинг (`TonemapPass`) сводит их к дисплею, поэтому
        // оба scope-а рисуют в один и тот же формат.
        .format = VK_FORMAT_R16G16B16A16_SFLOAT,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
        .debug_name = "SceneColor"};

    // Векторы движения: пара float на пиксель, в NDC. Второй цветовой таргет того же прохода —
    // единственное место, где они ещё дёшевы: отдельный проход стоил бы повторной отрисовки
    // всей сцены.
    RGTextureDesc scene_motion_desc{.width = viewport_.width,
                                    .height = viewport_.height,
                                    .layers = 1,
                                    .mips = 1,
                                    .format = VK_FORMAT_R16G16_SFLOAT,
                                    .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                                    .aspect_mask = VK_IMAGE_ASPECT_COLOR_BIT,
                                    .debug_name = "SceneMotion"};

    RGResourceHandle color_rt = builder.CreateTexture("SceneColor", scene_color_desc);
    RGResourceHandle motion_rt = builder.CreateTexture("SceneMotion", scene_motion_desc);

    color_ = builder.Write(color_rt, RGUsageHint::ColorAttachment);
    motion_ = builder.Write(motion_rt, RGUsageHint::ColorAttachment);
    // `SceneDepth` belongs to `DepthPrepass` when a prepass runs: it cleared it and wrote the
    // geometry there, and this pass only tests against it (EQUAL). Declaring a write here
    // would make this pass the producer of the depth, and every depth reader — SSAO included —
    // would be ordered after the shading pass, closing the SSAO -> blur -> opaque cycle.
    // Without a prepass this pass owns the buffer again and must stay its writer.
    depth_ = prepass_ ? builder.Read(RGTag_v<"SceneDepth">, RGUsageHint::DepthStencilAttachmentRead)
                      : builder.Write(RGTag_v<"SceneDepth">, RGUsageHint::DepthStencilAttachment);
    // `SceneAO` is resolved between the prepass and this pass; every material with the
    // `ao_map` binding reads it, and `Standard` multiplies its ambient term by it.
    ao_ = builder.Read(RGTag_v<"SceneAO">, RGUsageHint::ShaderRead);
    // The sun's cascades, drawn by `CsmPass` before anything is shaded. Declared here so the
    // graph orders the depth pass before this one and transitions the array to a sampled
    // layout; the material reads it through a push descriptor, which the graph cannot see.
    shadow_map_ = builder.Read(RGTag_v<"CsmShadows">, RGUsageHint::ShaderRead);
    // Sky radiance precomputed by `SkyEnvironmentPass` this frame, for the materials whose
    // ambient specular samples it instead of evaluating the whole sky per pixel.
    env_ = builder.Read(RGTag_v<"SkyEnvironment">, RGUsageHint::ShaderRead);

    // Экспортируем именно тот тег, который пишут остальные проходы сцены (небо, сетка,
    // гизмо): апскейл читает его и отдаёт в `ForwardColor` уже в целевом разрешении.
    builder.Export(RGTag_v<"SceneColor">, color_);
    builder.Export(RGTag_v<"SceneMotion">, motion_);
}

void OpaquePass::Execute(RGExecuteContext& ctx) {
    RGColorAttachment color_attachment{};
    color_attachment.handle = color_;
    color_attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    color_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    color_attachment.clear_value.color = {{0.1f, 0.1f, 0.12f, 1.0f}};

    // Векторы движения чистятся в ноль: фон не двигался, и это же значение получает небо,
    // которое дописывает свою часть в том же таргете.
    RGColorAttachment motion_attachment{};
    motion_attachment.handle = motion_;
    motion_attachment.load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
    motion_attachment.store_op = VK_ATTACHMENT_STORE_OP_STORE;
    motion_attachment.clear_value.color = {{0.0f, 0.0f, 0.0f, 0.0f}};

    RGDepthStencilAttachment depth_attachment{};
    depth_attachment.handle = depth_;
    // With a live prepass it already cleared depth and wrote every visible surface, so loading
    // it is what lets the EQUAL test below discard hidden fragments before shading. Without
    // one (SSAO off, or its shader missing) this pass owns the depth buffer again — the
    // forward path keeps its old CLEAR + LESS behavior and pays no prepass.
    depth_attachment.depth_load_op = prepass_ ? VK_ATTACHMENT_LOAD_OP_LOAD : VK_ATTACHMENT_LOAD_OP_CLEAR;
    depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;
    depth_attachment.clear_value.depthStencil = {1.0f, 0};

    const VkRect2D render_area{{0, 0}, viewport_};
    // Two targets out of one pass only when a temporal upscaler reads the motion; otherwise
    // the second colour target is a full-resolution write nobody consumes.
    const RGColorAttachment color_attachments[] = {color_attachment, motion_attachment};
    ctx.BeginRendering(eastl::span<const RGColorAttachment>(color_attachments, temporal_ ? 2u : 1u), &depth_attachment,
                       render_area);

    SetViewportScissor(ctx.cmd_buffer, viewport_);
    RasterState raster{};
    raster.polygon_mode = wireframe_ ? VK_POLYGON_MODE_LINE : VK_POLYGON_MODE_FILL;
    raster.color_attachments = temporal_ ? 2 : 1;  // SceneColor (+ SceneMotion with a temporal upscaler)
    // EQUAL, not LESS: the prepass produced the exact SV_Position this draw produces, so a
    // fragment either has its depth written or was hidden behind one that does. Depth writes
    // are off, because the buffer already holds the final value the sky and TAA read. With no
    // live prepass this is the forward path again: clear, LESS, and write the depth back.
    raster.depth_test = true;
    raster.depth_write = !prepass_;
    raster.depth_compare = prepass_ ? VK_COMPARE_OP_EQUAL : VK_COMPARE_OP_LESS;
    ApplyRasterState(ctx.cmd_buffer, raster);

    {
        TRY_PROFILE_SCOPE("Opaque.Draws");
        RecordDraws(ctx, eastl::span<const MeshDrawCall>(opaque_queue_.data(), opaque_queue_.size()));
    }
    if (!terrain_queue_.empty()) {
        // Its own GPU segment: the pass keeps writing the same colour/depth targets, but the
        // timestamps close the opaque work before the terrain draws and open a new event, so
        // the profiler reports `Terrain` separately from `Opaque`.
        ctx.SplitGpuPass("Terrain");
        TRY_PROFILE_SCOPE("Terrain.Draws");
        RecordDraws(ctx, eastl::span<const MeshDrawCall>(terrain_queue_.data(), terrain_queue_.size()));
    }

    ctx.EndRendering();
}

void OpaquePass::RecordDraws(RGExecuteContext& ctx, eastl::span<const MeshDrawCall> draw_queue) {
    const auto* camera_cpu = ctx.cpu_bb->GetAs<CameraData>(RGTag_v<"Camera">);
    const auto* light_ubo = ctx.cpu_bb->GetAs<GlobalLight>(RGTag_v<"GlobalLightUBO">);
    const auto* motion = ctx.cpu_bb->GetAs<CameraMotion>(RGTag_v<"CameraMotion">);
    TRY_ASSERT(camera_cpu && light_ubo && motion, "Camera, LightUBO or CameraMotion missing in CPUBlackboard!");

    CameraGPU camera_gpu{.view = camera_cpu->view,
                         .proj = motion->jittered_proj,
                         .view_proj = motion->view_proj,
                         .prev_view_proj = motion->prev_view_proj};
    TransientAllocation camera_alloc = ctx.AllocateTransient(&camera_gpu, sizeof(CameraGPU), alignof(CameraGPU));

    TransientAllocation lights_alloc = ctx.AllocateTransient(
        point_lights_.data(), sizeof(PointLightGPU) * point_lights_.size(), alignof(PointLightGPU));
    TransientAllocation sky_alloc = ctx.AllocateTransient(&sky_, sizeof(sky_), alignof(SkySettings));

    FragmentDataGPU frag_data{.camera = camera_alloc.bda_address,
                              .lights = lights_alloc.bda_address,
                              .light_count = static_cast<uint32_t>(point_lights_.size()),
                              .ambient_color = light_ubo->ambient_color,
                              .view_pos = light_ubo->view_pos,
                              .sun = sun_,
                              .mip_bias = MipBias(viewport_, target_),
                              .sky = reinterpret_cast<SkySettings*>(sky_alloc.bda_address)};
    frag_data.screen_size = das::float2(static_cast<float>(viewport_.width), static_cast<float>(viewport_.height));
    // The cascades `CsmPass` fitted this frame. The block travels with the fragment data, so a
    // material that does not declare the shadow binding compiles without ever reading it.
    frag_data.shadow = shadows_;
    TransientAllocation frag_alloc =
        ctx.AllocateTransient(&frag_data, sizeof(FragmentDataGPU), alignof(FragmentDataGPU));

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
    // Палитра прошлого кадра едет рядом: у скелета без истории это его же текущая поза, и
    // тогда векторы движения нулевые, что для первого кадра и есть правда.
    TransientAllocation prev_palette_alloc = ctx.AllocateTransient(
        nullptr, sizeof(das::float4x4) * (total_joints > 0 ? total_joints : 1), alignof(das::float4x4));
    auto* mapped_prev_palette = reinterpret_cast<das::float4x4*>(prev_palette_alloc.mapped_ptr);
    size_t palette_cursor = 0;

    // TLAS текущего слота кадра: его передаёт push-дескриптор set 0, потому что структура
    // перестраивается каждый кадр и в наборе материала жить не может.
    VkAccelerationStructureKHR tlas = ray_tracing_ ? ray_tracing_->Tlas(frame_index_) : VK_NULL_HANDLE;

    Shader* current_shader = nullptr;
    const Material* current_material = nullptr;
    // Bindings of the shader's pass set (set 0): the acceleration structure, the resolved
    // ambient occlusion and the sun's cascades. All are null for shaders that do not declare
    // them.
    const ShaderReflectedBinding* current_as_binding = nullptr;
    const ShaderReflectedBinding* current_ao_binding = nullptr;
    const ShaderReflectedBinding* current_shadow_binding = nullptr;
    VkAccelerationStructureKHR bound_tlas = VK_NULL_HANDLE;
    const VkImageView ao_view = ctx.GetImageView(ao_);
    VkImageView bound_ao = VK_NULL_HANDLE;
    const VkImageView shadow_view = ctx.GetImageView(shadow_map_);
    VkImageView bound_shadow = VK_NULL_HANDLE;
    const VkImageView env_view = ctx.GetImageView(env_);
    VkImageView bound_env = VK_NULL_HANDLE;
    const ShaderReflectedBinding* current_env_binding = nullptr;

    // What the frame's opaque work comes down to: a draw per object, the triangles those draws
    // cover and the descriptor sets written on their way. Counted per frame, not per pass.
    int64_t draws = 0;
    int64_t triangles = 0;
    int64_t descriptors = 0;

    // One draw per run of objects that share a mesh and a material. The run's objects sit
    // contiguously in the frame's object table, `pc.objects` points at its first slot and the
    // vertex stage reads its object as `pc.objects[SV_InstanceID]`; so one `vkCmdDrawIndexed`
    // with `instanceCount = run length` draws the whole run.
    //
    // This is deliberately not the indirect form: one `vkCmdDrawIndexedIndirect` per batch was
    // here before and hung the GPU on an NVIDIA 3050 (driver 550.x), `NVRM: Xid 109, CTX SWITCH
    // TIMEOUT`, in both shapes tried (`drawCount = N, instanceCount = 1` and `drawCount = 1,
    // instanceCount = N`). The indirect buffer is gone and a plain instanced draw is what runs
    // now. The queue is sorted by material then mesh, so a run is contiguous.
    //
    // Grouping compares the real pointers, not `sorting_key`: the key carries 16-bit pointer
    // hashes, and a collision must not merge two different meshes into one instanced draw.
    auto drawable = [](const MeshDrawCall& cmd) {
        return cmd.mesh && cmd.mesh->position_buffer_addr && cmd.mesh->attribute_buffer_addr &&
               cmd.mesh->index_buffer && cmd.material && cmd.material->shader;
    };
    for (size_t i = 0; i < draw_queue.size();) {
        const MeshDrawCall& first = draw_queue[i];
        if (!drawable(first)) {
            ++i;
            continue;
        }

        size_t end = i + 1;
        while (end < draw_queue.size() && draw_queue[end].mesh == first.mesh &&
               draw_queue[end].material == first.material && drawable(draw_queue[end])) {
            ++end;
        }

        Shader& shader = *first.material->shader;
        const Material& material = *first.material;
        const Mesh& mesh = *first.mesh;

        // Привязка шейдера
        if (&shader != current_shader) {
            VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
            VkShaderEXT shaders[] = {shader.vertex_shader, shader.fragment_shader};
            vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

            current_shader = &shader;
            current_material = nullptr;
            current_as_binding = nullptr;
            current_ao_binding = shader.reflection.FindBinding("ao_map");
            current_shadow_binding = shader.reflection.FindBinding("shadow_map");
            current_env_binding = shader.reflection.FindBinding("env_map");
            bound_tlas = VK_NULL_HANDLE;
            bound_ao = VK_NULL_HANDLE;
            bound_shadow = VK_NULL_HANDLE;
            bound_env = VK_NULL_HANDLE;
            for (const ShaderReflectedBinding& binding : shader.reflection.bindings) {
                if (binding.kind == ShaderResourceKind::AccelerationStructure) {
                    current_as_binding = &binding;
                    break;
                }
            }
        }

        // A draw whose shader reads the acceleration structure cannot run without it: an
        // unbound push descriptor is a read of whatever the GPU finds at that address. The
        // whole run shares the shader, so there is nothing to gain by trying it per instance.
        if (current_as_binding && tlas == VK_NULL_HANDLE) {
            i = end;
            continue;
        }
        if (current_ao_binding && (ao_view == VK_NULL_HANDLE || ao_sampler_ == VK_NULL_HANDLE)) {
            i = end;
            continue;
        }
        // The shadow map is bound even when no cascade was fitted: the material's read sits
        // inside a branch validation cannot prove is dead, so the descriptor has to be valid.
        if (current_shadow_binding &&
            (shadow_view == VK_NULL_HANDLE || !CreateShadowSampler(ctx.device, shadow_sampler_))) {
            i = end;
            continue;
        }
        if (current_env_binding && (env_view == VK_NULL_HANDLE || !CreateEnvSampler(ctx.device, env_sampler_))) {
            i = end;
            continue;
        }

        // Привязка материала
        if (&material != current_material) {
            if (shader.reflection.HasMaterialBindings() && material.descriptor_set != VK_NULL_HANDLE) {
                vkCmdBindDescriptorSets(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                        static_cast<uint32_t>(BindingScope::Material), 1, &material.descriptor_set, 0,
                                        nullptr);
                ++descriptors;
            }
            current_material = &material;
        }

        // Записываем данные инстансов прямо в маппленный транзиентный буфер. Внутри группы
        // геометрия одна, поэтому `pointers` у всех одинаковые, а модельная матрица — своя.
        for (size_t k = i; k < end; ++k) {
            const MeshDrawCall& cmd = draw_queue[k];
            GPUObjectData& obj = mapped_objects[k];
            obj.model = cmd.model_matrix;
            obj.prev_model = cmd.prev_model_matrix;
            obj.normal_matrix = das::float4x4_transpose(das::float4x4_inverse(cmd.model_matrix));
            obj.pointers = {cmd.mesh->position_buffer_addr, cmd.mesh->attribute_buffer_addr,
                            (uint32_t) cmd.mesh->attribute_flags, cmd.mesh->attribute_stride};
            obj.palette = 0;
            obj.prev_palette = 0;
            obj.joint_count = 0;
            obj._pad = 0;
            if (cmd.joint_count > 0 && cmd.palette != nullptr) {
                das::float4x4* dst = mapped_palette + palette_cursor;
                memcpy(dst, cmd.palette, sizeof(das::float4x4) * cmd.joint_count);
                const das::float4x4* prev = cmd.prev_palette != nullptr ? cmd.prev_palette : cmd.palette;
                memcpy(mapped_prev_palette + palette_cursor, prev, sizeof(das::float4x4) * cmd.joint_count);
                obj.palette = palette_alloc.bda_address + palette_cursor * sizeof(das::float4x4);
                obj.prev_palette = prev_palette_alloc.bda_address + palette_cursor * sizeof(das::float4x4);
                obj.joint_count = cmd.joint_count;
                palette_cursor += cmd.joint_count;
            }
        }

        vkCmdBindIndexBuffer(ctx.cmd_buffer, mesh.index_buffer, 0, mesh.index_type);

        PushConstants pc{};
        pc.objects = objects_alloc.bda_address + (i * sizeof(GPUObjectData));
        pc.fragment = frag_alloc.bda_address;

        vkCmdPushConstants(ctx.cmd_buffer, shader.layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0,
                           sizeof(PushConstants), &pc);

        // The frame-wide descriptors are pushed only when the shader or the view changes:
        // they are the same for every draw of the shader, and a push per object was the bulk
        // of the `opaque.descriptors` counter.
        if (current_as_binding && bound_tlas != tlas) {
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
            bound_tlas = tlas;
            ++descriptors;
        }
        if (current_ao_binding && bound_ao != ao_view) {
            VkDescriptorImageInfo image_info{};
            image_info.sampler = ao_sampler_;
            image_info.imageView = ao_view;
            image_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

            VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstBinding = current_ao_binding->binding;
            write.descriptorCount = 1;
            write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
            write.pImageInfo = &image_info;

            vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                   current_ao_binding->set, 1, &write);
            bound_ao = ao_view;
            ++descriptors;
        }

        if (current_shadow_binding && bound_shadow != shadow_view) {
            VkDescriptorImageInfo image_info{};
            image_info.sampler = shadow_sampler_;
            image_info.imageView = shadow_view;
            image_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

            VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstBinding = current_shadow_binding->binding;
            write.descriptorCount = 1;
            write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
            write.pImageInfo = &image_info;

            vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                   current_shadow_binding->set, 1, &write);
            bound_shadow = shadow_view;
            ++descriptors;
        }
        if (current_env_binding && bound_env != env_view) {
            VkDescriptorImageInfo image_info{};
            image_info.sampler = env_sampler_;
            image_info.imageView = env_view;
            image_info.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

            VkWriteDescriptorSet write{VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET};
            write.dstBinding = current_env_binding->binding;
            write.descriptorCount = 1;
            write.descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
            write.pImageInfo = &image_info;

            vkCmdPushDescriptorSet(ctx.cmd_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, shader.layout,
                                   current_env_binding->set, 1, &write);
            bound_env = env_view;
            ++descriptors;
        }

        const uint32_t instances = static_cast<uint32_t>(end - i);
        vkCmdDrawIndexed(ctx.cmd_buffer, mesh.num_indices, instances, 0, 0, 0);
        ++draws;
        triangles += static_cast<int64_t>(mesh.num_indices / 3) * instances;
        i = end;
    }

    TRY_PROFILE_COUNTER("opaque.draws", draws);
    TRY_PROFILE_COUNTER("opaque.triangles", triangles);
    TRY_PROFILE_COUNTER("opaque.descriptors", descriptors);
}

}  // namespace tryengine::graphics