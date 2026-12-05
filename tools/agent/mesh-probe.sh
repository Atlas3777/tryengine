#!/usr/bin/env bash
# Re-read every committed editor primitive mesh through the real `MeshBinary::Unpack` and
# check its header, bounds, index range and triangle winding. No editor, no GPU.
#
#   tools/agent/mesh-probe.sh
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/env.sh"

ensure_tmp
need_tool g++

libs=()
abi_defs=()
for dir in "$RELEASE_DIR" "$DEBUG_DIR"; do
    resources="$dir/engine_source/resources/libengine_resources.a"
    core="$dir/engine_source/core/libengine_core.a"
    if [[ -f "$resources" && -f "$core" ]]; then
        libs=("$resources" "$core")
        [[ "$dir" == "$RELEASE_DIR" ]] && abi_defs=(-DNDEBUG)
        break
    fi
done
[[ ${#libs[@]} -gt 0 ]] || die "engine_resources/engine_core not found: run tools/agent/build.sh editor first"

eastl_include="$(echo "$ROOT"/3rdparty/eastl/*/include)"
eabase_include="$(echo "$ROOT"/3rdparty/eabase/*/include/Common)"

src="$ROOT/tools/mesh_probe.cpp"
bin="$TMP_DIR/mesh-probe"

if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
    log "==> building $(rel "$bin")"
    g++ -std=c++23 -O2 -w "${abi_defs[@]}" \
        -I "$ROOT/engine_source/core/include" -I "$ROOT/engine_source/resources/include" \
        -I "$eastl_include" -I "$eabase_include" \
        "$src" "${libs[@]}" -o "$bin" -lpthread
fi

mapfile -t meshes < <(find "$ROOT/editor/assets/meshes" -maxdepth 1 -name '*.mesh' | sort)
[[ ${#meshes[@]} -gt 0 ]] || die "no meshes under editor/assets/meshes"

exec "$bin" "${meshes[@]}"
