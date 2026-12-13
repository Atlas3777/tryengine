#pragma once

#include <EASTL/span.h>
#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <cstdint>
#include <cstring>

#include "engine/core/MakeError.hpp"
#include "engine/core/Result.hpp"
#include "engine/graphics/ShaderReflection.hpp"

namespace tryengine::graphics {

constexpr uint32_t kShaderBinaryMagic = 0x44485354u;  // 'TSHD'
// v7: a compute stage. The artifact carries either a vertex/fragment pair or one compute
// entry point, because the two are never used together.
constexpr uint32_t kShaderBinaryVersion = 7u;

struct StageResourceCounts {
    uint32_t num_samplers = 0;
    uint32_t num_storage_buffers = 0;
    uint32_t num_storage_textures = 0;
    uint32_t num_uniform_buffers = 0;
};

//! Bit 0: the optional no-ray-tracing variant is present in the container.
constexpr uint32_t kShaderBinaryFlagNoRayTracing = 1u;
//! Bit 1: the artifact is a compute program. Its SPIR-V is in the compute section and the
//! vertex/fragment sections are empty; the runtime creates one shader object of stage compute.
constexpr uint32_t kShaderBinaryFlagCompute = 2u;

#pragma pack(push, 1)

struct ShaderContainerHeader {
    uint32_t magic = kShaderBinaryMagic;
    uint32_t version = kShaderBinaryVersion;

    StageResourceCounts vertex_counts;
    StageResourceCounts fragment_counts;

    uint32_t offset_reflect_data = 0;
    uint32_t size_reflect_data = 0;

    uint32_t offset_vertex_spv = 0;
    uint32_t size_vertex_spv = 0;

    uint32_t offset_fragment_spv = 0;
    uint32_t size_fragment_spv = 0;

    uint32_t flags = 0;

    StageResourceCounts no_rt_vertex_counts;
    StageResourceCounts no_rt_fragment_counts;

    uint32_t offset_no_rt_reflect_data = 0;
    uint32_t size_no_rt_reflect_data = 0;

    uint32_t offset_no_rt_vertex_spv = 0;
    uint32_t size_no_rt_vertex_spv = 0;

    uint32_t offset_no_rt_fragment_spv = 0;
    uint32_t size_no_rt_fragment_spv = 0;

    StageResourceCounts compute_counts;

    uint32_t offset_compute_spv = 0;
    uint32_t size_compute_spv = 0;
};

#pragma pack(pop)

static_assert(sizeof(ShaderContainerHeader) == 148);

struct ShaderBinaryContent {
    StageResourceCounts vertex_counts;
    StageResourceCounts fragment_counts;
    ShaderReflectionData reflection;
    eastl::vector<uint8_t> vertex_spv;
    eastl::vector<uint8_t> fragment_spv;

    //! One compute entry point instead of the vertex/fragment pair. A compute pass has no
    //! raster state and no second stage, so the artifact carries a single shader object.
    StageResourceCounts compute_counts;
    eastl::vector<uint8_t> compute_spv;

    //! Devices without VK_KHR_ray_query load this variant instead of the one above. It is
    //! produced only for shaders that opt in (`TRY_NO_RAY_TRACING_SUPPORTED`), so a shader
    //! that never traces rays carries no duplicate code in its artifact.
    bool has_no_ray_tracing = false;
    StageResourceCounts no_rt_vertex_counts;
    StageResourceCounts no_rt_fragment_counts;
    ShaderReflectionData no_rt_reflection;
    eastl::vector<uint8_t> no_rt_vertex_spv;
    eastl::vector<uint8_t> no_rt_fragment_spv;

    [[nodiscard]] bool IsCompute() const {
        return !compute_spv.empty();
    }
};

inline eastl::vector<uint8_t> PackShaderBinary(const ShaderBinaryContent& content) {
    eastl::vector<uint8_t> reflection_bytes;
    detail::WriteReflection(reflection_bytes, content.reflection);

    eastl::vector<uint8_t> no_rt_reflection_bytes;
    if (content.has_no_ray_tracing)
        detail::WriteReflection(no_rt_reflection_bytes, content.no_rt_reflection);

    ShaderContainerHeader header{};
    header.magic = kShaderBinaryMagic;
    header.version = kShaderBinaryVersion;
    header.vertex_counts = content.vertex_counts;
    header.fragment_counts = content.fragment_counts;
    header.compute_counts = content.compute_counts;
    header.flags = content.has_no_ray_tracing ? kShaderBinaryFlagNoRayTracing : 0u;
    header.flags |= content.IsCompute() ? kShaderBinaryFlagCompute : 0u;
    header.no_rt_vertex_counts = content.no_rt_vertex_counts;
    header.no_rt_fragment_counts = content.no_rt_fragment_counts;

    uint32_t current_offset = sizeof(ShaderContainerHeader);

    header.offset_reflect_data = current_offset;
    header.size_reflect_data = static_cast<uint32_t>(reflection_bytes.size());
    current_offset += header.size_reflect_data;

    header.offset_vertex_spv = current_offset;
    header.size_vertex_spv = static_cast<uint32_t>(content.vertex_spv.size());
    current_offset += header.size_vertex_spv;

    header.offset_fragment_spv = current_offset;
    header.size_fragment_spv = static_cast<uint32_t>(content.fragment_spv.size());
    current_offset += header.size_fragment_spv;

    header.offset_compute_spv = current_offset;
    header.size_compute_spv = static_cast<uint32_t>(content.compute_spv.size());
    current_offset += header.size_compute_spv;

    if (content.has_no_ray_tracing) {
        header.offset_no_rt_reflect_data = current_offset;
        header.size_no_rt_reflect_data = static_cast<uint32_t>(no_rt_reflection_bytes.size());
        current_offset += header.size_no_rt_reflect_data;

        header.offset_no_rt_vertex_spv = current_offset;
        header.size_no_rt_vertex_spv = static_cast<uint32_t>(content.no_rt_vertex_spv.size());
        current_offset += header.size_no_rt_vertex_spv;

        header.offset_no_rt_fragment_spv = current_offset;
        header.size_no_rt_fragment_spv = static_cast<uint32_t>(content.no_rt_fragment_spv.size());
        current_offset += header.size_no_rt_fragment_spv;
    }

    eastl::vector<uint8_t> result;
    result.resize(current_offset);

    std::memcpy(result.data(), &header, sizeof(ShaderContainerHeader));

    if (header.size_reflect_data > 0)
        std::memcpy(result.data() + header.offset_reflect_data, reflection_bytes.data(), header.size_reflect_data);
    if (header.size_vertex_spv > 0)
        std::memcpy(result.data() + header.offset_vertex_spv, content.vertex_spv.data(), header.size_vertex_spv);
    if (header.size_fragment_spv > 0)
        std::memcpy(result.data() + header.offset_fragment_spv, content.fragment_spv.data(), header.size_fragment_spv);
    if (header.size_compute_spv > 0)
        std::memcpy(result.data() + header.offset_compute_spv, content.compute_spv.data(), header.size_compute_spv);

    if (content.has_no_ray_tracing) {
        if (header.size_no_rt_reflect_data > 0)
            std::memcpy(result.data() + header.offset_no_rt_reflect_data, no_rt_reflection_bytes.data(),
                        header.size_no_rt_reflect_data);
        if (header.size_no_rt_vertex_spv > 0)
            std::memcpy(result.data() + header.offset_no_rt_vertex_spv, content.no_rt_vertex_spv.data(),
                        header.size_no_rt_vertex_spv);
        if (header.size_no_rt_fragment_spv > 0)
            std::memcpy(result.data() + header.offset_no_rt_fragment_spv, content.no_rt_fragment_spv.data(),
                        header.size_no_rt_fragment_spv);
    }

    return result;
}

inline bool SafeCheckBounds(size_t offset, size_t size, size_t total_size) {
    return (offset <= total_size) && (size <= total_size - offset);
}

inline Result<ShaderBinaryContent> UnpackShaderBinary(eastl::span<const uint8_t> bytes) {
    if (bytes.size() < sizeof(ShaderContainerHeader))
        return LogAndMakeError("Shader file header size mismatch");

    ShaderBinaryContent out_content;
    ShaderContainerHeader header{};
    std::memcpy(&header, bytes.data(), sizeof(ShaderContainerHeader));

    if (header.magic != kShaderBinaryMagic || header.version != kShaderBinaryVersion)
        return LogAndMakeError("Invalid shader binary magic or version");

    if (!SafeCheckBounds(header.offset_reflect_data, header.size_reflect_data, bytes.size()) ||
        !SafeCheckBounds(header.offset_vertex_spv, header.size_vertex_spv, bytes.size()) ||
        !SafeCheckBounds(header.offset_fragment_spv, header.size_fragment_spv, bytes.size()) ||
        !SafeCheckBounds(header.offset_compute_spv, header.size_compute_spv, bytes.size())) {
        return LogAndMakeError("Corrupted shader binary: offset/size out of bounds");
    }

    out_content.vertex_counts = header.vertex_counts;
    out_content.fragment_counts = header.fragment_counts;
    out_content.compute_counts = header.compute_counts;

    if (header.size_reflect_data > 0) {
        const eastl::span refl_span(bytes.data() + header.offset_reflect_data, header.size_reflect_data);
        size_t cursor = 0;
        auto res = detail::ReadReflection(refl_span, cursor, out_content.reflection);
        if (!res.has_value())
            return LogAndMakeError("Failed to deserialize shader reflection: {}", res.error());
    }

    if (header.size_vertex_spv > 0) {
        out_content.vertex_spv.assign(bytes.data() + header.offset_vertex_spv,
                                      bytes.data() + header.offset_vertex_spv + header.size_vertex_spv);
    }

    if (header.size_fragment_spv > 0) {
        out_content.fragment_spv.assign(bytes.data() + header.offset_fragment_spv,
                                        bytes.data() + header.offset_fragment_spv + header.size_fragment_spv);
    }

    if (header.size_compute_spv > 0) {
        out_content.compute_spv.assign(bytes.data() + header.offset_compute_spv,
                                       bytes.data() + header.offset_compute_spv + header.size_compute_spv);
    }

    if ((header.flags & kShaderBinaryFlagNoRayTracing) != 0) {
        if (!SafeCheckBounds(header.offset_no_rt_reflect_data, header.size_no_rt_reflect_data, bytes.size()) ||
            !SafeCheckBounds(header.offset_no_rt_vertex_spv, header.size_no_rt_vertex_spv, bytes.size()) ||
            !SafeCheckBounds(header.offset_no_rt_fragment_spv, header.size_no_rt_fragment_spv, bytes.size())) {
            return LogAndMakeError("Corrupted shader binary: no-ray-tracing offset/size out of bounds");
        }

        out_content.has_no_ray_tracing = true;
        out_content.no_rt_vertex_counts = header.no_rt_vertex_counts;
        out_content.no_rt_fragment_counts = header.no_rt_fragment_counts;

        if (header.size_no_rt_reflect_data > 0) {
            const eastl::span refl_span(bytes.data() + header.offset_no_rt_reflect_data,
                                        header.size_no_rt_reflect_data);
            size_t cursor = 0;
            auto res = detail::ReadReflection(refl_span, cursor, out_content.no_rt_reflection);
            if (!res.has_value())
                return LogAndMakeError("Failed to deserialize no-ray-tracing reflection: {}", res.error());
        }
        if (header.size_no_rt_vertex_spv > 0) {
            out_content.no_rt_vertex_spv.assign(
                bytes.data() + header.offset_no_rt_vertex_spv,
                bytes.data() + header.offset_no_rt_vertex_spv + header.size_no_rt_vertex_spv);
        }
        if (header.size_no_rt_fragment_spv > 0) {
            out_content.no_rt_fragment_spv.assign(
                bytes.data() + header.offset_no_rt_fragment_spv,
                bytes.data() + header.offset_no_rt_fragment_spv + header.size_no_rt_fragment_spv);
        }
    }

    return out_content;
}

}  // namespace tryengine::graphics
