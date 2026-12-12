#!/usr/bin/env bash
# Compile every shader through the real editor ShaderCompilerSystem, without a display.
#
#   tools/agent/shader-probe.sh                       # engine_content/shaders + game/shaders
#   tools/agent/shader-probe.sh path/to/Shader.slang  # one file
#   tools/agent/shader-probe.sh --write               # and drop the .tshd artifacts the runtime reads
#
# The artifacts are what the runtime actually loads, so after a shader edit `--write` is what
# lets a change be measured without opening the editor. The import stamp is left alone: the
# editor reimports the shader on its next start and writes the reflection dump too.
#
# The probe links the editor's ShaderCompilerSystem.cpp against engine_core and the bundled
# Slang library, so it checks the same entry-point lookup, module search paths and dependency
# collection the importer uses. Shader modules have no .meta, guid or artifact; this script
# also fails if one appears under a shader_modules directory.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/env.sh"

ensure_tmp
need_tool g++

# Take the tree that was built last, not a fixed order. Both trees keep their own
# libengine_resources.a, and one left behind by an older revision moves `ConfigValue` to a
# different mangled `GetObject` than the header this probe compiles against: the link then
# fails on a symbol the archive does contain.
tree=""
newest=0
for dir in "$RELEASE_DIR" "$DEBUG_DIR"; do
    resources="$dir/engine_source/resources/libengine_resources.a"
    [[ -f "$dir/engine_source/core/libengine_core.a" && -f "$resources" &&
        -f "$dir/_deps/eastl-build/libEASTL.a" ]] || continue
    stamp="$(stat -c %Y "$resources")"
    if [[ "$stamp" -gt "$newest" ]]; then
        newest="$stamp"
        tree="$dir"
    fi
done
[[ -n "$tree" ]] || die "engine_core/EASTL not found: run tools/agent/build.sh editor first"
libs=("$tree/engine_source/core/libengine_core.a" "$tree/engine_source/resources/libengine_resources.a"
      "$tree/_deps/eastl-build/libEASTL.a")
lib_flags=()
# core::Error has an extra checked_ member without NDEBUG; the probe TU must use the same
# layout as the library it links or std::expected misreads the result.
if [[ "$tree" == "$RELEASE_DIR" ]]; then lib_flags=(-DNDEBUG); fi

slang_lib="$(find "$ROOT/3rdparty/slang" -maxdepth 3 -name libslang.so | head -1)"
[[ -n "$slang_lib" ]] || die "libslang.so is missing from 3rdparty/slang"
slang_dir="$(dirname "$slang_lib")"
slang_include="$slang_dir/../include"

eastl_include="$(echo "$ROOT"/3rdparty/eastl/*/include)"
eabase_include="$(echo "$ROOT"/3rdparty/eabase/*/include/Common)"

for modules in "$ROOT/engine_content/shader_modules" "$ROOT/game/shader_modules"; do
    [[ -d "$modules" ]] || continue
    junk="$(find "$modules" \( -name '*.meta' -o -name '*.tshd' -o -name '*.slang-module' \) -print)"
    if [[ -n "$junk" ]]; then
        printf 'shader module directories must not contain asset metadata or artifacts:\n%s\n' "$junk" >&2
        exit 1
    fi
done

src="$ROOT/tools/shader_probe.cpp"
src_compiler="$ROOT/editor/src/shader/ShaderCompilerSystem.cpp"
src_material="$ROOT/engine_source/graphics/src/MaterialConfig.cpp"
bin="$TMP_DIR/shader-probe"

if [[ ! -x "$bin" || "$src" -nt "$bin" || "$src_compiler" -nt "$bin" || "$src_material" -nt "$bin" ||
      "${libs[0]}" -nt "$bin" || "$slang_lib" -nt "$bin" ]]; then
    log "==> building $(rel "$bin")"
    g++ -std=c++23 -O0 -w -include cstdint -DTRY_DEBUG_EASTL_ALLOCATOR=0 "${lib_flags[@]}" \
        -I "$ROOT/editor/include" -I "$ROOT/editor/src" \
        -I "$ROOT/engine_source/core/include" -I "$ROOT/engine_source/resources/include" \
        -I "$ROOT/engine_source/async/include" -I "$ROOT/engine_source/graphics/include" \
        -I "$slang_include" -I "$eastl_include" -I "$eabase_include" \
        "$src" "$src_compiler" "$src_material" "${libs[@]}" \
        -L "$slang_dir" -lslang -Wl,-rpath,"$slang_dir" -lpthread -o "$bin"
fi

cd "$ROOT"

# `--write` — флаг, а не путь: без файлов он собирает и пишет весь набор.
write=0
if [[ "${1:-}" == "--write" ]]; then
    write=1
    shift
fi
if [[ $# -gt 0 ]]; then
    if (( write )); then exec "$bin" --write "$@"; else exec "$bin" "$@"; fi
fi

shopt -s nullglob
shaders=(engine_content/shaders/*.slang game/shaders/*.slang)
[[ ${#shaders[@]} -gt 0 ]] || die "no .slang shaders found"
if (( write )); then exec "$bin" --write "${shaders[@]}"; fi
exec "$bin" "${shaders[@]}"
