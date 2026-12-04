options gen2
require ecs2/ecs2_macro
require daslib/decs_boost
require daslib/runtime_memory
require strings

//! ecs2 vs DECS on the same workloads. Both engines run in one process, each phase resets its
//! own world, so the comparison is per-phase, not cumulative.
//!
//! Run:
//!     daslang                 experiments/ecs2/bench.das
//!     daslang -jit            experiments/ecs2/bench.das
//!
//! The engine runs scripts under JIT, so the `-jit` numbers are the relevant ones; the
//! interpreter numbers are here to show that the ranking is not a JIT artifact.

// ---------------------------------------------------------------- components

// ecs2: the component is the struct type, and the type is the name.
[ecs_component]
struct Position { x : float; y : float; z : float }

[ecs_component]
struct Velocity { x : float; y : float; z : float }

[ecs_component]
struct Health { hp : int }

[ecs_component]
struct Host { script_id : uint; frame : uint }

[ecs_component]
struct Burning { ticks : int }

// DECS: a component is a named value, so the name lives in the query, not in the type.
// The same three components for DECS are `pos : float3`, `vel : float3`, `hp : int`.

// ---------------------------------------------------------------- harness

let ENTITIES = 100_000
let HEALTH_EVERY = 10
let ITERATIONS = 20
let HOSTS = 10_000
let CHURN = 1_000

var g_start : int64
var g_ecs_first : Entity
var g_decs_first : EntityId

def private tic() {
    g_start = ref_time_ticks()
}

def private toc() : int64 {
    return get_time_nsec(g_start)
}

def private report(title : string; ns : int64; ops : int64) {
    let ms = double(ns) / 1000000.0lf
    let per = ops > 0 ? double(ns) / double(ops) : 0.0lf
    print("{title}\n    {ms:.2f} ms total, {per:.2f} ns/op ({ops} ops)\n")
}

def private report_memory(title : string) {
    let mem = context_memory()
    print("    heap used {double(mem.heap_used) / 1048576.0lf:.2f} MB, reserved {double(mem.heap_reserved) / 1048576.0lf:.2f} MB\n")
}

// ---------------------------------------------------------------- ecs2 phases

def private bench_ecs2_spawn(var ents : array<Entity>) {
    ecs_reset()
    ents |> resize(ENTITIES)
    tic()
    for (i in range(ENTITIES)) {
        let e = ecs_create()
        ecs_add(e, Position(x = float(i), y = 0.0, z = 0.0))
        ecs_add(e, Velocity(x = 1.0, y = 0.25, z = 0.5))
        if (i % HEALTH_EVERY == 0) {
            ecs_add(e, Health(hp = 100))
        }
        ents[i] = e
    }
    let ns = toc()
    g_ecs_first = ents[0]
    print("ecs2 spawn ({ENTITIES} entities, 2 components + 10% health)\n")
    report("  create + add", ns, int64(ENTITIES))
    report_memory("  memory")
}

def private bench_ecs2_iterate() {
    tic()
    for (k in range(ITERATIONS)) {
        ecs_query() $(var p : Position; v : Velocity) {
            p.x += v.x
            p.y += v.y
            p.z += v.z
        }
    }
    let ns = toc()
    print("ecs2 iterate pos+vel ({ENTITIES} x {ITERATIONS})\n")
    report("  query", ns, int64(ENTITIES) * int64(ITERATIONS))

    tic()
    for (k in range(ITERATIONS)) {
        ecs_query() $(var p : Position; v : Velocity; hp : Health) {
            p.x += v.x * 0.5
        }
    }
    let ns3 = toc()
    print("ecs2 iterate pos+vel+health ({ENTITIES / HEALTH_EVERY} matched x {ITERATIONS})\n")
    report("  query (sparse 10%)", ns3, int64(ENTITIES / HEALTH_EVERY) * int64(ITERATIONS))

    // A running query must have moved entity 0 by ITERATIONS * vel.x.
    let sample = ecs_get(type<Position>, g_ecs_first).x
    print("  sample pos.x = {sample:.1f} (expected {float(ITERATIONS) + 0.5 * float(ITERATIONS / 10):.1f})\n")
}

def private bench_ecs2_spawn_clustered(var ents : array<Entity>) {
    //! Same world, but the sparse component sits on contiguous slots (first 10k) instead of
    //! every 10th slot: this is what the summary-bitmap idea (2) is supposed to exploit.
    ecs_reset()
    ents |> resize(ENTITIES)
    for (i in range(ENTITIES)) {
        let e = ecs_create()
        ecs_add(e, Position(x = float(i), y = 0.0, z = 0.0))
        ecs_add(e, Velocity(x = 1.0, y = 0.25, z = 0.5))
        if (i < ENTITIES / HEALTH_EVERY) {
            ecs_add(e, Health(hp = 100))
        }
        ents[i] = e
    }
}

def private bench_ecs2_sparse_clustered() {
    tic()
    for (k in range(ITERATIONS)) {
        ecs_query() $(var p : Position; v : Velocity; hp : Health) {
            p.x += v.x * 0.5
        }
    }
    let ns = toc()
    print("ecs2 iterate pos+vel+health, clustered on first 10k slots ({ENTITIES / HEALTH_EVERY} x {ITERATIONS})\n")
    report("  query (sparse, clustered)", ns, int64(ENTITIES / HEALTH_EVERY) * int64(ITERATIONS))
}

def private bench_ecs2_spawn_very_sparse(var ents : array<Entity>) {
    //! 100 entities out of 100k carry the sparse component: the case where a dense slot list
    //! should beat a mask scan.
    ecs_reset()
    ents |> resize(ENTITIES)
    for (i in range(ENTITIES)) {
        let e = ecs_create()
        ecs_add(e, Position(x = float(i), y = 0.0, z = 0.0))
        ecs_add(e, Velocity(x = 1.0, y = 0.25, z = 0.5))
        if (i < 100) {
            ecs_add(e, Health(hp = 100))
        }
        ents[i] = e
    }
}

def private bench_ecs2_very_sparse() {
    tic()
    for (k in range(ITERATIONS)) {
        ecs_query() $(var p : Position; v : Velocity; hp : Health) {
            p.x += v.x * 0.5
        }
    }
    let ns = toc()
    print("ecs2 iterate pos+vel+health, 100 of 100k slots\n")
    report("  query (very sparse)", ns, 100 * int64(ITERATIONS))
}

def private bench_ecs2_access(var ents : array<Entity>) {
    var cpos & = ecs_col(type<Position>)
    tic()
    for (k in range(4)) {
        for (i in range(ENTITIES)) {
            let e = ents[(i * 7919) % ENTITIES]
            var p = ecs_get_at(type<Position>, cpos, e)
            p.x += 1.0
            ecs_set_at(cpos, e, p)
        }
    }
    let ns = toc()
    print("ecs2 random access by handle ({ENTITIES} x 4)\n")
    report("  get_at + set_at", ns, int64(ENTITIES) * 4)

    tic()
    for (k in range(4)) {
        for (i in range(ENTITIES)) {
            let e = ents[(i * 7919) % ENTITIES]
            let hp = ecs_get_or(type<Health>, e, Health(hp = 0)).hp
            if (hp < 0) {
                print("unreachable\n")
            }
        }
    }
    let ns2 = toc()
    print("ecs2 get_or by handle, type-hash lookup per call ({ENTITIES} x 4)\n")
    report("  ecs_get_or", ns2, int64(ENTITIES) * 4)
}

def private bench_ecs2_structural(var ents : array<Entity>) {
    tic()
    for (i in range(ENTITIES)) {
        ecs_add(ents[i], Health(hp = 50))
    }
    let nsAdd = toc()
    print("ecs2 add component to every entity\n")
    report("  ecs_add (bit + memcpy)", nsAdd, int64(ENTITIES))

    tic()
    for (i in range(ENTITIES)) {
        ecs_remove(type<Health>, ents[i])
    }
    let nsRemove = toc()
    print("ecs2 remove component from every entity\n")
    report("  ecs_remove (bit clear)", nsRemove, int64(ENTITIES))
}

def private bench_ecs2_snapshot() {
    tic()
    var snap <- ecs_snapshot()
    let nsSave = toc()
    tic()
    ecs_restore(snap)
    let nsRestore = toc()
    print("ecs2 whole-world snapshot (POD bytes)\n")
    report("  ecs_snapshot", nsSave, int64(ENTITIES))
    report("  ecs_restore", nsRestore, int64(ENTITIES))
    print("  snapshot heap {double(context_memory().heap_used) / 1048576.0lf:.2f} MB\n")
    delete snap
}

def private bench_ecs2_destroy(var ents : array<Entity>) {
    tic()
    for (i in range(ENTITIES)) {
        ecs_destroy(ents[i])
    }
    let ns = toc()
    print("ecs2 destroy every entity\n")
    report("  ecs_destroy", ns, int64(ENTITIES))
}

def private bench_ecs2_hosts(var hosts : array<Entity>) {
    //! 10k scripted entities out of 100k: the loop the script layer runs every frame.
    ecs_reset()
    hosts |> resize(HOSTS)
    for (i in range(ENTITIES)) {
        let e = ecs_create()
        ecs_add(e, Position(x = float(i), y = 0.0, z = 0.0))
        ecs_add(e, Velocity(x = 1.0, y = 0.0, z = 0.0))
        if (i < HOSTS) {
            ecs_add(e, Host(script_id = uint(i), frame = 0u))
            ecs_add(e, Health(hp = 100))
            hosts[i] = e
        }
    }
    print("ecs2 script host: {HOSTS} hosts on {ENTITIES} entities\n")
    var chost & = ecs_col(type<Host>)
    var cpos & = ecs_col(type<Position>)
    tic()
    for (k in range(ITERATIONS)) {
        for (i in range(HOSTS)) {
            let e = hosts[i]
            var h = ecs_get_at(type<Host>, chost, e)
            h.frame += 1u
            ecs_set_at(chost, e, h)
            var p = ecs_get_at(type<Position>, cpos, e)
            p.x += 1.0
            ecs_set_at(cpos, e, p)
        }
    }
    let ns = toc()
    report("  hosts by handle (get_at + set_at)", ns, int64(HOSTS) * int64(ITERATIONS))

    tic()
    for (k in range(ITERATIONS)) {
        ecs_query() $(var h : Host; var p : Position) {
            h.frame += 1u
            p.x += 1.0
        }
    }
    let nsQ = toc()
    report("  hosts by query (no eid)", nsQ, int64(HOSTS) * int64(ITERATIONS))

    tic()
    for (k in range(ITERATIONS)) {
        for (i in range(CHURN)) {
            ecs_add(hosts[i], Burning(ticks = 3))
            ecs_remove(type<Burning>, hosts[i])
        }
    }
    let nsChurn = toc()
    report("  structural churn (1% of hosts, add+remove)", nsChurn, int64(CHURN) * 2l * int64(ITERATIONS))
}

// ---------------------------------------------------------------- DECS phases

def private bench_decs_spawn(var ents : array<EntityId>) {
    restart()
    ents |> resize(ENTITIES)
    tic()
    for (i in range(ENTITIES)) {
        ents[i] = create_entity() @(eid, cmp) {
            cmp.pos := float3(float(i), 0.0, 0.0)
            cmp.vel := float3(1.0, 0.25, 0.5)
            if (i % HEALTH_EVERY == 0) {
                cmp.hp := 100
            }
        }
    }
    commit()
    let ns = toc()
    g_decs_first = ents[0]
    print("decs spawn ({ENTITIES} entities, 2 components + 10% hp)\n")
    report("  create_entity + commit", ns, int64(ENTITIES))
    report_memory("  memory")
}

def private bench_decs_iterate() {
    tic()
    for (k in range(ITERATIONS)) {
        query() $(var pos : float3; vel : float3) {
            pos.x += vel.x
            pos.y += vel.y
            pos.z += vel.z
        }
    }
    let ns = toc()
    print("decs iterate pos+vel ({ENTITIES} x {ITERATIONS})\n")
    report("  query", ns, int64(ENTITIES) * int64(ITERATIONS))

    tic()
    for (k in range(ITERATIONS)) {
        query() $(var pos : float3; vel : float3; hp : int) {
            pos.x += vel.x * 0.5
        }
    }
    let ns3 = toc()
    print("decs iterate pos+vel+hp ({ENTITIES / HEALTH_EVERY} matched x {ITERATIONS})\n")
    report("  query (sparse 10%)", ns3, int64(ENTITIES / HEALTH_EVERY) * int64(ITERATIONS))

    let sample = get_component(g_decs_first, "pos", float3())
    print("  sample pos.x = {sample.x:.1f} (expected {float(ITERATIONS) + 0.5 * float(ITERATIONS / 10):.1f})\n")
}

def private bench_decs_access(var ents : array<EntityId>) {
    tic()
    for (k in range(4)) {
        for (i in range(ENTITIES)) {
            let e = ents[(i * 7919) % ENTITIES]
            var p = get_component(e, "pos", float3())
            p.x += 1.0
            // DECS has no per-entity write that avoids the component map, so the read is the
            // comparable operation; the write side is the structural phase below.
            if (p.x < -1.0) {
                print("unreachable\n")
            }
        }
    }
    let ns = toc()
    print("decs random read by handle ({ENTITIES} x 4)\n")
    report("  get_component", ns, int64(ENTITIES) * 4)
}

def private bench_decs_structural(var ents : array<EntityId>) {
    tic()
    for (i in range(ENTITIES)) {
        update_entity(ents[i]) @(eid, cmp) {
            cmp.hp := 50
        }
    }
    commit()
    let nsAdd = toc()
    print("decs add a component to every entity (archetype migration)\n")
    report("  update_entity + commit", nsAdd, int64(ENTITIES))

    tic()
    for (i in range(ENTITIES)) {
        update_entity(ents[i]) @(eid, cmp) {
            remove(cmp, "hp")
        }
    }
    commit()
    let nsRemove = toc()
    print("decs remove a component from every entity\n")
    report("  update_entity + commit", nsRemove, int64(ENTITIES))
}

def private bench_decs_destroy(var ents : array<EntityId>) {
    tic()
    for (i in range(ENTITIES)) {
        delete_entity(ents[i])
    }
    commit()
    let ns = toc()
    print("decs destroy every entity\n")
    report("  delete_entity + commit", ns, int64(ENTITIES))
}

// ---------------------------------------------------------------- main

[export]
def main() {
    print("=== entities: {ENTITIES}, iterations: {ITERATIONS}, health every {HEALTH_EVERY} ===\n\n")

    var eents : array<Entity>
    var dents : array<EntityId>

    bench_ecs2_spawn(eents)
    print("\n")
    bench_ecs2_iterate()
    print("\n")
    bench_ecs2_spawn_clustered(eents)
    bench_ecs2_sparse_clustered()
    print("\n")
    bench_ecs2_spawn_very_sparse(eents)
    bench_ecs2_very_sparse()
    print("\n")
    bench_ecs2_access(eents)
    print("\n")
    bench_ecs2_spawn(eents)
    bench_ecs2_structural(eents)
    print("\n")
    bench_ecs2_snapshot()
    print("\n")
    bench_ecs2_destroy(eents)
    print("\n")
    var hents : array<Entity>
    bench_ecs2_hosts(hents)
    print("\n")

    bench_decs_spawn(dents)
    print("\n")
    bench_decs_iterate()
    print("\n")
    bench_decs_access(dents)
    print("\n")
    bench_decs_structural(dents)
    print("\n")
    bench_decs_destroy(dents)
    print("\n")

    print("done\n")
}
