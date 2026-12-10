#include "editor/import/GltfImporter.hpp"

#include <cmath>
#include <cstring>
#include <daScript/daScript.h>
#include <daScript/simulate/aot_builtin_matrix.h>

#include "editor/import/GltfUpAxis.hpp"
#include "editor/import/MeshProcessor.hpp"
#include "editor/import/TextureImporter.hpp"
#include "editor/import/TextureProcessor.hpp"
#include "editor/meta/ModelAssetMap.hpp"
#include "engine/core/FormatUtils.h"
#include "engine/core/Random.hpp"
#include "engine/graphics/MaterialConfig.hpp"
#include "engine/graphics/PackedColor.hpp"
#include "engine/resources/AssetTypes.hpp"
#include "engine/resources/ConfigFormat.hpp"
#include "engine/resources/Content.hpp"
#include "engine/resources/Json.hpp"
#include "engine/resources/TextureTypes.hpp"
#include "engine/resources/binary/AnimBinary.hpp"
#include "engine/resources/binary/TextureBinary.hpp"
#include "tiny_gltf_v3.h"

namespace tryeditor {
namespace {

using tryengine::resources::ConfigField;
using tryengine::resources::ConfigFloat4;

ConfigField MakeFloatField(const char* name, float value) {
    ConfigField field;
    field.name = name;
    field.type_name = "f32";
    field.value = value;
    return field;
}

//! glTF stores base-colour factors in linear space; a material keeps colours sRGB-encoded so
//! the picker and the shader agree, and the shader decodes them back to linear.
ConfigField MakeColorField(const char* name, const float* rgba) {
    ConfigField field;
    field.name = name;
    field.type_name = "u8x4";
    field.value = tryengine::graphics::PackColorSrgb(rgba[0], rgba[1], rgba[2], rgba[3]);
    return field;
}

ConfigField MakeU64Field(const char* name, uint64_t value) {
    ConfigField field;
    field.name = name;
    field.type_name = "u64";
    field.value = value;
    return field;
}

int FindAttribute(const tg3_primitive& prim, const char* name) {
    for (uint32_t i = 0; i < prim.attributes_count; ++i) {
        if (prim.attributes[i].key.len > 0 &&
            strncmp(prim.attributes[i].key.data, name, prim.attributes[i].key.len) == 0) {
            return prim.attributes[i].value;
        }
    }
    return -1;
}

const uint8_t* GetAccessorData(const tg3_model* m, int accessor_index, uint32_t& out_stride, uint32_t& out_count) {
    if (accessor_index < 0)
        return nullptr;
    const tg3_accessor& acc = m->accessors[accessor_index];
    if (acc.buffer_view < 0)
        return nullptr;

    const tg3_buffer_view& bv = m->buffer_views[acc.buffer_view];
    const tg3_buffer& buf = m->buffers[bv.buffer];

    out_stride = tg3_accessor_byte_stride(&acc, &bv);
    out_count = acc.count;

    return buf.data.data + bv.byte_offset + acc.byte_offset;
}

// Имя суб-ассета текстуры. Должно совпадать с `ProcessTextures` до байта: материал
// адресует текстуру через `CombineID(main_uuid, имя)`, и расхождение в имени даёт
// материал, который ссылается на несуществующий guid и молча рисуется белым.
eastl::string TextureSubName(const tg3_model* m, int texture_index) {
    const tg3_texture& gltf_tex = m->textures[texture_index];
    if (gltf_tex.name.len > 0)
        return eastl::string(gltf_tex.name.data, gltf_tex.name.len);
    if (gltf_tex.source >= 0 && gltf_tex.source < static_cast<int32_t>(m->images_count)) {
        const tg3_image& gltf_img = m->images[gltf_tex.source];
        if (gltf_img.name.len > 0)
            return eastl::string(gltf_img.name.data, gltf_img.name.len);
    }
    return tryengine::fmt::format("Texture_{}", static_cast<uint32_t>(texture_index));
}

// Поле `textures` материала: guid суб-ассета текстуры по индексу `tg3_texture`.
bool AddTextureBinding(const tg3_model* m, uint64_t main_uuid, int texture_index, const char* field,
                       tryengine::graphics::MaterialConfig& mat_data) {
    if (texture_index < 0 || texture_index >= static_cast<int32_t>(m->textures_count))
        return false;
    if (m->textures[texture_index].source < 0)
        return false;

    const uint64_t tex_guid = tryengine::core::random::CombineID(main_uuid, TextureSubName(m, texture_index));
    mat_data.textures.fields.push_back(MakeU64Field(field, tex_guid));
    return true;
}

eastl::vector<uint64_t> ProcessMaterials(ImportResult& result, const tg3_model* m, uint64_t main_uuid,
                                         ModelAssetMap& asset_map) {
    eastl::vector<uint64_t> material_guids;
    material_guids.reserve(m->materials_count);

    for (uint32_t i = 0; i < m->materials_count; ++i) {
        const tg3_material& gltf_mat = m->materials[i];

        eastl::string mat_name = gltf_mat.name.len > 0 ? eastl::string(gltf_mat.name.data, gltf_mat.name.len)
                                                       : tryengine::fmt::format("Material_{}", i);

        uint64_t mat_sub_id = tryengine::core::random::CombineID(main_uuid, mat_name);
        material_guids.push_back(mat_sub_id);

        // Материал — тот же ConfigFormat, что и материал из data/: один формат на всю
        // цепочку (импорт → C++-загрузчик → редактор). Поля Standard.slang:
        // albedo_color, roughness, metallic (UBO) и albedo_map (сэмплер).
        tryengine::graphics::MaterialConfig mat_data;
        mat_data.name = mat_name;
        mat_data.shader = tryengine::resources::assets::DEFAULT_PBR_SHADER;

        const auto& pbr = gltf_mat.pbr_metallic_roughness;

        const float base_color[4] = {
            static_cast<float>(pbr.base_color_factor[0]), static_cast<float>(pbr.base_color_factor[1]),
            static_cast<float>(pbr.base_color_factor[2]), static_cast<float>(pbr.base_color_factor[3])};
        mat_data.params.fields.push_back(MakeColorField("albedo_color", base_color));
        mat_data.params.fields.push_back(MakeFloatField("roughness", static_cast<float>(pbr.roughness_factor)));
        mat_data.params.fields.push_back(MakeFloatField("metallic", static_cast<float>(pbr.metallic_factor)));

        // glTF задаёт металличность/шероховатость факторами ИЛИ текстурой: когда факторы
        // не записаны, спецификация даёт 1.0/1.0, а настоящие значения лежат в текстуре
        // (G — roughness, B — metallic). Без неё материал с дефолтными факторами
        // превращается в полностью шершавый металл и получает ровно ноль диффузного света.
        AddTextureBinding(m, main_uuid, pbr.base_color_texture.index, "albedo_map", mat_data);
        AddTextureBinding(m, main_uuid, pbr.metallic_roughness_texture.index, "metallic_roughness_map", mat_data);

        const eastl::string serialized_mat = tryengine::graphics::WriteMaterialConfig(mat_data);

        ProducedArtifact mat_artifact;
        mat_artifact.sub_guid = mat_sub_id;
        mat_artifact.target = ArtifactTarget::Runtime;
        mat_artifact.extension = ".mat";
        mat_artifact.bytes.assign(serialized_mat.begin(), serialized_mat.end());

        result.artifacts.push_back(std::move(mat_artifact));
        asset_map.sub_assets.push_back({mat_sub_id, tryengine::fmt::format("{}", mat_sub_id)});
    }

    return material_guids;
}

void ProcessTextures(ImportResult& result, const tg3_model* m, uint64_t main_uuid, ModelAssetMap& asset_map) {
    if (!m)
        return;

    for (uint32_t i = 0; i < m->textures_count; ++i) {
        const tg3_texture& gltf_tex = m->textures[i];

        tryengine::resources::VkFilter min_filter = tryengine::resources::VkFilter::VK_FILTER_LINEAR;
        tryengine::resources::VkFilter mag_filter = tryengine::resources::VkFilter::VK_FILTER_LINEAR;
        tryengine::resources::VkSamplerMipmapMode mipmap_mode =
            tryengine::resources::VkSamplerMipmapMode::VK_SAMPLER_MIPMAP_MODE_LINEAR;

        tryengine::resources::VkSamplerAddressMode wrap_u =
            tryengine::resources::VkSamplerAddressMode::VK_SAMPLER_ADDRESS_MODE_REPEAT;
        tryengine::resources::VkSamplerAddressMode wrap_v =
            tryengine::resources::VkSamplerAddressMode::VK_SAMPLER_ADDRESS_MODE_REPEAT;
        // В glTF 2.0 нет wrap_w, используем безопасный дефолт REPEAT
        tryengine::resources::VkSamplerAddressMode wrap_w =
            tryengine::resources::VkSamplerAddressMode::VK_SAMPLER_ADDRESS_MODE_REPEAT;

        if (gltf_tex.sampler >= 0 && gltf_tex.sampler < static_cast<int32_t>(m->samplers_count)) {
            const tg3_sampler& sampler = m->samplers[gltf_tex.sampler];

            if (sampler.min_filter != -1) {
                min_filter = MapGltfMinFilter(sampler.min_filter);
                mipmap_mode = MapGltfMipmapMode(sampler.min_filter);
            }
            if (sampler.mag_filter != -1)
                mag_filter = MapGltfMagFilter(sampler.mag_filter);
            wrap_u = MapGltfWrap(sampler.wrap_s);
            wrap_v = MapGltfWrap(sampler.wrap_t);
        }

        if (gltf_tex.source < 0 || gltf_tex.source >= static_cast<int32_t>(m->images_count))
            continue;

        const tg3_image& gltf_img = m->images[gltf_tex.source];

        eastl::string base_name = gltf_tex.name.len > 0
                                      ? eastl::string(gltf_tex.name.data, gltf_tex.name.len)
                                      : (gltf_img.name.len > 0 ? eastl::string(gltf_img.name.data, gltf_img.name.len)
                                                               : tryengine::fmt::format("Texture_{}", i));

        const uint8_t* raw_bytes = nullptr;
        size_t byte_count = 0;

        if (gltf_img.buffer_view >= 0 && gltf_img.buffer_view < static_cast<int32_t>(m->buffer_views_count)) {
            const tg3_buffer_view& bv = m->buffer_views[gltf_img.buffer_view];
            if (bv.buffer >= 0 && bv.buffer < static_cast<int32_t>(m->buffers_count)) {
                raw_bytes = m->buffers[bv.buffer].data.data + bv.byte_offset;
                byte_count = bv.byte_length;
            }
        } else if (gltf_img.image.data && gltf_img.image.count > 0) {
            raw_bytes = gltf_img.image.data;
            byte_count = gltf_img.image.count;
        }

        if (!raw_bytes || byte_count == 0)
            continue;

        bool is_srgb = false;
        for (uint32_t mat_idx = 0; mat_idx < m->materials_count; ++mat_idx) {
            const tg3_material& mat = m->materials[mat_idx];

            if (mat.pbr_metallic_roughness.base_color_texture.index == static_cast<int32_t>(i) ||
                mat.emissive_texture.index == static_cast<int32_t>(i)) {
                is_srgb = true;
                break;
            }
        }

        tryengine::resources::VkCompareOp compare_op = tryengine::resources::VkCompareOp::VK_COMPARE_OP_ALWAYS;
        bool enable_anisotropy = false;
        bool enable_compare = false;
        float mip_lod_bias = 0.0f;
        float max_anisotropy = 1.0f;
        float min_lod = 0.0f;
        float max_lod = 0.0f;

        TextureProcessSettings settings;
        settings.format = is_srgb ? tryengine::resources::TextureFormat::VK_FORMAT_BC7_SRGB_BLOCK
                                  : tryengine::resources::TextureFormat::VK_FORMAT_BC7_UNORM_BLOCK;

        settings.sampler = tryengine::resources::SamplerDesc{
            min_filter,        mag_filter,     mipmap_mode,  wrap_u,         wrap_v,  wrap_w, compare_op,
            enable_anisotropy, enable_compare, mip_lod_bias, max_anisotropy, min_lod, max_lod};

        tryengine::Result<eastl::vector<uint8_t>> process_result;

        if (gltf_img.as_is && gltf_img.width > 0 && gltf_img.height > 0) {
            process_result =
                TextureProcessor::ProcessFromRawPixels(raw_bytes, gltf_img.width, gltf_img.height, settings);
        } else {
            eastl::span input_bytes(raw_bytes, byte_count);
            process_result = TextureProcessor::ProcessFromEncodedMemory(input_bytes, settings);
        }

        if (!process_result.has_value())
            LogError("Failed to process texture {}: {}", base_name.c_str(), process_result.error().Message());

        ProducedArtifact artifact;
        artifact.bytes = eastl::move(*process_result);
        artifact.sub_guid = tryengine::core::random::CombineID(main_uuid, base_name);
        artifact.target = ArtifactTarget::Runtime;
        result.artifacts.push_back(artifact);
        asset_map.sub_assets.push_back({artifact.sub_guid, tryengine::fmt::format("{}.tex", artifact.sub_guid)});
    }
}

eastl::vector<eastl::vector<uint64_t>> ProcessMeshes(ImportResult& result, const tg3_model* m, uint64_t main_uuid,
                                                     ModelAssetMap& asset_map,
                                                     const eastl::vector<uint64_t>& material_guids) {
    eastl::vector<eastl::vector<uint64_t>> mesh_primitive_guids(m->meshes_count);

    for (uint32_t i = 0; i < m->meshes_count; ++i) {
        const tg3_mesh& gltf_mesh = m->meshes[i];
        eastl::string mesh_name = gltf_mesh.name.len > 0 ? eastl::string(gltf_mesh.name.data, gltf_mesh.name.len)
                                                         : tryengine::fmt::format("Mesh_{}", i);

        for (uint32_t p = 0; p < gltf_mesh.primitives_count; ++p) {
            eastl::string prim_name = tryengine::fmt::format("{}_prim_{}", mesh_name, p);
            uint64_t prim_sub_id = tryengine::core::random::CombineID(main_uuid, prim_name);
            const tg3_primitive& prim = gltf_mesh.primitives[p];

            RawPrimitiveInput raw_input;

            int pos_idx = FindAttribute(prim, "POSITION");
            int norm_idx = FindAttribute(prim, "NORMAL");
            int uv_idx = FindAttribute(prim, "TEXCOORD_0");
            int color_idx = FindAttribute(prim, "COLOR_0");
            int joint_idx = FindAttribute(prim, "JOINTS_0");
            int weight_idx = FindAttribute(prim, "WEIGHTS_0");

            raw_input.positions.data =
                GetAccessorData(m, pos_idx, raw_input.positions.stride, raw_input.positions.count);
            raw_input.normals.data = GetAccessorData(m, norm_idx, raw_input.normals.stride, raw_input.normals.count);
            raw_input.uvs.data = GetAccessorData(m, uv_idx, raw_input.uvs.stride, raw_input.uvs.count);
            raw_input.colors.data = GetAccessorData(m, color_idx, raw_input.colors.stride, raw_input.colors.count);
            raw_input.joints.data = GetAccessorData(m, joint_idx, raw_input.joints.stride, raw_input.joints.count);
            raw_input.weights.data = GetAccessorData(m, weight_idx, raw_input.weights.stride, raw_input.weights.count);

            if (color_idx >= 0) {
                const tg3_accessor& color_acc = m->accessors[color_idx];
                raw_input.color_components = (color_acc.type == TG3_TYPE_VEC3) ? 3 : 4;
            }

            if (joint_idx >= 0) {
                const tg3_accessor& joint_acc = m->accessors[joint_idx];
                raw_input.joint_component_type = joint_acc.component_type;
            }

            if (weight_idx >= 0) {
                const tg3_accessor& weight_acc = m->accessors[weight_idx];
                raw_input.weight_component_type = weight_acc.component_type;
            }

            if (prim.indices >= 0) {
                raw_input.indices.data =
                    GetAccessorData(m, prim.indices, raw_input.indices.stride, raw_input.indices.count);
                const tg3_accessor& idx_acc = m->accessors[prim.indices];
                if (idx_acc.component_type == TG3_COMPONENT_TYPE_UNSIGNED_SHORT)
                    raw_input.indices.format = tryengine::resources::IndexFormat::UInt16;
                else if (idx_acc.component_type == TG3_COMPONENT_TYPE_UNSIGNED_INT)
                    raw_input.indices.format = tryengine::resources::IndexFormat::UInt32;
                else if (idx_acc.component_type == TG3_COMPONENT_TYPE_UNSIGNED_BYTE)
                    raw_input.indices.format = tryengine::resources::IndexFormat::UInt8;
            }

            // --- Запекание меша ---
            MeshProcessSettings process_settings;
            process_settings.auto_select_format = true;
            // Материал по умолчанию — данные артефакта: гид меша адресует только геометрию.
            if (prim.material >= 0 && prim.material < static_cast<int32_t>(material_guids.size()))
                process_settings.default_material = material_guids[prim.material];

            auto process_result = MeshProcessor::ProcessPrimitive(raw_input, process_settings);
            if (!process_result.has_value()) {
                LogError("Failed to process mesh primitive {}: {}", prim_name.c_str(),
                         process_result.error().Message());
                continue;
            }

            mesh_primitive_guids[i].push_back(prim_sub_id);

            ProducedArtifact mesh_artifact;
            mesh_artifact.sub_guid = prim_sub_id;
            mesh_artifact.target = ArtifactTarget::Runtime;
            mesh_artifact.extension = ".mesh";
            mesh_artifact.bytes = std::move(*process_result);

            result.artifacts.push_back(std::move(mesh_artifact));
            asset_map.sub_assets.push_back({prim_sub_id, tryengine::fmt::format("{}.mesh", prim_sub_id)});
        }
    }

    return mesh_primitive_guids;
}

// --- Bind pose -------------------------------------------------------------------------
//
// glTF stores the bind pose separately from the scene nodes: `inverseBindMatrices` are the
// inverse of each joint's transform in the pose the skin was authored in, while the node
// transforms are whatever the exporter left in the scene. The two differ in real assets — in
// the Halo model the hands sit half a metre away — and the mesh is authored in the *bind*
// pose, so a skeleton drawn (or skinned) from the node transforms does not line up with it.
//
// The fix is at import: re-pose the joint nodes to the bind pose. Then the runtime keeps its
// simple `ibm = inverse(world of the joint at spawn)` and both the palette and the editor
// overlay agree with the mesh. Joints whose inverse bind matrix is the identity are the
// exporter's placeholder for joints no vertex references; they are left where the file put
// them.

namespace {

using BindMat4 = das::float4x4;

BindMat4 BindIdentity() {
    BindMat4 m{};
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 4; ++j)
            (&m.m[0].x)[i * 4 + j] = (i == j) ? 1.0f : 0.0f;
    return m;
}

// Ordinary matrix product: a row-vector point applied as `p * a * b` multiplies by this result.
BindMat4 BindMul(const BindMat4& a, const BindMat4& b) {
    const float* pa = &a.m[0].x;
    const float* pb = &b.m[0].x;
    BindMat4 r{};
    float* pr = &r.m[0].x;
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 4; ++j) {
            float sum = 0.0f;
            for (int k = 0; k < 4; ++k)
                sum += pa[i * 4 + k] * pb[k * 4 + j];
            pr[i * 4 + j] = sum;
        }
    return r;
}

BindMat4 BindFromTransform(const tryengine::Transform& t) {
    return das::float4x4_compose(t.position, t.rotation, t.scale);
}

bool BindIsIdentity(const BindMat4& m) {
    const float* p = &m.m[0].x;
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 4; ++j) {
            const float expected = (i == j) ? 1.0f : 0.0f;
            if (std::abs(p[i * 4 + j] - expected) > 1e-5f)
                return false;
        }
    return true;
}

}  // namespace

// Rewrites the local transform of every joint so that the node hierarchy equals the bind pose.
void ApplyBindPose(const tg3_model* m, ModelAssetMap& asset_map) {
    if (!m || m->skins_count == 0)
        return;

    const int32_t count = static_cast<int32_t>(asset_map.nodes.size());
    if (count <= 0)
        return;

    eastl::vector<int32_t> parent(static_cast<size_t>(count), -1);
    for (int32_t i = 0; i < count; ++i)
        for (int32_t child : asset_map.nodes[i].children_indices)
            if (child >= 0 && child < count)
                parent[child] = i;

    eastl::vector<BindMat4> world(static_cast<size_t>(count));
    eastl::vector<bool> has_world(static_cast<size_t>(count), false);

    // World of a node in the current (file) pose, memoized up the parent chain.
    const auto world_of = [&](int32_t node) -> BindMat4 {
        if (node < 0 || node >= count)
            return BindIdentity();
        if (has_world[node])
            return world[node];
        eastl::vector<int32_t> chain;
        int32_t cur = node;
        while (cur >= 0 && !has_world[cur]) {
            chain.push_back(cur);
            cur = parent[cur];
        }
        BindMat4 acc = (cur >= 0) ? world[cur] : BindIdentity();
        for (int i = static_cast<int>(chain.size()) - 1; i >= 0; --i) {
            const int32_t n = chain[i];
            acc = BindMul(BindFromTransform(asset_map.nodes[n].local_transform), acc);
            world[n] = acc;
            has_world[n] = true;
        }
        return world[node];
    };

    for (uint32_t s = 0; s < m->skins_count; ++s) {
        const tg3_skin& skin = m->skins[s];
        if (skin.joints_count == 0 || skin.inverse_bind_matrices < 0)
            continue;

        uint32_t stride = 0;
        uint32_t accessor_count = 0;
        const uint8_t* data = GetAccessorData(m, skin.inverse_bind_matrices, stride, accessor_count);
        if (!data || stride < sizeof(float) * 16)
            continue;

        const BindMat4 root_world =
            (skin.skeleton >= 0 && skin.skeleton < count) ? world_of(skin.skeleton) : BindIdentity();

        eastl::vector<BindMat4> target(static_cast<size_t>(count));
        eastl::vector<bool> has_target(static_cast<size_t>(count), false);
        for (uint32_t k = 0; k < skin.joints_count && k < accessor_count; ++k) {
            const int32_t node = skin.joints[k];
            if (node < 0 || node >= count)
                continue;
            BindMat4 ibm{};
            std::memcpy(&ibm.m[0].x, data + static_cast<size_t>(k) * stride, sizeof(float) * 16);
            if (BindIsIdentity(ibm))
                continue;  // placeholder for a joint no vertex references
            // IBM maps mesh space to joint space, so its inverse is the joint in mesh space;
            // the model placement brings it to world.
            target[node] = BindMul(das::float4x4_inverse(ibm), root_world);
            has_target[node] = true;
        }

        for (uint32_t k = 0; k < skin.joints_count; ++k) {
            const int32_t node = skin.joints[k];
            if (node < 0 || node >= count || !has_target[node])
                continue;
            const int32_t p = parent[node];
            const BindMat4 parent_world = (p >= 0 && has_target[p]) ? target[p] : world_of(p);
            const BindMat4 local = BindMul(target[node], das::float4x4_inverse(parent_world));

            das::float3 position{0.0f, 0.0f, 0.0f};
            das::float4 rotation{0.0f, 0.0f, 0.0f, 1.0f};
            das::float3 scale{1.0f, 1.0f, 1.0f};
            das::float4x4_decompose(local, position, rotation, scale);

            asset_map.nodes[node].local_transform.position = position;
            asset_map.nodes[node].local_transform.rotation = rotation;
            asset_map.nodes[node].local_transform.scale = scale;
        }
    }
}

// --- Animations ------------------------------------------------------------------------
//
// One artifact per model holds every clip (`AnimBinary`). Only channels that drive a joint
// survive: a channel on a plain node has no entity to move in the engine's model, where a
// skeleton is a tree of `Joint` entities. The channel keeps the joint index, not the glTF
// node index, so the runtime never has to map nodes to entities.

namespace {

void AppendU32(eastl::vector<uint8_t>& out, uint32_t value) {
    const auto* bytes = reinterpret_cast<const uint8_t*>(&value);
    out.insert(out.end(), bytes, bytes + sizeof(uint32_t));
}

void AppendF32(eastl::vector<uint8_t>& out, float value) {
    const auto* bytes = reinterpret_cast<const uint8_t*>(&value);
    out.insert(out.end(), bytes, bytes + sizeof(float));
}

// An accessor may be strided, so a value is read by address rather than by pointer arithmetic on
// `float*`; the animation samplers of the assets we see are tightly packed, but nothing in the
// format promises it.
float ReadF32(const uint8_t* at) {
    float value = 0.0f;
    std::memcpy(&value, at, sizeof(float));
    return value;
}

bool AnimPathOf(const tg3_str& path, tryengine::resources::AnimPath& out) {
    const eastl::string_view text(path.data, path.len);
    if (text == "translation") {
        out = tryengine::resources::AnimPath::Translation;
        return true;
    }
    if (text == "rotation") {
        out = tryengine::resources::AnimPath::Rotation;
        return true;
    }
    if (text == "scale") {
        out = tryengine::resources::AnimPath::Scale;
        return true;
    }
    return false;
}

}  // namespace

void ProcessAnimations(ImportResult& result, const tg3_model* m, uint64_t main_uuid, ModelAssetMap& asset_map) {
    if (!m || m->animations_count == 0)
        return;

    eastl::vector<int32_t> joint_of_node(m->nodes_count, -1);
    for (uint32_t s = 0; s < m->skins_count; ++s) {
        const tg3_skin& skin = m->skins[s];
        for (uint32_t j = 0; j < skin.joints_count; ++j) {
            const int32_t node = skin.joints[j];
            if (node >= 0 && node < static_cast<int32_t>(m->nodes_count) && joint_of_node[node] < 0)
                joint_of_node[node] = static_cast<int32_t>(j);
        }
    }

    eastl::vector<uint8_t> bytes;
    tryengine::resources::AnimHeader header{};
    header.clip_count = 0;
    bytes.insert(bytes.end(), reinterpret_cast<const uint8_t*>(&header),
                 reinterpret_cast<const uint8_t*>(&header) + sizeof(header));

    uint32_t clips_written = 0;
    uint32_t channels_dropped = 0;

    for (uint32_t a = 0; a < m->animations_count; ++a) {
        const tg3_animation& anim = m->animations[a];

        // Collect the channels first: the clip header needs the count, and a channel whose
        // target is not a joint is dropped before anything is written.
        struct Channel {
            int32_t joint;
            tryengine::resources::AnimPath path;
            uint32_t components;
            uint32_t key_count;
            uint32_t time_stride;
            uint32_t value_stride;
            const uint8_t* times;
            const uint8_t* values;
        };

        eastl::vector<Channel> channels;
        float duration = 0.0f;

        for (uint32_t ch = 0; ch < anim.channels_count; ++ch) {
            const tg3_animation_channel& channel = anim.channels[ch];
            const int32_t node = channel.target.node;
            if (node < 0 || node >= static_cast<int32_t>(m->nodes_count))
                continue;
            const int32_t joint = joint_of_node[node];
            if (joint < 0) {
                channels_dropped++;
                continue;
            }
            if (channel.sampler < 0 || channel.sampler >= static_cast<int32_t>(anim.samplers_count))
                continue;
            tryengine::resources::AnimPath path;
            if (!AnimPathOf(channel.target.path, path))
                continue;  // morph weights are not part of this format

            const tg3_animation_sampler& sampler = anim.samplers[channel.sampler];
            uint32_t time_stride = 0;
            uint32_t key_count = 0;
            const uint8_t* time_data = GetAccessorData(m, sampler.input, time_stride, key_count);
            uint32_t value_stride = 0;
            uint32_t value_count = 0;
            const uint8_t* value_data = GetAccessorData(m, sampler.output, value_stride, value_count);
            if (!time_data || !value_data || key_count == 0)
                continue;

            // `value_count` is the number of keys, not of floats: a VEC3 accessor of 422 keys
            // reports 422 elements of 12 bytes each. `value_stride` is already the element size.
            const uint32_t components = tryengine::resources::AnimPathComponents(path);
            if (value_count < key_count || value_stride < components * sizeof(float))
                continue;

            Channel out{};
            out.joint = joint;
            out.path = path;
            out.components = components;
            out.key_count = key_count;
            out.time_stride = time_stride;
            out.value_stride = value_stride;
            out.times = time_data;
            out.values = value_data;
            channels.push_back(out);

            duration = eastl::max(duration, ReadF32(out.times + size_t(key_count - 1) * time_stride));
        }

        if (channels.empty())
            continue;

        const eastl::string_view name(anim.name.data, anim.name.len);
        AppendU32(bytes, static_cast<uint32_t>(name.size()));
        bytes.insert(bytes.end(), name.begin(), name.end());
        AppendF32(bytes, duration);
        AppendU32(bytes, static_cast<uint32_t>(channels.size()));

        const size_t headers_at = bytes.size();
        bytes.resize(headers_at + channels.size() * sizeof(tryengine::resources::AnimChannelHeader));
        for (size_t i = 0; i < channels.size(); ++i) {
            tryengine::resources::AnimChannelHeader channel_header{};
            channel_header.joint = static_cast<uint32_t>(channels[i].joint);
            channel_header.key_count = channels[i].key_count;
            channel_header.path = channels[i].path;
            channel_header.components = static_cast<uint8_t>(channels[i].components);
            std::memcpy(bytes.data() + headers_at + i * sizeof(channel_header), &channel_header,
                        sizeof(channel_header));
        }
        // Times and values follow the headers, channel by channel (see AnimBinary.hpp). Here
        // they are written tightly packed, one float at a time: the source accessors may be
        // strided, and the artifact format is not.
        for (const Channel& channel : channels) {
            for (uint32_t key = 0; key < channel.key_count; ++key)
                AppendF32(bytes, ReadF32(channel.times + size_t(key) * channel.time_stride));
            for (uint32_t key = 0; key < channel.key_count; ++key) {
                const uint8_t* at = channel.values + size_t(key) * channel.value_stride;
                for (uint32_t c = 0; c < channel.components; ++c)
                    AppendF32(bytes, ReadF32(at + c * sizeof(float)));
            }
        }
        clips_written++;
    }

    if (clips_written == 0) {
        // A file with animations that bakes none is either an asset whose channels all aim at
        // plain nodes or a bug in this parser; either way the editor must not stay quiet about
        // it, because an absent artifact is otherwise indistinguishable from a missing feature.
        LogWarn(LogCategory::Importer, "glTF has {} animation(s) but no channel drives a joint; no clips baked",
                m->animations_count);
        return;
    }

    auto* header_out = reinterpret_cast<tryengine::resources::AnimHeader*>(bytes.data());
    header_out->clip_count = clips_written;

    ProducedArtifact artifact;
    artifact.sub_guid = tryengine::core::random::CombineID(main_uuid, eastl::string_view("animations"));
    artifact.target = ArtifactTarget::Runtime;
    artifact.extension = ".anim";
    artifact.bytes = eastl::move(bytes);
    asset_map.animations_id = artifact.sub_guid;
    asset_map.animation_count = clips_written;
    // Клип — runtime-артефакт, но его id всё равно обязан попасть в мету: на холодном старте
    // реестр наполняется из `header.sub_assets`, а не из штампа, и без этой записи
    // `Skeleton.clips` указывает в никуда (после перезапуска окно анимаций пустое). Штамп
    // читается только для editor-артефактов и решения о реимпорте.
    asset_map.sub_assets.push_back({artifact.sub_guid, tryengine::fmt::format("{}.anim", artifact.sub_guid)});
    result.artifacts.push_back(eastl::move(artifact));

    LogInfo(LogCategory::Importer, "Animations: {} clip(s) baked, {} non-joint channel(s) dropped", clips_written,
            channels_dropped);
}

void ProcessNodes(const tg3_model* m, ModelAssetMap& asset_map,
                  const eastl::vector<eastl::vector<uint64_t>>& mesh_primitive_guids,
                  const eastl::vector<uint64_t>& material_guids) {
    asset_map.nodes.resize(m->nodes_count);

    // `skin.joints` lists node indices in skinning order; a node is a joint of the skin that
    // names it, so the position in that list is the joint index the vertex data points at.
    eastl::vector<int32_t> joint_index_of_node(m->nodes_count, -1);
    eastl::vector<bool> skeleton_root_of_node(m->nodes_count, false);
    // `skin.skeleton` is a node that usually owns no mesh and no skin of its own, so its joint
    // count can only come from the skin that names it.
    eastl::vector<uint32_t> skeleton_joint_count_of_node(m->nodes_count, 0);
    for (uint32_t s = 0; s < m->skins_count; ++s) {
        const tg3_skin& skin = m->skins[s];
        for (uint32_t j = 0; j < skin.joints_count; ++j) {
            const int32_t node = skin.joints[j];
            if (node >= 0 && node < static_cast<int32_t>(m->nodes_count) && joint_index_of_node[node] < 0)
                joint_index_of_node[node] = static_cast<int32_t>(j);
        }
        if (skin.skeleton >= 0 && skin.skeleton < static_cast<int32_t>(m->nodes_count)) {
            skeleton_root_of_node[skin.skeleton] = true;
            skeleton_joint_count_of_node[skin.skeleton] = skin.joints_count;
        }
    }

    for (uint32_t i = 0; i < m->nodes_count; ++i) {
        const tg3_node& gltf_node = m->nodes[i];

        ModelNodeData node_data;
        node_data.name = gltf_node.name.len > 0 ? eastl::string(gltf_node.name.data, gltf_node.name.len)
                                                : tryengine::fmt::format("Node_{}", i);

        // Skin facts first: the multi-primitive branch below clones them onto the virtual
        // child that actually carries the mesh, and that child is what the prefab emits.
        node_data.joint_index = joint_index_of_node[i];
        node_data.skinned = gltf_node.skin >= 0 && gltf_node.skin < static_cast<int32_t>(m->skins_count);
        // A joint node that is also the skeleton root carries the count of the skin that
        // names it; the mesh node carries the count of its own skin.
        node_data.joint_count =
            node_data.skinned ? m->skins[gltf_node.skin].joints_count : skeleton_joint_count_of_node[i];
        node_data.skeleton_root = skeleton_root_of_node[i];

        // --- ТРАНСФОРМ ---
        if (gltf_node.has_matrix) {
            // В glTF матрица хранится по столбцам (column-major)
            const das::float3 col0(static_cast<float>(gltf_node.matrix[0]), static_cast<float>(gltf_node.matrix[1]),
                                   static_cast<float>(gltf_node.matrix[2]));
            const das::float3 col1(static_cast<float>(gltf_node.matrix[4]), static_cast<float>(gltf_node.matrix[5]),
                                   static_cast<float>(gltf_node.matrix[6]));
            const das::float3 col2(static_cast<float>(gltf_node.matrix[8]), static_cast<float>(gltf_node.matrix[9]),
                                   static_cast<float>(gltf_node.matrix[10]));

            // Позиция находится в 4-м столбце (индексы 12, 13, 14)
            node_data.local_transform.position =
                das::float3(static_cast<float>(gltf_node.matrix[12]), static_cast<float>(gltf_node.matrix[13]),
                            static_cast<float>(gltf_node.matrix[14]));

            // Масштаб — это длины базисных векторов
            const float scale_x = std::sqrt(col0.x * col0.x + col0.y * col0.y + col0.z * col0.z);
            const float scale_y = std::sqrt(col1.x * col1.x + col1.y * col1.y + col1.z * col1.z);
            const float scale_z = std::sqrt(col2.x * col2.x + col2.y * col2.y + col2.z * col2.z);
            node_data.local_transform.scale = das::float3(scale_x, scale_y, scale_z);

            // Нормализуем столбцы для получения чистой матрицы вращения 3x3
            const das::float3 rot0 =
                scale_x > 0.0f ? das::float3(col0.x / scale_x, col0.y / scale_x, col0.z / scale_x) : col0;
            const das::float3 rot1 =
                scale_y > 0.0f ? das::float3(col1.x / scale_y, col1.y / scale_y, col1.z / scale_y) : col1;
            const das::float3 rot2 =
                scale_z > 0.0f ? das::float3(col2.x / scale_z, col2.y / scale_z, col2.z / scale_z) : col2;

            // glTF хранит матрицу по столбцам для column-vector соглашения, а движок работает
            // с row-vector матрицами: столбцы glTF становятся строками матрицы вращения.
            das::float3x3 rot_mat;
            rot_mat.m[0] = rot0;
            rot_mat.m[1] = rot1;
            rot_mat.m[2] = rot2;

            node_data.local_transform.rotation = das::quat_from_float3x3(rot_mat);
        } else {
            node_data.local_transform.position =
                das::float3(static_cast<float>(gltf_node.translation[0]), static_cast<float>(gltf_node.translation[1]),
                            static_cast<float>(gltf_node.translation[2]));

            // glTF и daslang одинаково хранят кватернион как [x, y, z, w]
            node_data.local_transform.rotation =
                das::float4(static_cast<float>(gltf_node.rotation[0]), static_cast<float>(gltf_node.rotation[1]),
                            static_cast<float>(gltf_node.rotation[2]), static_cast<float>(gltf_node.rotation[3]));

            node_data.local_transform.scale =
                das::float3(static_cast<float>(gltf_node.scale[0]), static_cast<float>(gltf_node.scale[1]),
                            static_cast<float>(gltf_node.scale[2]));
        }
        for (uint32_t c = 0; c < gltf_node.children_count; ++c)
            node_data.children_indices.push_back(gltf_node.children[c]);

        if (gltf_node.mesh >= 0 && gltf_node.mesh < static_cast<int32_t>(m->meshes_count)) {
            const tg3_mesh& gltf_mesh = m->meshes[gltf_node.mesh];
            const auto& prim_guids = mesh_primitive_guids[gltf_node.mesh];

            if (gltf_mesh.primitives_count == 1) {
                const tg3_primitive& prim = gltf_mesh.primitives[0];

                node_data.mesh_id = prim_guids.empty() ? 0 : prim_guids[0];
                node_data.material_id = (prim.material >= 0 && prim.material < (int32_t) material_guids.size())
                                            ? material_guids[prim.material]
                                            : 0;  // 0 == движковый материал по умолчанию

            } else if (gltf_mesh.primitives_count > 1) {
                for (uint32_t p = 0; p < gltf_mesh.primitives_count; ++p) {
                    const tg3_primitive& prim = gltf_mesh.primitives[p];

                    ModelNodeData virtual_child;
                    virtual_child.name = tryengine::fmt::format("{}_prim_{}", node_data.name, p);
                    virtual_child.skinned = node_data.skinned;
                    virtual_child.joint_count = node_data.joint_count;
                    virtual_child.mesh_id = (p < prim_guids.size()) ? prim_guids[p] : 0;
                    virtual_child.material_id = (prim.material >= 0 && prim.material < (int32_t) material_guids.size())
                                                    ? material_guids[prim.material]
                                                    : 0;
                    // Виртуальная нода наследует локальный трансформ ноды-владельца через
                    // идентичность (нулевой трансформ), т.к. её родитель уже несёт трансформ модели.

                    const auto virtual_index = static_cast<int32_t>(asset_map.nodes.size());
                    asset_map.nodes.push_back(
                        std::move(virtual_child));  // safe: no live reference into the vector right now
                    node_data.children_indices.push_back(virtual_index);
                }
            }
        }

        asset_map.nodes[i] = std::move(node_data);  // write back once, after all growth for this node
    }

    const int32_t scene_idx = m->default_scene >= 0 ? m->default_scene : 0;
    if (scene_idx < (int32_t) m->scenes_count) {
        const tg3_scene& scene = m->scenes[scene_idx];
        for (uint32_t i = 0; i < scene.nodes_count; ++i)
            asset_map.scene_roots.push_back(scene.nodes[i]);
    }
}

//! Корни сцены: список default scene, а если его нет — все ноды, на которые никто не ссылается
//! как на ребёнка. Перевод в Z-up и префаб работают с одним и тем же набором, поэтому
//! ориентация модели и её префаб не могут разойтись.
eastl::vector<int32_t> CollectModelRoots(const ModelAssetMap& map) {
    const int32_t node_count = static_cast<int32_t>(map.nodes.size());

    eastl::vector<int32_t> roots;
    for (int32_t index : map.scene_roots)
        if (index >= 0 && index < node_count)
            roots.push_back(index);
    if (!roots.empty())
        return roots;

    eastl::vector<bool> is_child(static_cast<size_t>(node_count), false);
    for (const ModelNodeData& node : map.nodes)
        for (int32_t child : node.children_indices)
            if (child >= 0 && child < node_count)
                is_child[static_cast<size_t>(child)] = true;
    for (int32_t i = 0; i < node_count; ++i)
        if (!is_child[static_cast<size_t>(i)])
            roots.push_back(i);
    return roots;
}

//! Приводит модель к Z-up движка. Поворот композируется в корни, а не в вершины: локальный
//! трансформ ноды живёт в системе координат файла, поэтому только «поворот над корнем» даёт
//! world = R * T. Геометрия меш-артефакта остаётся в исходном пространстве glTF — это норма
//! для меша, который адресуют отдельно от ноды.
void ApplyUpAxis(ModelAssetMap& map, GltfUpAxis axis) {
    if (axis == GltfUpAxis::Z)
        return;

    for (const int32_t root : CollectModelRoots(map))
        ConvertGltfTransformToEngineUp(axis, map.nodes[static_cast<size_t>(root)].local_transform);
}

// ---------------------------------------------------------------------------
// Prefab-ready view of a model (editor artifact only).
//
// The artifact is the same text `EcsIO::ReadTemplate` consumes: a versioned flat node list
// where every node carries `components: Component[]`. A prefab is a flat pre-order list of
// nodes with local transforms; the spawner composes parent rotation/scale/translation itself.
// The list lives in artifacts/editor and is never packed; the game spawns prefabs, not glTF
// nodes.
// ---------------------------------------------------------------------------

constexpr uint32_t kPrefabRootParent = 0xFFFFFFFFu;
// Mirrors `EcsIO::TEMPLATE_VERSION` in `engine_source/daslang/ecs/EcsIO.das` and the text
// `EcsIO::WriteTemplate` produces. `tools/tests/prefab_version.das` pins the das side, so a
// bump on either side fails the suite instead of silently producing an unreadable model drop.
constexpr uint32_t kPrefabTemplateVersion = 2u;

struct PrefabFlatNode {
    uint32_t parent_local_id = kPrefabRootParent;
    int32_t node_index = -1;  // -1 for the synthetic root
};

void FlattenModelNodes(const ModelAssetMap& map, eastl::vector<PrefabFlatNode>& out) {
    out.clear();
    if (map.nodes.empty())
        return;

    const int32_t node_count = static_cast<int32_t>(map.nodes.size());
    const eastl::vector<int32_t> roots = CollectModelRoots(map);
    if (roots.empty())
        return;

    // У префаба ровно один корень. Если в glTF их несколько, корень синтетический:
    // так инвариант формата соблюдается без изменения самой иерархии.
    eastl::vector<bool> visited(static_cast<size_t>(node_count), false);

    auto visit = [&](auto&& self, int32_t node_index, uint32_t parent_local) -> void {
        if (node_index < 0 || node_index >= node_count || visited[static_cast<size_t>(node_index)])
            return;
        visited[static_cast<size_t>(node_index)] = true;

        const ModelNodeData& node = map.nodes[static_cast<size_t>(node_index)];
        const uint32_t local_id = static_cast<uint32_t>(out.size());
        PrefabFlatNode flat;
        flat.parent_local_id = parent_local;
        flat.node_index = node_index;
        out.push_back(flat);

        for (int32_t child : node.children_indices)
            self(self, child, local_id);
    };

    if (roots.size() == 1) {
        visit(visit, roots[0], kPrefabRootParent);
    } else {
        PrefabFlatNode root;
        root.parent_local_id = kPrefabRootParent;
        root.node_index = -1;
        out.push_back(root);

        for (int32_t index : roots)
            visit(visit, index, 0);
    }
}

eastl::string_view ModelStem(eastl::string_view path) {
    const size_t slash = path.find_last_of("\\/");
    if (slash != eastl::string_view::npos)
        path.remove_prefix(slash + 1);
    const size_t dot = path.find_last_of('.');
    if (dot != eastl::string_view::npos)
        path = path.substr(0, dot);
    return path;
}

ConfigField MakePrefabField(eastl::string name, eastl::string type_name, tryengine::resources::ConfigValue value) {
    ConfigField field;
    field.name = eastl::move(name);
    field.type_name = eastl::move(type_name);
    field.value = eastl::move(value);
    return field;
}

ConfigField MakeStringField(const char* name, eastl::string value) {
    return MakePrefabField(name, "string", tryengine::resources::ConfigValue(eastl::move(value)));
}

eastl::string BuildPrefabText(const ModelAssetMap& map, eastl::string_view asset_path) {
    using tryengine::resources::ConfigArray;
    using tryengine::resources::ConfigFloat3;
    using tryengine::resources::ConfigFloat4;
    using tryengine::resources::ConfigObject;
    using tryengine::resources::ConfigValue;
    using tryengine::resources::WriteConfig;

    eastl::vector<PrefabFlatNode> flat;
    FlattenModelNodes(map, flat);
    if (flat.empty())
        return {};

    const eastl::string_view stem = ModelStem(asset_path);
    const eastl::string stem_string(stem.data(), stem.size());

    ConfigArray nodes;
    for (const PrefabFlatNode& node : flat) {
        ConfigObject node_obj;
        // Корень не имеет родителя, поэтому поле для него не пишется.
        if (node.parent_local_id != kPrefabRootParent)
            node_obj.fields.push_back(
                MakePrefabField("parent", "i32", ConfigValue(static_cast<int32_t>(node.parent_local_id))));

        tryengine::Transform local_transform;
        eastl::string node_name;
        uint64_t mesh_id = 0;
        if (node.node_index >= 0) {
            const ModelNodeData& source = map.nodes[static_cast<size_t>(node.node_index)];
            node_name = source.name.empty() ? tryengine::fmt::format("Node_{}", node.node_index) : source.name;
            local_transform = source.local_transform;
            mesh_id = source.mesh_id;
        } else {
            node_name = stem_string;
        }

        ConfigArray components;

        // A node name is authored data: the editor shows it in the Hierarchy and the scene
        // keeps it, so the model drop produces a named tree instead of anonymous nodes.
        ConfigObject name_obj;
        name_obj.fields.push_back(MakeStringField("value", eastl::move(node_name)));
        components.elements.push_back(
            MakePrefabField("Name", "Name", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(name_obj)))));

        ConfigObject transform;
        transform.fields.push_back(
            MakePrefabField("position", "f32x3",
                            ConfigValue(ConfigFloat3{local_transform.position.x, local_transform.position.y,
                                                     local_transform.position.z})));
        transform.fields.push_back(
            MakePrefabField("rotation", "f32x4",
                            ConfigValue(ConfigFloat4{local_transform.rotation.x, local_transform.rotation.y,
                                                     local_transform.rotation.z, local_transform.rotation.w})));
        transform.fields.push_back(MakePrefabField(
            "scale", "f32x3",
            ConfigValue(ConfigFloat3{local_transform.scale.x, local_transform.scale.y, local_transform.scale.z})));
        components.elements.push_back(MakePrefabField(
            "Transform", "Transform", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(transform)))));

        // `ModelRender`: гид меша и пустой оверрайд. Материал по умолчанию приходит из
        // артефакта меша, поэтому префаб не несёт производных данных. `material` — uid
        // авторитетного `.mat`, ноль означает «по умолчанию»; поле не пишется, потому что
        // ноль и есть дефолт типа.
        if (mesh_id != 0) {
            ConfigObject model;
            model.fields.push_back(MakePrefabField("mesh", "u64", ConfigValue(mesh_id)));
            components.elements.push_back(MakePrefabField(
                "ModelRender", "ModelRender", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(model)))));
        }

        // A skinned model is an ordinary node tree: every joint is an entity, and the prefab
        // records which ones they are. The runtime resolves the joint entities of a skinned
        // mesh by walking the hierarchy from `SkinnedMesh` up to `Skeleton` and collecting
        // the `Joint` nodes, so no side table or extra artifact is needed.
        if (node.node_index >= 0) {
            const ModelNodeData& source = map.nodes[static_cast<size_t>(node.node_index)];

            if (source.joint_index >= 0) {
                ConfigObject joint;
                joint.fields.push_back(
                    MakePrefabField("index", "u32", ConfigValue(static_cast<uint32_t>(source.joint_index))));
                components.elements.push_back(MakePrefabField(
                    "Joint", "Joint", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(joint)))));
            }
            if (source.skinned) {
                ConfigObject skin;
                skin.fields.push_back(MakePrefabField("joint_count", "u32", ConfigValue(source.joint_count)));
                components.elements.push_back(MakePrefabField(
                    "SkinnedMesh", "SkinnedMesh", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(skin)))));
            }
            if (source.skeleton_root) {
                ConfigObject root;
                root.fields.push_back(MakePrefabField("joint_count", "u32", ConfigValue(source.joint_count)));
                // The animation artifact of the whole model rides on its rig root: one id for
                // every clip, so a scene needs no per-clip references.
                if (map.animation_count > 0) {
                    root.fields.push_back(MakePrefabField("clips", "u64", ConfigValue(map.animations_id)));
                    root.fields.push_back(MakePrefabField("clip_count", "u32", ConfigValue(map.animation_count)));
                }
                components.elements.push_back(MakePrefabField(
                    "Skeleton", "Skeleton", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(root)))));
            }
        }

        node_obj.fields.push_back(MakePrefabField(
            "components", "Component[]", ConfigValue(eastl::make_unique<ConfigArray>(eastl::move(components)))));

        nodes.elements.push_back(
            MakePrefabField("", "Node", ConfigValue(eastl::make_unique<ConfigObject>(eastl::move(node_obj)))));
    }

    ConfigObject root;
    root.fields.push_back(MakePrefabField("version", "u32", ConfigValue(kPrefabTemplateVersion)));
    root.fields.push_back(MakeStringField("kind", "prefab"));
    root.fields.push_back(MakeStringField("name", stem_string));
    root.fields.push_back(
        MakePrefabField("nodes", "Node[]", ConfigValue(eastl::make_unique<ConfigArray>(eastl::move(nodes)))));
    root.fields.push_back(MakePrefabField("relations", "Relation[]", ConfigValue(eastl::make_unique<ConfigArray>())));

    return WriteConfig(root);
}

}  // namespace

AssetMeta<GltfImportSettings> GltfImporter::GenerateDefaultMeta() const {
    AssetMeta<GltfImportSettings> result;
    result.header.guid = tryengine::core::random::GenerateInt64();
    result.header.importer_type = GetName();
    result.settings = GltfImportSettings{};

    return result;
}

[[nodiscard]] tryengine::async::Task<ImportResult> GltfImporter::Import(ImportContext ctx) const {
    LogCritical("Starting import GLTF");
    ImportResult result;

    AssetMeta<GltfImportSettings> meta;
    if (!ctx.meta_bytes.empty()) {
        // Мета — вход импорта. Незнакомые поля игнорируем (схема настроек может новеть),
        // но битую мету не подменяем дефолтной: иначе молча сменится guid ассета.
        auto parsed_meta = ParseAssetMeta<GltfImportSettings>(ctx.meta_bytes);
        if (!parsed_meta.has_value())
            co_return eastl::move(parsed_meta.error());

        meta = eastl::move(*parsed_meta);
    } else {
        meta = GenerateDefaultMeta();
    }
    result.main_guid = meta.header.guid;

    ModelAssetMap asset_map;
    tinygltf3::Model model;
    tinygltf3::ErrorStack errors;

    tg3_error_code err = tinygltf3::parse(model, errors, ctx.source_bytes.data(), ctx.source_bytes.size());

    if (err != TG3_OK)
        co_return tryengine::core::Error("Failed to parse gltf model");

    const tg3_model* m = model.get();

    eastl::vector<uint64_t> material_guids = ProcessMaterials(result, m, meta.header.guid, asset_map);
    ProcessTextures(result, m, meta.header.guid, asset_map);
    eastl::vector<eastl::vector<uint64_t>> mesh_primitive_guids =
        ProcessMeshes(result, m, meta.header.guid, asset_map, material_guids);
    ProcessNodes(m, asset_map, mesh_primitive_guids, material_guids);
    ProcessAnimations(result, m, meta.header.guid, asset_map);
    // Before the up-axis conversion: the bind matrices live in the file's own frame.
    ApplyBindPose(m, asset_map);

    // Модель в системе файла, а дальше и префаб, и карта нод строятся уже в Z-up движка.
    // Незнакомое имя оси отсекает кодек при разборе меты, поэтому здесь только значения enum.
    ApplyUpAxis(asset_map, meta.settings.up_axis);

    ProducedArtifact map_artifact;
    auto asset_map_bytes = tryengine::resources::Json::Serialize(asset_map);
    if (!asset_map_bytes.has_value())
        co_return tryengine::core::Error("Failed to serialize ModelAssetMap");

    map_artifact.bytes = *asset_map_bytes;
    map_artifact.sub_guid = static_cast<uint32_t>(tryengine::EditorArtifactGuid::AssetMap);
    map_artifact.target = ArtifactTarget::Editor;

    result.artifacts.push_back(std::move(map_artifact));

    // Плоская композиция для drag&drop/спавна модели в редакторе. Живёт только в
    // artifacts/editor: рантайм спавнит префабы и этот артефакт в пак не попадает.
    eastl::string prefab_text = BuildPrefabText(asset_map, ctx.path);
    if (!prefab_text.empty()) {
        ProducedArtifact prefab_artifact;
        prefab_artifact.sub_guid = static_cast<uint32_t>(tryengine::EditorArtifactGuid::Prefab);
        prefab_artifact.target = ArtifactTarget::Editor;
        prefab_artifact.bytes.assign(prefab_text.begin(), prefab_text.end());
        result.artifacts.push_back(std::move(prefab_artifact));
    }

    // Список пересобираем с нуля: мета уже прочитана из файла, и при реимпорте append
    // задублировал бы все sub_assets.
    meta.header.sub_assets.clear();
    for (const auto& [key, _] : asset_map.sub_assets)
        meta.header.sub_assets.push_back(key);

    result.meta_bytes = WriteAssetMeta(meta);

    LogCritical("END IMPORTING GLTF");

    co_return result;
}

}  // namespace tryeditor
