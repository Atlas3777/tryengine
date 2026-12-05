#!/usr/bin/env bash
# Headless probe for the physics raycast API.
#
#   tools/agent/raycast-probe.sh
#
# Builds a tiny Jolt world through the real PhysicsWorld system and runs a daslang script
# against the native tryPhysics extern, so a pass means the query, the sensor/ignore filters
# and the RaycastHit binding all work without a window, a GPU or the editor. The facade in
# `tryengine/physics/Physics` is compiled by the daslang gate; this probe covers the layer under it.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/env.sh"

need_tool g++
DAS_ROOT="$(dirname "$(dirname "$DASLANG")")"

libs=()
abi_defs=()
for dir in "$RELEASE_DIR" "$DEBUG_DIR"; do
    core="$dir/engine_source/core/libengine_core.a"
    physics="$dir/engine_source/physics/libengine_physics.a"
    eastl="$dir/_deps/eastl-build/libEASTL.a"
    jolt="$dir/_deps/joltphysics-build/libJolt.a"
    if [[ -f "$core" && -f "$physics" && -f "$eastl" && -f "$jolt" ]]; then
        libs=("$physics" "$core" "$eastl" "$jolt")
        # core::Error carries a debug-only member, so the probe must match the libraries'
        # NDEBUG or the std::expected error object is read through the wrong layout.
        [[ "$dir" == "$RELEASE_DIR" ]] && abi_defs=(-DNDEBUG)
        break
    fi
done
[[ ${#libs[@]} -gt 0 ]] || die "engine_physics/engine_core/libEASTL/libJolt not found: run tools/agent/build.sh editor first"

eastl_include="$(echo "$ROOT"/3rdparty/eastl/*/include)"
eabase_include="$(echo "$ROOT"/3rdparty/eabase/*/include/Common)"
src="$ROOT/tools/raycast_probe.cpp"
bin="$TMP_DIR/raycast-probe"

ensure_tmp
rebuild=0
if [[ ! -x "$bin" ]]; then
    rebuild=1
else
    for dep in "$src" "${libs[@]}"; do
        if [[ "$dep" -nt "$bin" ]]; then
            rebuild=1
            break
        fi
    done
fi
if (( rebuild )); then
    log "==> building $(rel "$bin")"
    g++ -std=c++23 -O2 -w -fno-rtti -fno-exceptions -DTRY_DEBUG_EASTL_ALLOCATOR=0 "${abi_defs[@]}" \
        -DDAS_ROOT_DIR="\"$DAS_ROOT\"" \
        -I "$ROOT/engine_source/core/include" -I "$ROOT/engine_source/physics/include" \
        -I "$eastl_include" -I "$eabase_include" -I "$DAS_ROOT/include" \
        "$src" "${libs[@]}" \
        -L"$DAS_ROOT/lib" -llibDaScriptDyn -llibDaScriptDyn_runtime -Wl,-rpath,"$DAS_ROOT/lib" \
        -o "$bin" -lpthread -ldl
fi

script="$TMP_DIR/raycast-probe.das"
cat >"$script" <<'DAS'
options gen2
options relaxed_assign = false

require math
require tryPhysics

var g_ok = false

def private Near(a : float3; b : float3) : bool {
    return abs(a.x - b.x) < 1.0e-3f && abs(a.y - b.y) < 1.0e-3f && abs(a.z - b.z) < 1.0e-3f
}

def private BodyForEntity(entity : uint64) : uint64 {
    for (i in range(PhysicsBodyCount())) {
        let body = PhysicsBodyAt(i)
        if (PhysicsBodyEntity(body) == entity) {
            return body
        }
    }
    return 0ul
}

[export]
def ProbeCheck() {
    let box = BodyForEntity(4369ul)
    let sensor = BodyForEntity(8738ul)
    var hit = RaycastHit()

    // Closest hit: the static box at the origin is entered at x = -1 from the ray at x = -10.
    let box_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), 100.0f, 0ul, false, hit)
    let point_ok = Near(hit.point, float3(-1.0f, 0.0f, 0.0f))
    let normal_ok = Near(hit.normal, float3(-1.0f, 0.0f, 0.0f))
    let distance_ok = abs(hit.distance - 9.0f) < 1.0e-3f
    let box_ok = box_cast && box != 0ul && hit.hit && hit.body == box && hit.entity == 4369ul && point_ok && normal_ok && distance_ok
    if (!box_ok) {
        print("FAIL: the closest hit is wrong\n")
    }

    // A miss resets the whole result, not only the flag, so callers can reuse one `hit`.
    let miss_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(0.0f, 0.0f, 1.0f), 100.0f, 0ul, false, hit)
    let miss_ok = !miss_cast && !hit.hit && hit.body == 0ul && hit.entity == 0ul && hit.distance == 0.0f
    if (!miss_ok) {
        print("FAIL: a miss did not reset the hit\n")
    }

    // A trigger volume is skipped unless the caller asks for sensors.
    let sensor_skip = PhysicsRaycast(float3(-10.0f, 3.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), 100.0f, 0ul, false, hit)
    let sensor_skip_ok = !sensor_skip
    if (!sensor_skip_ok) {
        print("FAIL: the ray stopped on a sensor\n")
    }
    let sensor_cast = PhysicsRaycast(float3(-10.0f, 3.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), 100.0f, 0ul, true, hit)
    let sensor_ok = sensor_cast && hit.body == sensor && abs(hit.distance - 9.0f) < 1.0e-3f
    if (!sensor_ok) {
        print("FAIL: hit_sensors did not report the sensor\n")
    }

    // The ignored body is invisible, so the ray goes through it and hits nothing.
    let ignore_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), 100.0f, box, false, hit)
    let ignore_ok = !ignore_cast
    if (!ignore_ok) {
        print("FAIL: the ignored body was still hit\n")
    }

    // Direction is a direction, not a length: a doubled vector still reaches 9 units.
    let scaled_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(2.0f, 0.0f, 0.0f), 100.0f, 0ul, false, hit)
    let scaled_ok = scaled_cast && abs(hit.distance - 9.0f) < 1.0e-3f
    if (!scaled_ok) {
        print("FAIL: a non-normalized direction changed the range\n")
    }

    // Degenerate inputs are misses, not hits at the origin.
    let zero_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(0.0f, 0.0f, 0.0f), 100.0f, 0ul, false, hit)
    let zero_ok = !zero_cast
    if (!zero_ok) {
        print("FAIL: a zero direction was accepted\n")
    }
    let range_cast = PhysicsRaycast(float3(-10.0f, 0.0f, 0.0f), float3(1.0f, 0.0f, 0.0f), -1.0f, 0ul, false, hit)
    let range_ok = !range_cast
    if (!range_ok) {
        print("FAIL: a negative distance was accepted\n")
    }

    g_ok = box_ok && miss_ok && sensor_skip_ok && sensor_ok && ignore_ok && scaled_ok && zero_ok && range_ok
    print("[PROBE] box={box_ok} miss={miss_ok} sensor_skip={sensor_skip_ok} sensor={sensor_ok} ignore={ignore_ok} scaled={scaled_ok} zero={zero_ok} range={range_ok}\n")
}

[export]
def ProbeOk() : bool {
    return g_ok
}
DAS

exec "$bin" "$script"
