#!/usr/bin/env bash
# Check what the build sees in a content document, without launching the editor.
#
#   tools/agent/deps-probe.sh
#
# `tools/deps_probe.cpp` walks a scene and a prefab through the same
# `CollectSceneDependencies`/`CollectPrefabDependencies` the build uses and requires the walk to
# find the mesh of `ModelRender` and the animation artifact of `Skeleton`. A clip that the walk
# misses is not an error anywhere: the model simply ships without its clips and the rig finds
# nothing to play at runtime.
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
        # core::Error carries a debug-only member, so the probe must match the libraries'
        # NDEBUG or the std::expected error object is read through the wrong layout.
        [[ "$dir" == "$RELEASE_DIR" ]] && abi_defs=(-DNDEBUG)
        break
    fi
done
[[ ${#libs[@]} -gt 0 ]] || die "engine_resources/engine_core not found: run tools/agent/build.sh editor first"

eastl_include="$(echo "$ROOT"/3rdparty/eastl/*/include)"
eabase_include="$(echo "$ROOT"/3rdparty/eabase/*/include/Common)"

src="$ROOT/tools/deps_probe.cpp"
bin="$TMP_DIR/deps-probe"
# The probe instantiates EASTL containers directly (the registry holds hash maps), so the one
# EASTL object file those templates need comes along; the engine libraries already have theirs.
eastl_hashtable="$(echo "$ROOT"/3rdparty/eastl/*/source/hashtable.cpp)"

if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
    log "==> building $(rel "$bin")"
    g++ -std=c++23 -O2 -w -DTRY_DEBUG_EASTL_ALLOCATOR=0 "${abi_defs[@]}" \
        -I "$ROOT/engine_source/core/include" -I "$ROOT/engine_source/resources/include" \
        -I "$ROOT/engine_source/async/include" \
        -I "$eastl_include" -I "$eabase_include" \
        "$src" "$eastl_hashtable" "${libs[@]}" -o "$bin" -lpthread
fi

exec "$bin"
