# ecs2 — a chunked, type-keyed ECS (experiment)

> **Update: `ecs3` exists.** `../ecs3/` keeps this data model and puts the storage back on
> archetypes; measured migration is 75-110 ns (DECS: 333-453) and iteration is back at DECS
> level (0.51 dense / 0.30 sparse vs 1.46 / 3.28 here). The scattered-query gap this README
> describes as the price of masks was closed by compaction, not by a better intersection. Read
> `../ecs3/README.md` before deciding, and run every benchmark with `-jit-no-cache` — a stale
> JIT cache silently runs the interpreter.

Status: **prototype, not wired into the engine**. Nothing in `engine_source`, `editor` or
`game` references it. It exists to answer two questions with measurements instead of
opinions: what a DECS replacement looks like if components are plain typed structs, and what
that costs on the paths the engine actually runs.

```
experiments/ecs2/ecs2.das                    runtime: entity handles, columns, snapshots
experiments/ecs2/ecs2_macro.das              [ecs_component] annotation + ecs_query macro
experiments/ecs2/smoke.das                   behavior check (add/get/query/destroy)
experiments/ecs2/component_rules.das         128-byte component, multi-component query
experiments/ecs2/type_safety_negative.das    `//! expect: compile-error`
experiments/ecs2/bench.das                   ecs2 vs DECS, same workloads, both engines
```

`project.das_project` gained an `ecs2/` mapping so the standard gate resolves the module; that
is the only file outside this directory that changed.

Run everything from the repository root:

```bash
daslang -project project.das_project          experiments/ecs2/smoke.das
daslang -project project.das_project          experiments/ecs2/component_rules.das
daslang -project project.das_project -jit     experiments/ecs2/bench.das
daslang -project project.das_project          experiments/ecs2/type_safety_negative.das   # must fail
```

## Model

An entity is a 64-bit handle: slot index in the low 32 bits, generation in the high 32 bits,
wrapped in `typedef distinct Entity = uint64` so a raw `uint64` cannot be passed where a handle
is expected.

Every component **type** owns one column:

```
EcsColumn {
    data    : array<uint8>   // chunk * 64 * stride bytes, indexed by entity slot
    mask    : array<uint64>  // presence bits, one 64-bit word per chunk
    stride  : int            // sizeof(T)
    chunks  : int
    version : uint64         // bumped by every add/remove of this component
}
```

There is no archetype, no per-entity lookup table for components, and no string name on the
hot path. Entity slot → component value is `data[slot * stride]`, and presence is one bit.

### What this buys

* **Adding/removing a component is one memcpy and one bit flip.** The entity does not move,
  other components do not move, nothing is rehashed, no other entity is touched. This is the
  operation DECS pays a full archetype migration for, and the reason the StateScript design
  needs a structural-change barrier at all — that barrier is not needed here.
* **Iteration order is entity slot order**, which is stable across add/remove. DECS reorders
  entities on every removal (swap-remove inside an archetype); a rollback-and-resimulate
  pipeline cares about that.
* **A component is a struct, so a component has no size limit.** DECS' `ComponentValue.data`
  is `float4[4]` (64 bytes) and its `concept_assert` rejects anything bigger;
  `component_rules.das` stores a 128-byte struct.
* **A snapshot is bytes.** Components are POD (enforced at compile time), so saving the world
  is `data := ...` per column and restoring it is the same in reverse — no eraser/cloner/
  serializer callbacks, no archive walk. 100k entities: ~10 ns/entity save, ~3 ns/entity
  restore.
* **No garbage-collector participation from component memory.** POD components cannot hold a
  `string`, `array`, `table` or lambda, so the collector has nothing to trace inside a column
  and DECS' `gc_dummy` rooting trick disappears. Asset references become ids or C++ pointers,
  the same rule the renderer already uses for `mesh`/`material`.

### What it costs

* **Memory is dense per component, not per archetype.** A component present on 10% of the
  entities still allocates its chunk slots for all of them (chunk = 64 entities, so waste is
  bounded by the chunk, not by the world). Measured: 6.05 MB for 100k entities × 2.1
  components vs 19.69 MB for DECS on the same workload.
* **A sparse query scans the masks of the whole entity range.** DECS keeps a sparse component
  set in its own archetype, so it iterates only the matching entities; ecs2 filters 64 entities
  per mask word and pays for the scan. Measured below: this is ecs2's worst case.
* **All columns of a type are allocated up to the entity high-water mark.** Components that
  only exist on a handful of entities are cheap in mask memory (1 bit/slot - 8 bits/entity
  per component) but not in value memory.

## API

```das
[ecs_component] struct Position { x : float; y : float; z : float }
[ecs_component] struct Health   { hp : int }

let e = ecs_create()                     // slot allocated immediately, entity is alive
ecs_add(e, Position(x = 1.0, y = 2.0, z = 3.0))
ecs_add(e, Health(hp = 100))
ecs_set(e, Health(hp = 80))              // same bit, overwrite
ecs_has(type<Health>, e)                 // compile error when Health is not a component
ecs_get(type<Health>, e)                 // verify() when absent
ecs_get_or(type<Health>, e, Health(hp = 0))
ecs_remove(type<Health>, e)
ecs_is_alive(e)
ecs_destroy(e)
ecs_alive_count()
```

Queries are typed, and the block argument's constness decides read vs write:

```das
ecs_query() $(var p : Position; v : Velocity) {   // p is writable, v is const
    p.x += v.x
    p.y += v.y
    p.z += v.z
}
```

Hot loop by handle, hoisting the column out of the loop (no type-hash lookup per call):

```das
var cpos & = ecs_col(type<Position>)
for (i in range(n)) {
    var p = ecs_get_at(type<Position>, cpos, ents[i])
    p.x += 1.0
    ecs_set_at(cpos, ents[i], p)
}
```

Whole-world snapshot:

```das
var snap <- ecs_snapshot()   // bytes, one array per column
ecs_restore(snap)
```

`EcsColumn.version` and `g_ecs_world.version` are the hook for the reactive layer: a column
bumps on add/remove, the world bumps on any structural change. Per-field dirty tracking does
not exist yet — a query writes through a plain reference, so writes are invisible to the
version counters unless the writer bumps them (see Limitations).

## Type safety: how the compile-time check actually works

`[ecs_component]` generates, in the module that declares the struct, one overload per
component type:

```
ecs_col(type<T>) : EcsColumn&        ecs_add(e, v)      ecs_set(e, v)
ecs_has(type<T>, e)                  ecs_get(type<T>, e)
ecs_get_or(type<T>, e, default)      ecs_remove(type<T>, e)
ecs_get_at(type<T>, col, e)          ecs_set_at(col, e, v)
```

The type-erased runtime (`ecs2_column_of`, `ecs2_add`, ...) is a separate, `[unsafe_operation]`
layer; the typed overloads are the only supported way in. A type without the annotation has no
overload, so:

```
error[30341]: no matching functions or generics: ecs_get(NotAComponent, ecs2::Entity const&)
```

The annotation also enforces POD at compile time (`static_assert(typeinfo is_pod(...))`), so a
component holding a `string`/`array`/`table`/lambda fails at the declaration, not at runtime.

This replaces three DECS-side conventions that are easy to get wrong:

| DECS today | ecs2 |
| --- | --- |
| component is a named value `"hp"` | component is a type `Health` |
| `query() $(hp : int)` resolves `"hp"` at compile time but there is no check that `"hp"` was ever declared | a type that was never declared has no accessor to compile against |
| `%ecs` / `%ecs_template` annotations register names, `[DecsSerializable]` registers a writer, `EcsValidateRegistry` reports the mismatch at startup | the annotation generates the accessors; there is nothing to register and nothing to validate at startup |
| `[decs_template]` splits a struct into `T_field` components | the struct *is* the component; no field splitting |

## Macro notes (what was surprising, so the next person does not repeat it)

* A `qmacro`/`quote` block returned from a call macro must be released with
  `move_unquote_block`; otherwise the expansion is silently empty.
* `$b(array)` appends at the **end** of the enclosing block, not at its position. Every `$b` in
  this macro is the last statement of its block, and statement order lives in the arrays.
* Splicing a `qmacro` block with `move_unquote_block` produces a *nested scope*, so a
  declaration does not escape it. `push_block` flattens the statements into the target array.
* Names starting with `__` are reserved by the language.
* Generated variable declarations are built as AST (`ExprLet` + `Variable`), not with
  `qmacro(var ...)`: `$i` only works in expression/name positions, and a bare declaration is
  not an expression.
* A generated accessor must pass `type<T>` (a type expression), not its `type<T>` parameter,
  to the generic core: passing the parameter trips lint 30264 ("type expression result is
  used").
* Generics instantiate in the caller's module, so `rtti` has to be `require ... public` in the
  core module.
* `[structure_macro]` annotations are not visible in the module that declares them; the
  annotation lives in `ecs2_macro.das` and components live in other modules.

## Measurements

`bench.das`: 100k entities, 2 components each, every 10th entity gets a third, 20 iterations.
Both engines in one process, both reset before their phases. `-jit`, which is how the engine
runs scripts (median of three runs; the spread is a few percent, except DECS spawn which
varies with heap warm-up).

| workload | ecs2 | DECS | ecs2 / DECS |
| --- | --- | --- | --- |
| spawn 100k (2 comp + 10% third) | **62 ns/entity** | 472 ns/entity | 7.6x faster |
| iterate `pos+vel`, 2M entity-passes | 1.42 ns/entity | **0.55 ns/entity** | 2.6x slower |
| iterate `pos+vel+health`, 10% uniform | 3.66 ns/matched | **0.33 ns/matched** | 11x slower |
| the same, health clustered on slots 0..10k | 0.96 ns/matched | — | 3.8x slower |
| the same, health on 100 of 100k slots | 0.5 us/call | — | — |
| random access by handle (read+write vs DECS read) | **24.2 ns** | 85.2 ns (read only) | 3.5x faster |
| add a component to every entity | **17.6 ns** | 474 ns | 27x faster |
| remove a component from every entity | **15.0 ns** | 368 ns | 25x faster |
| destroy every entity | **16.5 ns** | 87 ns | 5.3x faster |
| whole-world snapshot / restore | 4-8 / 2.4-3.0 ns/entity | not comparable (archive walk) | — |
| heap after spawn | **6.05 MB** | 19.69 MB | 3.3x less |

Without JIT the ranking is the same, the gaps are smaller (interpreter overhead dominates):
spawn 634 vs 2804 ns, iterate 19.5 vs 7.8 ns, sparse 79.9 vs 5.0 ns, structural add 222 vs
2802 ns, destroy 234 vs 442 ns, and random access is a wash (465 vs 465 ns).

### Reading the numbers

* **DECS wins iteration, and it should.** An archetype is an already-intersected dense array.
  ecs2 derives the intersection per chunk (`mask & mask`) and then either runs a counted loop
  (full chunk) or scans bits. The full-chunk fast path is what got dense iteration from 3.4 to
  1.4 ns/entity; the builtin `ctz` (the language has one; the first version used a six-branch
  ladder) got the sparse path from 5.0 to 3.7.
* **The sparse gap is locality, not scanning.** The clustered and uniform phases run the same
  code over the same number of matches; the only difference is where the matched entities sit.
  Clustered is 0.96 ns/matched, uniform 3.66 — so ~72% of the uniform sparse cost is the
  working set of the matched subset (Position/Velocity touched through a 1.2 MB array with one
  hit every 10 slots). An archetype migrates those entities into a 240 KB dense block; nothing
  that only changes the *intersection* method can recover that.
* **Everything structural is 10-27x cheaper**, which is the point: the StateScript layer is
  explicitly designed to avoid archetype churn, so it gets little from DECS' iteration
  advantage and pays its structural cost. Add to that stable slot order and a memcpy snapshot.

## Optimisation ideas: what was measured

Each of these was either implemented and benchmarked or ruled out from the measured cost
breakdown; the numbers below are from this repository on 100k entities.

| idea | verdict |
| --- | --- |
| **1. Lead by the rarest column, dense slot list** | Implemented, measured, **reverted**. It needs a dense list *and* a sparse index per column, not just a counter. At 10% density it is **30% slower** than the mask scan (4.75 vs 3.66 ns/matched): the scan loads one mask word per 64 slots and serves ~6 hits from it, while the list probes every column's mask once per slot. At 0.1% (100 of 100k) it is a wash (both ~0.5 us/call, where the whole query is scan). The crossover is near `count < slots/64`, and even there the scan is a small part of the query. Costs measured: +6 ns per add, +7 ns per remove, +2.6 MB heap, and iteration order becomes dense-list order (swap-remove) instead of slot order. |
| **2. Summary bitmap over the masks** | Correct mechanism, wrong expectation. A summary bit can only skip a 4096-slot region when *every* 64-slot word in it is empty. Uniform 10% has a hit in every mask word, so **no region is skippable** and the summary adds a level of loads. It pays only for regionally empty data, and the measured 3.8x uniform-vs-clustered difference is body locality, not the scan the summary removes — so the ceiling here is the ~15% of a sparse query that is scanning. |
| **3. Per-chunk popcount** | Mostly redundant with the mask: "this column has nothing in this chunk" is exactly `mask[chunk] == 0`, one test on a word the query loads anyway. The real use is `count == 64` (skip one load and one AND) and per-chunk lead choice, both sub-5% on these numbers. |
| **4. Cached intersection mask per query** | As a *mask* it removes N-1 mask loads and the AND per word — that is the scan, ~15% of a sparse query, so up to ~10% end-to-end. "Proportional to the number of hits" needs a *list* of matching entities, which is idea 1 (measured 30% worse at 10%) plus per-add maintenance across every cached query that mentions the component. Maintenance is affordable (structural ops have 25x headroom) but it changes iteration order. |
| **5. Owning groups (EnTT)** | Confirmed as the only idea that closes the gap, and the clustered phase *is* its effect: the same query, same hit count, 0.96 instead of 3.66 ns/matched because the matched subset is compact. It reintroduces partial migration and gives up slot order — exactly the trade this design was built to avoid. |
| **6. Run-based iteration instead of per-bit ctz** | Does not touch either measured case. The dense path already runs a counted loop (a full chunk takes the no-bit-scan branch), and the sparse path is 10% fill where runs have length 1, so run detection is pure overhead. It helps mid-fill words (30-90%), which the bench does not have. |
| **7. Hot-loop cleanup: pointers, no bounds checks, no-alias** | Untested. The remaining dense gap is 0.87 ns/entity (1.42 vs 0.55); worth profiling, but it is a constant factor on a path where ecs2 is already close, not an architecture decision. |
| **8. Slot locality for batches** | Confirmed and partly already true: spawn allocates slots monotonically, so a spawn batch is contiguous; the free list is what scatters after destroys. Clustered-vs-uniform shows locality is worth ~3.8x, so keeping batches contiguous is a cheap, high-value rule. |
| **9. Adaptive strategy** | Right direction, wrong hook. Density is a runtime property of the column, not a declaration, so the decision belongs to a runtime threshold (measured crossover ~`slots/64`), not a `[ecs_component(dense)]` annotation. |
| **10. Parallel chunks** | Blocked before it is interesting: daslang contexts own their heaps and arrays cannot cross, so parallel iteration needs the column storage outside the script heap (or per-job copies), plus the structural barrier first. Determinism/rollback also constrains it. |

## Limitations

* **Structural changes during a query are not guarded.** `ecs_add` can grow a column
  (`resize`), which invalidates the query's typed view if the entity is past the column's
  allocation. Writes through `ecs_set`/`ecs_set_at` never grow and are safe. The next step is
  a structural command queue applied at a barrier (the StateScript spec asks for it anyway) or
  a `g_query_depth` panic so the mistake is loud instead of memory corruption.
* **A sparse query scans masks and touches the matched subset inside the full-size column.**
  Measured: at 10% uniform that costs 3.66 ns/matched vs 0.96 when the subset is compact, so the
  remaining gap to an archetype is the compaction, not the intersection (see the table above).
* **Reactivity is coarse**: column and world version counters only. Per-field or per-entity
  dirtiness needs either accessors instead of raw references or an explicit
  `ecs_mark_dirty<T>(e)`.
* **One global world** (`g_ecs_world`), like `decsState`. Multiple worlds would require passing
  the world into every generated accessor.
* **No scene/prefab integration**: no `ConfigFormat` writer, no Inspector schema, no
  `[DecsSerializable]` equivalent, no hot-reload hook. `ecs_snapshot`/`ecs_restore` is the
  serialization primitive; a document format would sit on top of it.
* **`ecs_destroy` is O(component types)** — it clears the entity's bit in every column.
* **Iteration order is slot order**, not creation order: destroyed slots are recycled, so a
  new entity can appear in the middle of an iteration range. Deterministic for a given
  operation sequence (what rollback needs), but not "creation order".

## Not verified

GUI, editor, `script_pak`, hot reload, and multi-threaded access: none of it was exercised.
The benchmark is single-threaded, JIT and interpreter only. No profiling zone was added (this
is not a shipped system yet).
