#include "engine/graphics/CsmPass.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <daScript/simulate/aot_builtin_matrix.h>

#include "engine/core/Engine.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/Profiler.hpp"
#include "engine/graphics/LightPass.hpp"
#include "engine/graphics/MeshDrawCall.hpp"
#include "engine/graphics/OpaqueData.hpp"
#include "engine/graphics/RasterState.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace {

//! Blend of the logarithmic and the uniform split scheme (the "practical split" of Zhang et
//! al.). All-logarithmic is uniform in screen space but spends the first metre on a cascade of
//! its own; all-uniform wastes the far ones. 0.75 is the value the scheme is usually quoted
//! with, and it reads right on a scene a few tens of metres across.
constexpr float kSplitLambda = 0.75f;

//! Camera near below this is a broken projection, not a small one. It also keeps the
//! logarithmic split from collapsing onto zero.
constexpr float kMinNear = 0.05f;

//! Longest shadow reach, in meters: also the upper clamp of the authored distance.
constexpr float kMaxDistance = 500.0f;

//! Default reach when no `RenderSettings` is registered (a test harness, not an app).
constexpr float kDefaultDistance = 80.0f;

struct V3 {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
};

V3 ToV3(const das::float4& v) {
    return {v.x, v.y, v.z};
}

V3 Add(V3 a, V3 b) {
    return {a.x + b.x, a.y + b.y, a.z + b.z};
}

V3 Sub(V3 a, V3 b) {
    return {a.x - b.x, a.y - b.y, a.z - b.z};
}

V3 Scale(V3 v, float s) {
    return {v.x * s, v.y * s, v.z * s};
}

float Dot(V3 a, V3 b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

V3 Cross(V3 a, V3 b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}

V3 Normalize(V3 v) {
    const float len = std::sqrt(Dot(v, v));
    return len > 1e-8f ? Scale(v, 1.0f / len) : V3{0.0f, 0.0f, 0.0f};
}

V3 Negate(V3 v) {
    return {-v.x, -v.y, -v.z};
}

das::float4x4 Identity() {
    das::float4x4 m{};
    m.m[0] = das::float4(1.0f, 0.0f, 0.0f, 0.0f);
    m.m[1] = das::float4(0.0f, 1.0f, 0.0f, 0.0f);
    m.m[2] = das::float4(0.0f, 0.0f, 1.0f, 0.0f);
    m.m[3] = das::float4(0.0f, 0.0f, 0.0f, 1.0f);
    return m;
}

//! One cascade as the pass uses it: how to draw into the slice, and what the shader needs to
//! compare against it.
struct CascadeFit {
    das::float4x4 view;
    das::float4x4 proj;
    das::float4x4 view_proj;
    //! x = world size of one texel, y = world depth the 0..1 range covers, z = near split,
    //! w = far split (both in meters from the camera). Mirrors `ShadowCascade.params`.
    das::float4 params;
};

//! Near plane of a right-handed 0..1 perspective projection, recovered from the matrix.
//! `m22 = f / (n - f)` and `m32 = n * f / (n - f)`, so their ratio is the near distance. The
//! far plane is not read: the shadow reach is authored, not the camera's.
float ExtractedNear(const das::float4x4& proj) {
    const float m22 = proj.m[2].z;
    const float m32 = proj.m[3].z;
    if (std::abs(m22) < 1e-8f)
        return 0.1f;
    const float near_plane = std::abs(m32 / m22);
    return near_plane > kMinNear ? near_plane : kMinNear;
}

//! Distance of the i-th split from the camera, in meters.
float SplitAt(uint32_t index, uint32_t count, float near_plane, float far_plane) {
    const float t = static_cast<float>(index) / static_cast<float>(count);
    const float logarithmic = near_plane * std::pow(far_plane / near_plane, t);
    const float uniform = near_plane + (far_plane - near_plane) * t;
    return kSplitLambda * logarithmic + (1.0f - kSplitLambda) * uniform;
}

//! Fits one orthographic light camera around the frustum slice between `near_distance` and
//! `far_distance`.
//!
//! The box is the tight bound of the slice corners in the light's basis, not a sphere around
//! them: with a wide field of view a sphere is several times wider than the slice, and the far
//! cascade then wastes its texels on air. The box is rounded up to whole texels and its centre
//! snapped to the texel grid, which is what keeps the map from shimmering as the camera moves.
bool FitCascade(const CameraData& camera, V3 to_light, float near_distance, float far_distance, uint32_t map_size,
                CascadeFit& out) {
    if (!(far_distance > near_distance) || map_size == 0)
        return false;

    const float tan_y = std::abs(camera.proj.m[1].y) > 1e-8f ? 1.0f / std::abs(camera.proj.m[1].y) : 0.0f;
    const float tan_x = std::abs(camera.proj.m[0].x) > 1e-8f ? 1.0f / std::abs(camera.proj.m[0].x) : 0.0f;
    if (tan_x <= 0.0f || tan_y <= 0.0f)
        return false;

    // A row-vector view matrix keeps its basis vectors in the COLUMNS (`look_at_rh` writes
    // `m[0] = (xaxis.x, yaxis.x, zaxis.x, 0)`), and the eye in the last row. Reading a row as
    // an axis gives three mixed vectors instead of the camera frame, and the cascades are then
    // fitted around a region the camera never looks at.
    const V3 right{camera.view.m[0].x, camera.view.m[1].x, camera.view.m[2].x};
    const V3 up{camera.view.m[0].y, camera.view.m[1].y, camera.view.m[2].y};
    const V3 back{camera.view.m[0].z, camera.view.m[1].z, camera.view.m[2].z};
    const V3 eye{camera.view.m[3].x, camera.view.m[3].y, camera.view.m[3].z};
    const V3 forward = Negate(back);

    V3 corners[8];
    uint32_t corner_count = 0;
    for (int32_t far_side = 0; far_side < 2; ++far_side) {
        const float d = far_side == 0 ? near_distance : far_distance;
        for (int32_t sx = -1; sx <= 1; sx += 2) {
            for (int32_t sy = -1; sy <= 1; sy += 2) {
                corners[corner_count++] =
                    Add(Add(Add(eye, Scale(forward, d)), Scale(right, static_cast<float>(sx) * tan_x * d)),
                        Scale(up, static_cast<float>(sy) * tan_y * d));
            }
        }
    }

    // An orthonormal basis around the light: `to_light` is the view's depth axis (points from
    // the scene toward the sun, so depth grows away from it).
    const V3 up_hint = std::abs(to_light.z) > 0.99f ? V3{0.0f, 1.0f, 0.0f} : V3{0.0f, 0.0f, 1.0f};
    const V3 light_right = Normalize(Cross(up_hint, to_light));
    const V3 light_up = Cross(to_light, light_right);
    if (Dot(light_right, light_right) < 0.5f || Dot(light_up, light_up) < 0.5f)
        return false;

    // Tight box of the eight corners in the light's basis. The classic fit puts a *sphere*
    // around them instead: that keeps the box the same size while the camera turns, but at a
    // 60-degree field of view the sphere is several times wider than the slice itself, and the
    // far cascade then spends its 2048 texels on empty air. A tight box loses some stability
    // in exchange for resolution, and the texel snapping below is what buys the stability back.
    float min_x = 1e30f;
    float max_x = -1e30f;
    float min_y = 1e30f;
    float max_y = -1e30f;
    float min_z = 1e30f;
    float max_z = -1e30f;
    for (const V3& corner : corners) {
        const float x = Dot(corner, light_right);
        const float y = Dot(corner, light_up);
        const float z = Dot(corner, to_light);
        min_x = std::min(min_x, x);
        max_x = std::max(max_x, x);
        min_y = std::min(min_y, y);
        max_y = std::max(max_y, y);
        min_z = std::min(min_z, z);
        max_z = std::max(max_z, z);
    }

    // One texel size on both axes: a square texel keeps the nine-tap filter isotropic. The
    // extent is rounded up to whole texels so the edge of the box lands on the grid.
    float half = std::max(max_x - min_x, max_y - min_y) * 0.5f;
    if (half < 1e-3f)
        return false;
    float texel = 2.0f * half / static_cast<float>(map_size);
    half = std::ceil(half / texel) * texel;
    texel = 2.0f * half / static_cast<float>(map_size);

    // Snapped to the texel grid, so a camera that slides moves the box by whole texels only.
    const float center_x = std::floor(((min_x + max_x) * 0.5f) / texel) * texel;
    const float center_y = std::floor(((min_y + max_y) * 0.5f) / texel) * texel;

    // The depth range is padded on both sides, and the padding scales with the box: a caster
    // between the sun and the slice belongs in the map even when it is outside the frustum, and
    // a *receiver* has to be inside the range too, or it samples the clear value and is lit. A
    // surface crossing the box drifts by up to `2 * half / dot(to_light, normal)` along the
    // light, so a low sun needs several box widths: with 30 m of padding the ground left the
    // range as soon as the camera turned and the shadows vanished with it. Six box widths cover
    // any sun above ~18 degrees; 32-bit float depth makes the range itself free.
    const float depth_padding = half * 6.0f + 30.0f;
    const float near_depth = max_z + depth_padding;
    const float far_depth = min_z - depth_padding;
    const float depth_range = near_depth - far_depth;

    // The light camera sits on the near plane, centred on the box: every view-space coordinate
    // is then already relative to the box, and the projection is a plain scale.
    const V3 light_eye = Add(Add(Scale(light_right, center_x), Scale(light_up, center_y)), Scale(to_light, near_depth));

    // Row-vector convention, the one `look_at_rh` writes and every shader reads: the basis
    // vectors are the COLUMNS and the translation is the last row. A transposed view still
    // rasterizes into a plausible-looking box, but its depth loses the eye translation and
    // every fragment then compares against the wrong distance.
    out.view.m[0] = das::float4(light_right.x, light_up.x, to_light.x, 0.0f);
    out.view.m[1] = das::float4(light_right.y, light_up.y, to_light.y, 0.0f);
    out.view.m[2] = das::float4(light_right.z, light_up.z, to_light.z, 0.0f);
    out.view.m[3] =
        das::float4(-Dot(light_right, light_eye), -Dot(light_up, light_eye), -Dot(to_light, light_eye), 1.0f);

    // View-space z is 0 on the near plane and `-depth_range` on the far one, so the depth in
    // 0..1 runs from "as close to the sun as the box goes" to its far side and `LESS` keeps the
    // nearest caster. The z scale is negative for the same reason it is in
    // `perspective_rh_0_to_1`: a right-handed view space looks down -z.
    out.proj.m[0] = das::float4(1.0f / half, 0.0f, 0.0f, 0.0f);
    out.proj.m[1] = das::float4(0.0f, 1.0f / half, 0.0f, 0.0f);
    out.proj.m[2] = das::float4(0.0f, 0.0f, -1.0f / depth_range, 0.0f);
    out.proj.m[3] = das::float4(0.0f, 0.0f, 0.0f, 1.0f);

    // `float4x4_mul(a, b)` composes so that the row-vector point is multiplied by `b` first
    // and `a` second, which is the opposite of the textbook order: the view goes second here,
    // because a fragment is transformed into light view space and only then projected.
    out.view_proj = das::float4x4_mul(out.proj, out.view);
    out.params = das::float4(texel, depth_range, near_distance, far_distance);
    return true;
}

}  // namespace

void CsmPass::Collect(CollectContext& ctx) {
    cascade_count_ = 0;
    shadows_ = ShadowDataGPU{};
    LoadShader(ctx.engine);

    const auto* settings = ctx.engine.TryGet<RenderSettings>();
    const auto* camera = ctx.cpu_bb.GetAs<CameraData>(RGTag_v<"Camera">);
    const DirectionalLightGPU sun = CollectDirectionalLight(ctx.engine);

    const bool wanted = settings == nullptr || settings->csm;
    const uint32_t requested =
        settings != nullptr ? std::clamp(settings->csm_cascades, 1u, kMaxShadowCascades) : kMaxShadowCascades;
    const float distance =
        settings != nullptr ? std::clamp(settings->csm_distance, 1.0f, kMaxDistance) : kDefaultDistance;
    // `cast_shadows` is the scene's own authoring switch, and it is also what the benchmark
    // turns off to compare lighting without shadows. Both shadow paths honour it.
    const bool sun_casts = sun.direction.w > 0.5f && sun.cast_shadows > 0.5f;

    // Every path that cannot draw publishes the empty block: the material then takes the
    // ray-query branch (or no shadow at all), never a map that was not fitted this frame.
    if (!wanted || !sun_casts || shader_.Get() == nullptr || camera == nullptr || camera->proj.m[0].x == 0.0f) {
        ctx.cpu_bb.Put(RGTag_v<"ShadowData">, shadows_);
        return;
    }

    const V3 to_light = Normalize(ToV3(sun.direction));
    if (Dot(to_light, to_light) < 0.5f) {
        ctx.cpu_bb.Put(RGTag_v<"ShadowData">, shadows_);
        return;
    }

    const float near_plane = ExtractedNear(camera->proj);
    const float far_plane = std::max(distance, near_plane * 4.0f);
    shadows_.map_width = kMapSize;
    shadows_.map_height = kMapSize;

    uint32_t fitted = 0;
    for (uint32_t i = 0; i < requested; ++i) {
        const float d0 = i == 0 ? near_plane : SplitAt(i, requested, near_plane, far_plane);
        const float d1 = SplitAt(i + 1, requested, near_plane, far_plane);
        CascadeFit fit{};
        if (!FitCascade(*camera, to_light, d0, d1, kMapSize, fit))
            continue;
        shadows_.cascades[fitted].view_proj = fit.view_proj;
        shadows_.cascades[fitted].params = fit.params;
        ++fitted;
    }

    shadows_.count = fitted;
    cascade_count_ = fitted;
    // The opaque pass copies this in its own Collect, which runs after this one: the graph
    // collects every node before it executes any, in registration order.
    ctx.cpu_bb.Put(RGTag_v<"ShadowData">, shadows_);
}

void CsmPass::Setup(RenderGraphBuilder& builder) {
    // Depth only: one array layer per cascade, read by the material as a texture array. The
    // descriptor is fixed, including the layer count, so the feature flag never rebuilds the
    // graph.
    RGTextureDesc desc{.width = kMapSize,
                       .height = kMapSize,
                       .layers = kMaxShadowCascades,
                       .mips = 1,
                       .format = VK_FORMAT_D32_SFLOAT,
                       .usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                       .aspect_mask = VK_IMAGE_ASPECT_DEPTH_BIT,
                       .debug_name = "CsmShadows"};
    shadow_ = builder.Write(builder.CreateTexture("CsmShadows", desc), RGUsageHint::DepthStencilAttachment);
    builder.Export(RGTag_v<"CsmShadows">, shadow_);
}

void CsmPass::Execute(RGExecuteContext& ctx) {
    Shader* shader = shader_.Get();
    const auto* request = ctx.cpu_bb->GetAs<TlasBuildRequest>(RGTag_v<"TlasBuild">);
    const bool has_work = cascade_count_ > 0 && shader != nullptr && request != nullptr && !request->draws.empty();

    // Nothing to draw is nothing to clear either: the texture keeps the last frame's content
    // and `count == 0` is what keeps the material from sampling it. A clear of four 2048x2048
    // depth slices is 64 MB of traffic, which is exactly what the disabled path must not pay.
    if (!has_work) {
        TRY_PROFILE_COUNTER("csm.cascades", 0);
        return;
    }

    const auto& draws = request->draws;
    const VkRect2D render_area{{0, 0}, {kMapSize, kMapSize}};

    // The object table and the skin palettes do not depend on the cascade: the model matrices
    // are the same for every slice, so they are filled once and the cascades differ only in
    // the camera block their push constants point at.
    TransientAllocation objects_alloc =
        ctx.AllocateTransient(nullptr, sizeof(GPUObjectData) * draws.size(), alignof(GPUObjectData));
    auto* mapped_objects = reinterpret_cast<GPUObjectData*>(objects_alloc.mapped_ptr);

    size_t total_joints = 0;
    for (const MeshDrawCall& queued : draws)
        total_joints += queued.joint_count;
    TransientAllocation palette_alloc = ctx.AllocateTransient(
        nullptr, sizeof(das::float4x4) * (total_joints > 0 ? total_joints : 1), alignof(das::float4x4));
    auto* mapped_palette = reinterpret_cast<das::float4x4*>(palette_alloc.mapped_ptr);
    size_t palette_cursor = 0;

    TransientAllocation camera_alloc =
        ctx.AllocateTransient(nullptr, sizeof(CameraGPU) * cascade_count_, alignof(CameraGPU));
    auto* mapped_cameras = reinterpret_cast<CameraGPU*>(camera_alloc.mapped_ptr);
    TransientAllocation frag_alloc =
        ctx.AllocateTransient(nullptr, sizeof(FragmentDataGPU) * cascade_count_, alignof(FragmentDataGPU));
    auto* mapped_frags = reinterpret_cast<FragmentDataGPU*>(frag_alloc.mapped_ptr);

    for (uint32_t cascade = 0; cascade < cascade_count_; ++cascade) {
        CameraGPU& camera_gpu = mapped_cameras[cascade];
        // Identity view plus the composed light transform as the projection: the vertex stage
        // then computes exactly `mul(worldPos, viewProj)`, the same expression the material
        // compares against, so the map and the sample cannot disagree about where a point is.
        camera_gpu.view = Identity();
        camera_gpu.proj = shadows_.cascades[cascade].view_proj;
        camera_gpu.view_proj = shadows_.cascades[cascade].view_proj;
        // No history: the shadow pass reads no motion vectors, and the vertex path writes
        // them from the same matrix so a missing previous pose cannot leak into anything.
        camera_gpu.prev_view_proj = camera_gpu.view_proj;

        FragmentDataGPU& frag_data = mapped_frags[cascade];
        frag_data = FragmentDataGPU{};
        frag_data.camera = camera_alloc.bda_address + cascade * sizeof(CameraGPU);
        frag_data.lights = 0;
        frag_data.light_count = 0;
        frag_data.mip_bias = 0.0f;
        frag_data.screen_size = das::float2(static_cast<float>(kMapSize), static_cast<float>(kMapSize));
    }

    VkShaderStageFlagBits stages[] = {VK_SHADER_STAGE_VERTEX_BIT, VK_SHADER_STAGE_FRAGMENT_BIT};
    VkShaderEXT shaders[] = {shader->vertex_shader, shader->fragment_shader};

    SetViewportScissor(ctx.cmd_buffer, {kMapSize, kMapSize});
    RasterState raster{};
    // No culling: a plane or an open mesh has to block the sun from the side it is seen from,
    // and the normal offset in the shader is what keeps a closed box from shading itself.
    raster.cull_mode = VK_CULL_MODE_NONE;
    raster.depth_test = true;
    raster.depth_write = true;
    raster.depth_compare = VK_COMPARE_OP_LESS;
    raster.color_attachments = 0;
    ApplyRasterState(ctx.cmd_buffer, raster);

    vkCmdBindShadersEXT(ctx.cmd_buffer, 2, stages, shaders);

    // Same grouping as `Opaque` and `DepthPrepass`: one instanced draw per contiguous
    // mesh+material run, and the object slot of the run is `pc.objects[SV_InstanceID]`.
    auto drawable = [](const MeshDrawCall& cmd) {
        return cmd.mesh && cmd.mesh->position_buffer_addr && cmd.mesh->attribute_buffer_addr &&
               cmd.mesh->index_buffer && cmd.material && cmd.material->shader;
    };

    // First pass over the queue: fill the object table and the palettes, and record the runs.
    struct Run {
        size_t begin = 0;
        size_t end = 0;
    };

    eastl::vector<Run> runs;
    runs.reserve(draws.size());
    for (size_t i = 0; i < draws.size();) {
        const MeshDrawCall& first = draws[i];
        if (!drawable(first)) {
            ++i;
            continue;
        }
        size_t end = i + 1;
        while (end < draws.size() && draws[end].mesh == first.mesh && draws[end].material == first.material &&
               drawable(draws[end])) {
            ++end;
        }
        runs.push_back(Run{i, end});
        i = end;
    }

    for (const Run& run : runs) {
        for (size_t k = run.begin; k < run.end; ++k) {
            const MeshDrawCall& cmd = draws[k];
            GPUObjectData& obj = mapped_objects[k];
            obj.model = cmd.model_matrix;
            obj.prev_model = cmd.model_matrix;
            obj.normal_matrix = das::float4x4_transpose(das::float4x4_inverse(cmd.model_matrix));
            obj.pointers = {cmd.mesh->position_buffer_addr, cmd.mesh->attribute_buffer_addr,
                            static_cast<uint32_t>(cmd.mesh->attribute_flags), cmd.mesh->attribute_stride};
            obj.palette = 0;
            obj.prev_palette = 0;
            obj.joint_count = 0;
            obj._pad = 0;
            if (cmd.joint_count > 0 && cmd.palette != nullptr) {
                das::float4x4* dst = mapped_palette + palette_cursor;
                memcpy(dst, cmd.palette, sizeof(das::float4x4) * cmd.joint_count);
                const VkDeviceAddress base = palette_alloc.bda_address + palette_cursor * sizeof(das::float4x4);
                obj.palette = base;
                obj.prev_palette = base;
                obj.joint_count = cmd.joint_count;
                palette_cursor += cmd.joint_count;
            }
        }
    }

    int64_t drawn = 0;
    for (uint32_t cascade = 0; cascade < cascade_count_; ++cascade) {
        const VkImageView layer_view = ctx.GetLayerImageView(shadow_, cascade);
        if (layer_view == VK_NULL_HANDLE)
            continue;

        RGDepthStencilAttachment depth_attachment{};
        depth_attachment.handle = shadow_;
        depth_attachment.view = layer_view;
        depth_attachment.depth_load_op = VK_ATTACHMENT_LOAD_OP_CLEAR;
        depth_attachment.depth_store_op = VK_ATTACHMENT_STORE_OP_STORE;
        // 1.0 is the far plane of the cascade: every texel starts fully lit and the geometry
        // written into it is what can shadow.
        depth_attachment.clear_value.depthStencil = {1.0f, 0};

        ctx.BeginRendering({}, &depth_attachment, render_area);

        const VkDeviceAddress fragment = frag_alloc.bda_address + cascade * sizeof(FragmentDataGPU);
        for (const Run& run : runs) {
            const MeshDrawCall& first = draws[run.begin];
            vkCmdBindIndexBuffer(ctx.cmd_buffer, first.mesh->index_buffer, 0, first.mesh->index_type);

            PushConstants pc{};
            pc.objects = objects_alloc.bda_address + run.begin * sizeof(GPUObjectData);
            pc.fragment = fragment;
            vkCmdPushConstants(ctx.cmd_buffer, shader->layout,
                               VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0, sizeof(PushConstants),
                               &pc);

            vkCmdDrawIndexed(ctx.cmd_buffer, first.mesh->num_indices, static_cast<uint32_t>(run.end - run.begin), 0, 0,
                             0);
            ++drawn;
        }

        ctx.EndRendering();
    }

    TRY_PROFILE_COUNTER("csm.cascades", static_cast<int64_t>(cascade_count_));
    TRY_PROFILE_COUNTER("csm.draws", drawn);
}

bool CsmPass::LoadShader(core::Engine& engine) {
    if (shader_.GetControlBlock() != nullptr)
        return true;
    if (load_requested_)
        return false;
    load_requested_ = true;

    auto& resources = engine.Get<resources::ResourceManager>();
    auto shader = resources.Get<Shader>(kShaderGuid);
    if (!shader.has_value()) {
        LogError(LogCategory::Graphics, "CsmPass: shader {} is not registered", kShaderGuid);
        return false;
    }
    shader_ = eastl::move(*shader);
    return true;
}

}  // namespace tryengine::graphics
