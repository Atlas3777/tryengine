// Headless compile check for Slang shaders and their modules.
//
// Compiles every shader through the real editor ShaderCompilerSystem (the same object the
// importer uses) and requires SPIR-V for the stage it declares: the vertex/fragment pair, or
// a single compute entry point. Shader modules are ordinary
// sources, so nothing is imported or written here: the probe only verifies that the source
// tree resolves its `import engine.*` / `import game.*` dependencies.
//
// Run through tools/agent/shader-probe.sh; it builds this file against the editor's engine_core
// and the bundled Slang library.
//
// `--write` additionally drops the packed `.tshd` where the runtime looks for it, so a shader
// can be changed and measured without the editor: the importer is the only other writer of
// that file, and it needs a display.

#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <sys/stat.h>

#include "editor/meta/AssetMetaHeader.hpp"
#include "editor/shader/ShaderCompilerSystem.hpp"
#include "engine/core/FormatUtils.h"
#include "engine/graphics/MaterialConfig.hpp"
#include "engine/resources/ConfigFormat.hpp"
#include "engine/resources/binary/MeshBinary.hpp"

namespace {

bool ReadFile(const char* path, std::string& out) {
    std::ifstream file(path, std::ios::binary);
    if (!file.is_open())
        return false;
    std::ostringstream stream;
    stream << file.rdbuf();
    out = stream.str();
    return true;
}

//! Каталог артефактов того слоя, которому принадлежит шейдер: движок и игра держат их
//! раздельно, и один и тот же sha пути не должен их путать.
std::string ArtifactRoot(const char* path) {
    const std::string_view view(path);
    if (view.starts_with("game/"))
        return "game/artifacts";
    return "engine_content/artifacts";
}

//! Записывает упакованный шейдер туда, откуда его читает рантайм: `<root>/runtime/<guid>/0`.
//! Штамп импорта не трогается — редактор на следующем открытии увидит устаревшие зависимости
//! и переимпортирует шейдер сам, уже вместе с `.reflection.txt`.
bool WriteRuntimeArtifact(const char* path, uint64_t guid, const eastl::vector<uint8_t>& bytes) {
    const std::string dir = ArtifactRoot(path) + "/runtime/" + std::to_string(guid);
    if (::mkdir(dir.c_str(), 0755) != 0 && errno != EEXIST) {
        std::printf("FAIL %s: cannot create %s\n", path, dir.c_str());
        return false;
    }
    std::ofstream file(dir + "/0", std::ios::binary | std::ios::trunc);
    if (!file.is_open()) {
        std::printf("FAIL %s: cannot write %s/0\n", path, dir.c_str());
        return false;
    }
    file.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    return file.good();
}

//! guid шейдера берётся из его `.slang.meta`: под ним лежит артефакт и на него смотрят
//! материалы. Мета в git, поэтому вторая копия номера здесь не нужна.
bool ReadShaderGuid(const char* path, uint64_t& guid) {
    std::string meta;
    if (!ReadFile((std::string(path) + ".meta").c_str(), meta))
        return false;
    const auto header = tryeditor::ParseMetaHeader(
        eastl::span<const uint8_t>(reinterpret_cast<const uint8_t*>(meta.data()), meta.size()));
    if (!header.has_value())
        return false;
    guid = header->guid;
    return true;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::printf("usage: shader-probe [--write] <shader.slang>...\n");
        return 2;
    }

    bool write_artifacts = false;
    int first_path = 1;
    if (std::strcmp(argv[1], "--write") == 0) {
        write_artifacts = true;
        first_path = 2;
    }
    if (first_path >= argc) {
        std::printf("usage: shader-probe [--write] <shader.slang>...\n");
        return 2;
    }

    tryeditor::ShaderCompilerSystem compiler(tryeditor::ShaderCompilerConfig{
        .module_search_paths = {"engine_content/shader_modules", "game/shader_modules"},
        .context_count = 1,
    });

    bool ok = true;
    for (int i = first_path; i < argc; ++i) {
        const char* path = argv[i];
        std::string source;
        if (!ReadFile(path, source)) {
            std::printf("FAIL %s: cannot read\n", path);
            ok = false;
            continue;
        }

        tryeditor::ShaderCompileRequest request{};
        request.path = path;
        request.source = source.c_str();

        auto result = compiler.Compile(request);
        if (!result.has_value()) {
            std::printf("FAIL %s: %s\n", path, result.error().Message());
            ok = false;
            continue;
        }

        // A compute asset is one dispatch entry point instead of the raster pair: no material
        // schema (it is not a mesh material) and no fragment stage to check.
        if (result->shader.IsCompute()) {
            if (result->shader.compute_spv.empty()) {
                std::printf("FAIL %s: compute program has no SPIR-V\n", path);
                ok = false;
                continue;
            }
            const eastl::vector<uint8_t> packed = tryengine::graphics::PackShaderBinary(result->shader);
            const auto unpacked = tryengine::graphics::UnpackShaderBinary(packed);
            if (!unpacked.has_value() || !unpacked->IsCompute() ||
                unpacked->compute_spv.size() != result->shader.compute_spv.size() ||
                unpacked->reflection.bindings.size() != result->shader.reflection.bindings.size()) {
                std::printf("FAIL %s: compute shader binary round-trip is broken\n", path);
                ok = false;
                continue;
            }
            if (write_artifacts) {
                uint64_t guid = 0;
                if (!ReadShaderGuid(path, guid)) {
                    std::printf("FAIL %s: cannot read the guid from its .meta\n", path);
                    ok = false;
                    continue;
                }
                if (!WriteRuntimeArtifact(path, guid, packed)) {
                    ok = false;
                    continue;
                }
            }
            std::printf("OK   %s: compute=%zu B bindings=%zu deps=%zu\n", path, result->shader.compute_spv.size(),
                        result->shader.reflection.bindings.size(), result->dependencies.size());
            for (const tryeditor::ShaderDependency& dependency : result->dependencies)
                std::printf("       dep %s\n", dependency.path.c_str());
            continue;
        }

        if (result->shader.vertex_spv.empty() || result->shader.fragment_spv.empty()) {
            std::printf("FAIL %s: missing SPIR-V stage (vs=%zu fs=%zu)\n", path, result->shader.vertex_spv.size(),
                        result->shader.fragment_spv.size());
            ok = false;
            continue;
        }

        // The material schema is the editor's view of the same reflection. A malformed
        // ConfigFormat here would only show up as an empty material inspector at runtime.
        const eastl::string schema = tryengine::graphics::BuildMaterialSchemaConfig(result->shader.reflection);
        const auto parsed_schema = tryengine::resources::ParseConfig(schema);
        if (!parsed_schema.has_value()) {
            const auto message = parsed_schema.error().Message();
            std::printf("FAIL %s: material schema does not parse: %.*s\n", path, static_cast<int>(message.size()),
                        message.data());
            ok = false;
            continue;
        }
        bool has_attributes = false;
        for (const tryengine::resources::ConfigField& field : parsed_schema->fields)
            if (field.name == "attributes")
                has_attributes = true;
        if (!has_attributes) {
            std::printf("FAIL %s: material schema has no attributes field\n", path);
            ok = false;
            continue;
        }

        // The .tshd artifact is the only thing the runtime sees: check that the new
        // reflection field survives Pack/Unpack, not just the in-memory compile result.
        const eastl::vector<uint8_t> packed = tryengine::graphics::PackShaderBinary(result->shader);
        const auto unpacked = tryengine::graphics::UnpackShaderBinary(packed);
        if (!unpacked.has_value() ||
            unpacked->reflection.required_attributes != result->shader.reflection.required_attributes) {
            std::printf("FAIL %s: shader binary round-trip lost required_attributes\n", path);
            ok = false;
            continue;
        }

        // Ray-query shadows: a shader that traces rays declares the acceleration structure as
        // a resource, and OpaquePass pushes the TLAS into set 0. Reflection classifies it as a
        // texture when the kind is missing, which would create the wrong descriptor and the
        // wrong layout, so the binding must come through as an acceleration structure in the
        // pass scope and survive the artifact round-trip.
        //
        // The resource may live in an imported module (`engine/frame` owns the pass bindings),
        // so the question is asked of the shader and every source it pulls in, not of the
        // entry file alone.
        std::string ray_query_source = source;
        for (const auto& dependency : result->dependencies) {
            std::string text;
            if (ReadFile(dependency.path.c_str(), text))
                ray_query_source += text;
        }
        const bool uses_ray_query = ray_query_source.find("RaytracingAccelerationStructure") != std::string::npos;
        bool has_acceleration_structure = false;
        for (const auto& binding : result->shader.reflection.bindings) {
            if (binding.kind != tryengine::graphics::ShaderResourceKind::AccelerationStructure)
                continue;
            has_acceleration_structure = true;
            if (binding.set != static_cast<uint32_t>(tryengine::graphics::BindingScope::Pass)) {
                std::printf("FAIL %s: acceleration structure is in set %u, expected the pass scope\n", path,
                            binding.set);
                ok = false;
            }
        }
        if (uses_ray_query != has_acceleration_structure) {
            std::printf("FAIL %s: %s acceleration structure in the reflection\n", path,
                        uses_ray_query ? "missing" : "unexpected");
            ok = false;
            continue;
        }
        if (unpacked->reflection.bindings.size() != result->shader.reflection.bindings.size()) {
            std::printf("FAIL %s: shader binary round-trip changed the binding count\n", path);
            ok = false;
            continue;
        }

        // The no-ray-tracing variant is what a device without VK_KHR_ray_query loads. It must
        // carry both stages and no acceleration-structure binding, and it must survive the
        // artifact round-trip exactly like the main variant.
        if (result->shader.has_no_ray_tracing) {
            if (result->shader.no_rt_vertex_spv.empty() || result->shader.no_rt_fragment_spv.empty()) {
                std::printf("FAIL %s: no-ray-tracing variant is missing a SPIR-V stage\n", path);
                ok = false;
                continue;
            }
            bool no_rt_has_acceleration_structure = false;
            for (const auto& binding : result->shader.no_rt_reflection.bindings)
                if (binding.kind == tryengine::graphics::ShaderResourceKind::AccelerationStructure)
                    no_rt_has_acceleration_structure = true;
            if (no_rt_has_acceleration_structure || uses_ray_query == false) {
                std::printf("FAIL %s: no-ray-tracing variant %s\n", path,
                            no_rt_has_acceleration_structure ? "still declares the acceleration structure"
                                                             : "exists although the shader never traces");
                ok = false;
                continue;
            }
            if (!unpacked->has_no_ray_tracing ||
                unpacked->no_rt_vertex_spv.size() != result->shader.no_rt_vertex_spv.size() ||
                unpacked->no_rt_fragment_spv.size() != result->shader.no_rt_fragment_spv.size() ||
                unpacked->no_rt_reflection.bindings.size() != result->shader.no_rt_reflection.bindings.size()) {
                std::printf("FAIL %s: shader binary round-trip lost the no-ray-tracing variant\n", path);
                ok = false;
                continue;
            }
        } else if (unpacked->has_no_ray_tracing) {
            std::printf("FAIL %s: shader binary round-trip invented a no-ray-tracing variant\n", path);
            ok = false;
            continue;
        }

        // The material editor draws its widgets from the artifact's reflection, so `[color]`
        // and `[range]` must survive packing exactly like the parameter itself.
        bool params_match = true;
        eastl::string meta;
        for (size_t b = 0; b < result->shader.reflection.bindings.size() && params_match; ++b) {
            const auto& original = result->shader.reflection.bindings[b];
            const auto& packed_binding = unpacked->reflection.bindings[b];
            if (original.params.size() != packed_binding.params.size()) {
                params_match = false;
                break;
            }
            for (size_t i = 0; i < original.params.size(); ++i) {
                const auto& a = original.params[i];
                const auto& p = packed_binding.params[i];
                if (a.type != p.type || a.is_color != p.is_color || a.has_range != p.has_range ||
                    a.range_min != p.range_min || a.range_max != p.range_max || a.range_curve != p.range_curve) {
                    params_match = false;
                    break;
                }
                if (original.IsMaterial() && (a.is_color || a.has_range)) {
                    if (!meta.empty())
                        meta.append(", ");
                    meta.append(a.name.c_str());
                    if (a.is_color)
                        meta.append(":color");
                    if (a.has_range) {
                        tryengine::fmt::format_append(meta, ":{:g}..{:g}", a.range_min, a.range_max);
                        if (a.range_curve != 1.0f)
                            tryengine::fmt::format_append(meta, "^{:g}", a.range_curve);
                    }
                }
            }
        }
        if (!params_match) {
            std::printf("FAIL %s: shader binary round-trip changed a parameter's type or attributes\n", path);
            ok = false;
            continue;
        }

        if (write_artifacts) {
            uint64_t guid = 0;
            if (!ReadShaderGuid(path, guid)) {
                std::printf("FAIL %s: cannot read the guid from its .meta\n", path);
                ok = false;
                continue;
            }
            if (!WriteRuntimeArtifact(path, guid, packed)) {
                ok = false;
                continue;
            }
        }

        eastl::string meta_text;
        if (!meta.empty()) {
            meta_text = " material=[";
            meta_text.append(meta);
            meta_text.push_back(']');
        }
        std::printf(
            "OK   %s: vs=%zu B fs=%zu B deps=%zu attrs=[%s]%s\n", path, result->shader.vertex_spv.size(),
            result->shader.fragment_spv.size(), result->dependencies.size(),
            tryengine::resources::DescribeMeshAttributeFlags(result->shader.reflection.required_attributes).c_str(),
            meta_text.c_str());
        for (const tryeditor::ShaderDependency& dependency : result->dependencies)
            std::printf("       dep %s\n", dependency.path.c_str());
    }

    return ok ? 0 : 1;
}
