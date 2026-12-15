#!/usr/bin/env bash
# Checks the editor terrain layer (brush, stroke record, 16-bit PNG, CPU raycast) without
# launching the editor.
#
#   tools/agent/terrain-edit-probe.sh
#
# The probe links the real editor_terrain library and the engine's Heightmap, so the brush,
# undo record and PNG encoder tested here are the exact code the terrain tool calls.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/env.sh"

ensure_tmp
need_tool g++

libs=()
abi_defs=()
for dir in "$RELEASE_DIR" "$DEBUG_DIR"; do
    terrain="$dir/editor/terrain/libeditor_terrain.a"
    resources="$dir/engine_source/resources/libengine_resources.a"
    core="$dir/engine_source/core/libengine_core.a"
    bc7="$dir/editor/libbc7enc_lib.a"
    if [[ -f "$terrain" && -f "$resources" && -f "$core" && -f "$bc7" ]]; then
        libs=("$terrain" "$resources" "$core" "$bc7")
        # core::Error carries a debug-only member, so the probe must match the libraries'
        # NDEBUG or the std::expected error object is read through the wrong layout.
        [[ "$dir" == "$RELEASE_DIR" ]] && abi_defs=(-DNDEBUG)
        break
    fi
done
[[ ${#libs[@]} -gt 0 ]] || die "editor terrain / engine libraries not found: run tools/agent/build.sh editor first"

eastl_include="$(echo "$ROOT"/3rdparty/eastl/*/include)"
eabase_include="$(echo "$ROOT"/3rdparty/eabase/*/include/Common)"
bc_dirs=("$ROOT"/3rdparty/bc7enc/*/)
[[ ${#bc_dirs[@]} -gt 0 && -d "${bc_dirs[0]}" ]] || die "bc7enc sources are missing from 3rdparty/"
bc_include="${bc_dirs[0]}"
eastl_hashtable="$(echo "$ROOT"/3rdparty/eastl/*/source/hashtable.cpp)"

src="$ROOT/tools/terrain_edit_probe.cpp"
src_edit="$ROOT/editor/terrain/src/TerrainEditing.cpp"
bin="$TMP_DIR/terrain-edit-probe"

if [[ ! -x "$bin" || "$src" -nt "$bin" || "$src_edit" -nt "$bin" ]]; then
    log "==> building $(rel "$bin")"
    g++ -std=c++23 -O2 -w -include cstdint -DTRY_DEBUG_EASTL_ALLOCATOR=0 "${abi_defs[@]}" \
        -I "$ROOT/engine_source/core/include" -I "$ROOT/engine_source/resources/include" \
        -I "$ROOT/engine_source/graphics/include" -I "$ROOT/engine_source/async/include" \
        -I "$ROOT/editor/terrain/include" \
        -I "$eastl_include" -I "$eabase_include" -I "$bc_include" \
        "$src" "$eastl_hashtable" "${libs[@]}" -o "$bin" -lpthread
fi

exec "$bin"
