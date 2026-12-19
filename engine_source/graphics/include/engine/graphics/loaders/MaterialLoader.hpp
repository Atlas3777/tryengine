#pragma once

#include <EASTL/algorithm.h>
#include <cstring>

#include "engine/async/GlobalExecutors.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/MakeError.hpp"
#include "engine/graphics/MaterialConfig.hpp"
#include "engine/graphics/PackedColor.hpp"
#include "engine/graphics/RuntimeTypes.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryengine::graphics {

namespace material_detail {

// Имя параметра ищется в UBO материала (set 1), остальные биндинги не материал.
inline const ShaderReflectedParam* FindUniformParam(const ShaderReflectionData& reflection, eastl::string_view name) {
    for (const ShaderReflectedBinding& binding : reflection.bindings) {
        if (!binding.IsMaterial() || binding.kind != ShaderResourceKind::UniformBuffer)
            continue;
        if (const ShaderReflectedParam* param = binding.FindParam(name))
            return param;
    }
    return nullptr;
}

inline bool HasTextureBinding(const ShaderReflectionData& reflection, eastl::string_view name) {
    for (const ShaderReflectedBinding& binding : reflection.bindings)
        if (binding.IsMaterial() && binding.kind == ShaderResourceKind::SampledTexture && binding.name == name)
            return true;
    return false;
}

inline bool GetParamBytes(const resources::ConfigValue& value, ShaderParamType expected, const void*& data,
                          uint32_t& size, uint32_t& color_scratch) {
    switch (expected) {
        case ShaderParamType::Float:
            if (const auto* v = eastl::get_if<float>(&value)) {
                data = v;
                size = sizeof(float);
                return true;
            }
            return false;
        case ShaderParamType::Int:
            if (const auto* v = eastl::get_if<int32_t>(&value)) {
                data = v;
                size = sizeof(int32_t);
                return true;
            }
            if (const auto* v = eastl::get_if<uint32_t>(&value)) {
                data = v;
                size = sizeof(uint32_t);
                return true;
            }
            return false;
        case ShaderParamType::Vec2:
            if (const auto* v = eastl::get_if<resources::ConfigFloat2>(&value)) {
                data = v;
                size = sizeof(resources::ConfigFloat2);
                return true;
            }
            return false;
        case ShaderParamType::Vec3:
            if (const auto* v = eastl::get_if<resources::ConfigFloat3>(&value)) {
                data = v;
                size = sizeof(resources::ConfigFloat3);
                return true;
            }
            return false;
        case ShaderParamType::Vec4:
            if (const auto* v = eastl::get_if<resources::ConfigFloat4>(&value)) {
                data = v;
                size = sizeof(resources::ConfigFloat4);
                return true;
            }
            return false;
        case ShaderParamType::Mat3:
            if (const auto* v = eastl::get_if<resources::ConfigFloat3x3>(&value)) {
                data = v;
                size = sizeof(resources::ConfigFloat3x3);
                return true;
            }
            return false;
        case ShaderParamType::Mat4:
            if (const auto* v = eastl::get_if<resources::ConfigFloat4x4>(&value)) {
                data = v;
                size = sizeof(resources::ConfigFloat4x4);
                return true;
            }
            return false;
        case ShaderParamType::Color:
            // The material file and the component both keep a colour as `u8x4`; the UBO stores
            // the same four bytes as one word, so no conversion is needed here.
            if (const auto* v = eastl::get_if<resources::ConfigUByte4>(&value)) {
                data = v;
                size = sizeof(resources::ConfigUByte4);
                return true;
            }
            // A material written before colours were packed stores `f32x4` linear values;
            // encoding them keeps the rendered colour unchanged.
            if (const auto* v = eastl::get_if<resources::ConfigFloat4>(&value)) {
                const eastl::array<uint8_t, 4> bytes = PackColorSrgb((*v)[0], (*v)[1], (*v)[2], (*v)[3]);
                color_scratch = static_cast<uint32_t>(bytes[0]) | (static_cast<uint32_t>(bytes[1]) << 8) |
                                (static_cast<uint32_t>(bytes[2]) << 16) | (static_cast<uint32_t>(bytes[3]) << 24);
                data = &color_scratch;
                size = sizeof(color_scratch);
                return true;
            }
            return false;
    }
    return false;
}

inline bool GetTextureId(const resources::ConfigValue& value, uint64_t& out) {
    if (const auto* v = eastl::get_if<uint64_t>(&value)) {
        out = *v;
        return true;
    }
    if (const auto* v = eastl::get_if<int64_t>(&value); v && *v >= 0) {
        out = static_cast<uint64_t>(*v);
        return true;
    }
    if (const auto* v = eastl::get_if<uint32_t>(&value)) {
        out = *v;
        return true;
    }
    return false;
}

//! Clamps a reflected parameter to its `[range(min, max)]` bounds.
//!
//! Authoring-only by design: the bounds exist so the editor widget cannot go out of range, and
//! a value typed into a material file is reported in a debug build instead of being silently
//! bent into shape. Release writes the bytes as given, so the check costs nothing there.
inline const void* ClampParam(const ShaderReflectedParam& param, const void* data, uint32_t size, float scratch[2]) {
#ifndef NDEBUG
    if (!param.has_range || size != 4)
        return data;
    if (param.type == ShaderParamType::Float) {
        float value = 0.0f;
        std::memcpy(&value, data, sizeof(value));
        const float clamped = eastl::min(eastl::max(value, param.range_min), param.range_max);
        if (clamped == value)
            return data;
        LogWarn("Material parameter '{}' = {} is outside [{}, {}]; clamped", param.name.c_str(), value, param.range_min,
                param.range_max);
        scratch[0] = clamped;
        return scratch;
    }
    if (param.type == ShaderParamType::Int) {
        int32_t value = 0;
        std::memcpy(&value, data, sizeof(value));
        const int32_t lo = static_cast<int32_t>(param.range_min);
        const int32_t hi = static_cast<int32_t>(param.range_max);
        const int32_t clamped = eastl::min(eastl::max(value, lo), hi);
        if (clamped == value)
            return data;
        LogWarn("Material parameter '{}' = {} is outside [{}, {}]; clamped", param.name.c_str(), value, param.range_min,
                param.range_max);
        std::memcpy(scratch, &clamped, sizeof(clamped));
        return scratch;
    }
#endif
    (void) param;
    (void) size;
    (void) scratch;
    return data;
}

}  // namespace material_detail

// Применяет uniform-параметры конфига к уже созданному материалу. Общая точка для
// загрузчика и для live-правки из редактора: GPU-ресурсы не пересоздаются, значения
// пишутся прямо в замапленный UBO материала.
inline void ApplyMaterialParams(const MaterialConfig& config, Material& material) {
    for (const resources::ConfigField& field : config.params.fields) {
        if (!field.name.empty() && field.name.front() == '_')
            continue;

        const ShaderReflectedParam* param = material_detail::FindUniformParam(material.shader->reflection, field.name);
        if (!param) {
            LogWarn("Material '{}': parameter '{}' is not declared by shader {}", config.name.c_str(),
                    field.name.c_str(), config.shader);
            continue;
        }

        const void* param_data = nullptr;
        uint32_t param_size = 0;
        uint32_t color_scratch = 0;
        if (!material_detail::GetParamBytes(field.value, param->type, param_data, param_size, color_scratch)) {
            LogWarn("Material '{}': parameter '{}' type '{}' does not match shader type '{}'", config.name.c_str(),
                    field.name.c_str(), field.type_name.c_str(), ShaderParamTypeToConfigType(param->type));
            continue;
        }

        float scratch[2] = {0.0f, 0.0f};
        material.SetParamRaw(RGTagOf(field.name), material_detail::ClampParam(*param, param_data, param_size, scratch),
                             param_size);
    }
}

inline bool IsMaterialParamTypeCompatible(ShaderParamType type, eastl::string_view config_type) {
    switch (type) {
        case ShaderParamType::Float:
            return config_type == "f32";
        case ShaderParamType::Int:
            return config_type == "i32" || config_type == "u32";
        case ShaderParamType::Vec2:
            return config_type == "f32x2";
        case ShaderParamType::Vec3:
            return config_type == "f32x3";
        case ShaderParamType::Vec4:
            return config_type == "f32x4";
        case ShaderParamType::Mat3:
            return config_type == "f32m3x3" || config_type == "f32m3x4";
        case ShaderParamType::Mat4:
            return config_type == "f32m4x4";
        case ShaderParamType::Color:
            return config_type == "u8x4";
    }
    return false;
}

// Live-правка одного uniform-параметра из редактора: байты значения копируются прямо в
// замапленный UBO, без сборки и разбора ConfigFormat на каждое движение виджета.
// `config_type` — тип поля из схемы; он сверяется с рефлексией шейдера, чтобы int не попал
// в float-слот.
inline bool ApplyMaterialParamLive(resources::ResourceManager& rm, uint64_t material_guid, const char* name,
                                   const char* config_type, const void* data, uint32_t size) {
    if (!name || !*name || !config_type || !data)
        return false;
    Material* material = rm.GetPointerExplicit<Material>(material_guid);
    if (!material || !material->shader)
        return false;
    const ShaderReflectedParam* param = material_detail::FindUniformParam(material->shader->reflection, name);
    if (!param) {
        LogWarn("Material '{}': parameter '{}' is not declared by shader", material_guid, name);
        return false;
    }
    if (!IsMaterialParamTypeCompatible(param->type, config_type) || size > param->size) {
        LogWarn("Material '{}': parameter '{}' does not accept type '{}'", material_guid, name, config_type);
        return false;
    }
    float scratch[2] = {0.0f, 0.0f};
    material->SetParamRaw(RGTagOf(name), material_detail::ClampParam(*param, data, size, scratch), size);
    return true;
}

// Live-правка одной текстуры. id 0 снимает биндинг: UpdateDescriptors подставит дефолтную
// белую текстуру, как при загрузке материала без этой текстуры.
inline bool ApplyMaterialTextureLive(resources::ResourceManager& rm, uint64_t material_guid, const char* name,
                                     uint64_t texture_id) {
    if (!name || !*name)
        return false;
    Material* material = rm.GetPointerExplicit<Material>(material_guid);
    if (!material || !material->shader)
        return false;
    if (!material_detail::HasTextureBinding(material->shader->reflection, name)) {
        LogWarn("Material '{}': texture '{}' is not declared by shader", material_guid, name);
        return false;
    }
    if (texture_id == 0)
        return material->ClearTexture(name);
    auto texture = rm.Get<TextureSampler>(texture_id);
    if (!texture.has_value() || !texture->IsReady()) {
        LogWarn("Material '{}': texture '{}' is not loaded yet, live rebind skipped", material_guid, name);
        return false;
    }
    material->SetTexture(name, *texture);
    return true;
}

// Одна live-правка целым документом. Undo/Redo материала хранит ConfigFormat-текст снимка,
// а не типизированные значения, поэтому текст применяется к живому материалу разом: параметры
// пишутся в замапленный UBO, текстуры перепривязываются, GPU-ресурсы не пересоздаются.
// Файл при этом не пишется — это правка живого ресурса, как и отдельные live-сеттеры выше.
inline bool ApplyMaterialConfigLive(resources::ResourceManager& rm, uint64_t material_guid,
                                    const MaterialConfig& config) {
    Material* material = rm.GetPointerExplicit<Material>(material_guid);
    if (!material || !material->shader)
        return false;

    ApplyMaterialParams(config, *material);

    for (const resources::ConfigField& field : config.textures.fields) {
        if (!material_detail::HasTextureBinding(material->shader->reflection, field.name))
            continue;

        uint64_t texture_id = 0;
        if (!material_detail::GetTextureId(field.value, texture_id))
            continue;
        // Ноль в поле текстуры — «не назначена»: снимаем биндинг, и UpdateDescriptors
        // подставит дефолтную белую текстуру.
        if (texture_id == 0) {
            material->ClearTexture(field.name);
            continue;
        }

        auto texture = rm.Get<TextureSampler>(texture_id);
        if (!texture.has_value() || !texture->IsReady()) {
            LogWarn("Material '{}': texture '{}' is not loaded yet, live rebind skipped", config.name.c_str(),
                    field.name.c_str());
            continue;
        }
        material->SetTexture(field.name, *texture);
    }
    return true;
}

// Единственный формат материала — ConfigFormat (`MaterialConfig`). Отдельной ветки для
// JSON нет: и материал из data/, и суб-ассет glTF описываются одним документом.
class MaterialLoader {
public:
    explicit MaterialLoader(VulkanDevice& device, resources::ResourceManager& rm)
        : device_(device), resource_manager_(rm) {}

    async::Task<Material> Parse(const eastl::span<const uint8_t> data) const {
        auto config_result = ParseMaterialConfig(data);
        if (!config_result.has_value())
            co_return LogAndMakeError("Material config: {}", config_result.error());

        MaterialConfig config = eastl::move(*config_result);

        // 1. Асинхронно загружаем шейдер
        const auto shader_res = co_await resource_manager_.GetAsync<Shader>(config.shader);

        if (!shader_res.has_value())
            co_return LogAndMakeError("Material '{}': shader resource loading error {}", config.name.c_str(),
                                      config.shader);

        // 2. Создаем материал и сразу его GPU-ресурсы: SetParamRaw пишет значения прямо
        // в замапленный uniform buffer, до InitGpuResources они молча теряются.
        Material material(*shader_res);
        material.SetDefaultTexture(device_.GetDefaultWhiteTexture().view, device_.GetDefaultWhiteTexture().sampler);
        material.InitGpuResources(device_.GetDevice(), device_.GetPhysicalDevice());

        // 3. Значения uniform-параметров (set 1).
        ApplyMaterialParams(config, material);

        // 4. Привязываем текстуры: имя поля ищется среди сэмплеров материала (set 1).
        for (const resources::ConfigField& field : config.textures.fields) {
            if (!material_detail::HasTextureBinding((*shader_res)->reflection, field.name)) {
                LogWarn("Material '{}': texture '{}' is not declared by shader {}", config.name.c_str(),
                        field.name.c_str(), config.shader);
                continue;
            }

            uint64_t texture_id = 0;
            if (!material_detail::GetTextureId(field.value, texture_id)) {
                LogWarn("Material '{}': texture '{}' must be a u64 id", config.name.c_str(), field.name.c_str());
                continue;
            }
            if (texture_id == 0)
                continue;

            const auto texture_res = co_await resource_manager_.GetAsync<TextureSampler>(texture_id);

            if (!texture_res.has_value())
                co_return LogAndMakeError("Material '{}': texture '{}' loading error {}", config.name.c_str(),
                                          field.name.c_str(), texture_id);

            material.SetTexture(field.name, *texture_res);
        }

        if (material.textures.empty())
            LogTrace(LogCategory::Importer, "Material '{}': no textures bound, using the default white texture",
                     config.name.c_str());

        // Материал уходит в кадр только после этого: дескрипторы больше не меняются
        // на месте, live-правка выделит новый набор.
        material.FinalizeDescriptors();

        co_return eastl::move(material);
    }

    VulkanDevice& device_;
    resources::ResourceManager& resource_manager_;
};

}  // namespace tryengine::graphics
