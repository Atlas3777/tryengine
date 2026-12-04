options gen2
options no_aot
options relaxed_assign = false

module ecs4 shared public

//! Typed archetype ECS for tryengine (experiment, not wired into the engine).
//!
//! The point of ecs4 is to separate two decisions that ecs2 merged: the *data model* (typed
//! POD components, compile-time component set, safe handles, memcpy snapshots) and the
//! *storage model*. ecs4 keeps the data model and goes back to archetypes:
//!
//!     EcsArchetype { types : array<uint64>; columns : array<EcsColumn>; entities : array<uint>; size }
//!     EcsColumn    { hash; stride; data : array<uint8> }             // rows 0..size, no holes
//!
//! Entities with the same component set share an archetype and are stored densely in it.
//! A component is addressed by *type hash* (never by name), and a query resolves the column
//! index once per archetype, so the per-entity loop is a counted loop over parallel byte
//! arrays -- no mask, no bit scan, no per-entity lookup.
//!
//! The price is migration: adding or removing a component moves the entity into another
//! archetype, which is `N` memcpys of `stride` bytes plus a swap-remove. That is the number
//! this experiment exists to measure.
//!
//! Differences from DECS that are *not* about archetypes and are kept: components are POD
//! structs with a compile-time accessor set, there is no `ComponentValue`, no `CTypeInfo` per
//! component per archetype, no 64-byte ceiling, no string names, no eraser/cloner/GC
//! callbacks, and a snapshot is a byte copy.

require daslib/rtti public
require daslib/typemacro_boost
require daslib/algorithm
require strings
require daslib/strings_boost

// ---------------------------------------------------------------- entity handle

typedef distinct Entity = uint64
//! Entity handle: slot index in the low 32 bits, generation in the high 32 bits.

let public ECS_NULL_ENTITY : Entity = Entity(0ul)

def public ecs_entity_index(e : Entity) : uint {
    //! Slot index of a handle (no liveness check).
    return uint(*e & uint64(0xFFFF_FFFF))
}

def public ecs_entity_generation(e : Entity) : uint {
    //! Generation of a handle (no liveness check).
    return uint(*e >> 32ul)
}

def private make_entity(index : uint; generation : uint) : Entity {
    return Entity(uint64(index) | (uint64(generation) << 32ul))
}

// ---------------------------------------------------------------- storage

struct public EcsColumn {
    //! One component of one archetype: rows 0..size, `stride` bytes each.
    hash   : uint64
    stride : int
    data   : array<uint8>
}

struct public EcsArchetype {
    //! One component set. `columns` is parallel to `types`, both sorted by hash.
    key      : uint64
    types    : array<uint64>
    columns  : array<EcsColumn>
    entities : array<uint>   //! slot per row, needed to patch the moved entity on swap-remove
    size     : int
}

struct public EcsEntityInfo {
    //! Where an entity lives.
    generation : uint
    archetype  : int    //! index in `archetypes`
    row        : int    //! row in that archetype
}

struct public EcsQueryEntry {
    //! Cached list of archetypes matching one query.
    req        : array<uint64>
    archetypes : array<int>
}

struct public EcsPending {
    //! One queued structural change, applied by `ecs_commit` at the frame's barrier.
    kind   : uint8    //! 0 = add component, 1 = remove component, 2 = destroy, 3 = add pair, 4 = remove pair
    entity : uint64
    hash   : uint64
    rel    : uint64
    target : uint64
    stride : int
    data_at : int     //! byte offset in `pending_data` for an added value
}

let public ECS_CMD_ADD = 0
let public ECS_CMD_REMOVE = 1
let public ECS_CMD_DESTROY = 2
let public ECS_CMD_PAIR_ADD = 3
let public ECS_CMD_PAIR_REMOVE = 4

struct public EcsWorld {
    generations      : array<uint>
    free_indices     : array<uint>
    high_water       : int
    alive            : int
    archetypes       : array<EcsArchetype?>   //! heap owned, so references stay valid
    archetype_lookup : table<uint64; int>     //! key -> 1-based index
    entity_lookup    : array<EcsEntityInfo>
    queries          : array<EcsQueryEntry?>  //! heap owned query caches
    query_lookup     : table<uint64; int>     //! query key -> 1-based index
    empty_idx        : int                    //! cached index of the empty archetype, -1 before first use
    scratch_h        : array<uint64>          //! reused component-hash scratch (locals are not freed)
    scratch_s        : array<int>             //! reused stride scratch
    pending          : array<EcsPending>      //! structural queue, see `ecs_commit`
    pending_data     : array<uint8>
    in_pass          : int                    //! >0 while a pass iterates; immediate changes are refused
    generation       : uint64
    version          : uint64
}

var public g_ecs4 : EcsWorld

//! Observers used by layers on top of ecs4 (ecs4 relationship pairs keep a pair -> archetype
//! index that must learn about every archetype, including ones created by a migration).
var g_archetype_observers : array<lambda<(idx : int) : void>>
var g_reset_observers : array<lambda<() : void>>
var g_barrier_hooks : array<lambda<() : void>>

def public ecs4_on_archetype(fn : lambda<(idx : int) : void>) {
    g_archetype_observers |> push(fn)
}

def public ecs4_on_reset(fn : lambda<() : void>) {
    g_reset_observers |> push(fn)
}

def public RegisterBarrierHook(fn : lambda<() : void>) {
    //! Called after every successful structural commit, in registration order.
    g_barrier_hooks |> push(fn)
}

// ---------------------------------------------------------------- component changes
//
// A write marks `(entity, component)` dirty only when a script subscribed with [on_change].
// The dirty set is coalesced and dispatched on the barrier, after structural and pair changes.

struct DirtyComponent {
    eid  : Entity
    hash : uint64
}

struct ComponentHandlerRecord {
    //! A script method subscribed to changes of one component.
    hash   : uint64
    script : uint64
    fn     : lambda<(eid : Entity) : void>
}

var g_component_handlers : table<uint64; array<ComponentHandlerRecord>>
var g_dirty_components : array<DirtyComponent>
var g_dirty_seen : table<uint64; bool>

def private DirtyKey(eid : Entity; hash : uint64) : uint64 {
    var h = 0xcbf2_9ce4_8422_2325ul
    h = (h ^ uint64(*eid)) * 0x0000_0100_0000_01b3ul
    h = (h ^ hash) * 0x0000_0100_0000_01b3ul
    return h
}

struct public ComponentWatch {
    //! Scope guard: records the old value, compares on exit and marks a real change.
    eid    : Entity
    hash   : uint64
    oldp   : void?
    newp   : void?
    stride : int
    active : bool
    def finalize {
        if (!active || oldp == null || newp == null) return
        var same = false
        unsafe {
            same = memcmp(oldp, newp, stride) == 0
        }
        if (!same) {
            MarkChanged(eid, hash)
        }
    }
}

[unsafe_operation]
def public WatchComponent(eid : Entity; hash : uint64; oldp : void?; newp : void?; stride : int;
                          active : bool) : ComponentWatch {
    if (active && oldp != null && newp != null) {
        unsafe {
            memcpy(oldp, newp, stride)
        }
    }
    return <- ComponentWatch(eid = eid, hash = hash, oldp = oldp, newp = newp, stride = stride, active = active)
}

def public MarkChanged(eid : Entity; hash : uint64) {
    //! Called by every write path; a no-op when nothing subscribes to this component.
    if (!key_exists(g_component_handlers, hash)) return
    let key = DirtyKey(eid, hash)
    if (g_dirty_seen?[key] ?? false) return
    g_dirty_seen[key] = true
    g_dirty_components |> push(DirtyComponent(eid = eid, hash = hash))
}

def public RegisterComponentHandler(hash : uint64; script : uint64; fn : lambda<(eid : Entity) : void>) {
    //! Called from the generated [init] of every [on_change] method.
    unsafe {
        var list & = g_component_handlers[hash]
        list |> push(ComponentHandlerRecord(hash = hash, script = script, fn = fn))
    }
}

// ---------------------------------------------------------------- world lifetime

def public ecs_reset() {
    //! Frees every archetype and entity. Hoisted references become invalid.
    for (a in g_ecs4.archetypes) {
        if (a != null) {
            unsafe { delete a }
        }
    }
    clear(g_ecs4.archetypes)
    clear(g_ecs4.archetype_lookup)
    clear(g_ecs4.entity_lookup)
    clear(g_ecs4.generations)
    clear(g_ecs4.free_indices)
    for (q in g_ecs4.queries) {
        if (q != null) {
            unsafe { delete q }
        }
    }
    clear(g_ecs4.queries)
    clear(g_ecs4.query_lookup)
    clear(g_ecs4.pending)
    clear(g_ecs4.pending_data)
    g_ecs4.in_pass = 0
    g_ecs4.high_water = 0
    g_ecs4.alive = 0
    g_ecs4.empty_idx = -1
    g_ecs4.generation += 1ul
    g_ecs4.version += 1ul
    for (f in g_reset_observers) {
        f |> invoke()
    }
}

def public ecs_alive_count() : int {
    return g_ecs4.alive
}

def public ecs_archetype_count() : int {
    return length(g_ecs4.archetypes)
}

def public ecs_component_count() : int {
    //! Number of component types in use (union over archetypes).
    var seen : array<uint64>
    for (a in g_ecs4.archetypes) {
        if (a == null) continue
        unsafe {
            var arch & = *a
            for (t in arch.types) {
                var have = false
                for (s2 in seen) {
                    if (s2 == t) {
                        have = true
                        break
                    }
                }
                if (!have) { seen |> push(t) }
            }
        }
    }
    return length(seen)
}

// ---------------------------------------------------------------- archetypes

let public ECS4_SYNTHETIC_BIT : uint64 = 0x8000_0000_0000_0000ul
//! Component hashes never use the top bit, so a caller can build synthetic ids (relationship
//! pairs) that cannot collide with a real component type.

def public ecs4_hash(t : type<auto(TT)>) : uint64 {
    //! Type hash used as the component identity. The top bit is reserved for synthetic ids.
    return uint64(typeinfo rtti_typeinfo(type<TT -const>).hash) & 0x7FFF_FFFF_FFFF_FFFFul
}

def private key_hash(var hashes : array<uint64>) : uint64 {
    //! Order-independent by construction: `hashes` is always sorted before this is called.
    var h = 0xcbf2_9ce4_8422_2325ul
    for (t in hashes) {
        h = (h ^ t) * 0x0000_0100_0000_01b3ul
    }
    return h ^ uint64(length(hashes))
}

def public ecs4_archetype(idx : int) : EcsArchetype& {
    //! Archetype by index. Heap objects keep the reference valid across archetype creation.
    unsafe {
        return <- *(g_ecs4.archetypes[idx])
    }
}

def public ecs4_column_index(var arch : EcsArchetype; hash : uint64) : int {
    //! Column index of a component in an archetype, -1 when absent (linear: sets are small).
    for (i in range(length(arch.types))) {
        let t = arch.types[i]
        if (t == hash) return i
        if (t > hash) return -1
    }
    return -1
}

def private archetype_register(var arch : EcsArchetype?) : int {
    //! Appends a freshly built archetype, teaches every cached query about it, returns its index.
    let idx = length(g_ecs4.archetypes)
    g_ecs4.archetypes |> push(arch)
    unsafe {
        var a & = *arch
        g_ecs4.archetype_lookup[a.key] = idx + 1
        for (q in g_ecs4.queries) {
            if (q == null) continue
            var ok = true
            for (rt in q.req) {
                if (ecs4_column_index(a, rt) < 0) {
                    ok = false
                    break
                }
            }
            if (ok) {
                q.archetypes |> push(idx)
            }
        }
    }
    g_ecs4.version += 1ul
    for (f in g_archetype_observers) {
        f |> invoke(idx)
    }
    return idx
}

def private archetype_make(var hashes : array<uint64>; var strides : array<int>) : int {
    //! Finds or creates the archetype for a sorted component set.
    let key = key_hash(hashes)
    let found = g_ecs4.archetype_lookup?[key] ?? 0
    if (found != 0) {
        return found - 1
    }
    var arch <- new EcsArchetype(key = key)
    for (h, s in hashes, strides) {
        arch.types |> push(h)
        // a component that already has subscribers keeps tracking in the new archetype
        arch.columns |> emplace(EcsColumn(hash = h, stride = s))
    }
    return archetype_register(arch)
}

def private empty_archetype() : int {
    if (g_ecs4.empty_idx >= 0) return g_ecs4.empty_idx
    g_ecs4.scratch_h |> clear
    g_ecs4.scratch_s |> clear
    g_ecs4.empty_idx = archetype_make(g_ecs4.scratch_h, g_ecs4.scratch_s)
    return g_ecs4.empty_idx
}

def public ecs4_finish_request(var hashes : array<uint64>) : array<uint64> {
    //! Sorts a query's component hashes; called by the generated request functions.
    hashes |> sort
    return <- hashes
}

// ---------------------------------------------------------------- rows

def private arch_append_row(var arch : EcsArchetype; slot : uint) : int {
    //! Adds an uninitialised row; the caller fills the columns.
    let row = arch.size
    for (c in arch.columns) {
        // `resize` alone reallocates on every row; capacity must be raised first
        c.data |> ensure_capacity((arch.size + 1) * c.stride)
        c.data |> resize((arch.size + 1) * c.stride)
    }
    arch.entities |> push(slot)
    arch.size += 1
    return row
}

def private arch_remove_row(var arch : EcsArchetype; row : int) {
    //! Swap-remove; patches the entity that moves into the hole.
    let last = arch.size - 1
    if (row != last) {
        for (c in arch.columns) {
            unsafe {
                memcpy(addr(c.data[row * c.stride]), addr(c.data[last * c.stride]), c.stride)
            }
        }
        let moved = arch.entities[last]
        arch.entities[row] = moved
        g_ecs4.entity_lookup[moved].row = row
    }
    arch.size -= 1
    arch.entities |> resize(arch.size)
    for (c in arch.columns) {
        c.data |> resize(arch.size * c.stride)
    }
}

// ---------------------------------------------------------------- entities

def public ecs_create() : Entity {
    //! Allocates a slot and puts the entity into the empty archetype.
    var index : uint
    if (!empty(g_ecs4.free_indices)) {
        index = g_ecs4.free_indices[length(g_ecs4.free_indices) - 1]
        g_ecs4.free_indices |> pop
        g_ecs4.alive += 1
        let e = make_entity(index, g_ecs4.generations[index])
        let ai = empty_archetype()
        var arch & = ecs4_archetype(ai)
        let row = arch_append_row(arch, index)
        g_ecs4.entity_lookup[index] = EcsEntityInfo(generation = g_ecs4.generations[index], archetype = ai, row = row)
        return e
    }
    index = uint(g_ecs4.high_water)
    g_ecs4.high_water += 1
    g_ecs4.generations |> push(1u)
    g_ecs4.entity_lookup |> push(EcsEntityInfo(generation = 1u, archetype = -1, row = -1))
    g_ecs4.alive += 1
    let e = make_entity(index, 1u)
    let ai = empty_archetype()
    var arch & = ecs4_archetype(ai)
    let row = arch_append_row(arch, index)
    g_ecs4.entity_lookup[index] = EcsEntityInfo(generation = 1u, archetype = ai, row = row)
    return e
}

def public ecs_is_alive(e : Entity) : bool {
    if (e == ECS_NULL_ENTITY) return false
    let index = ecs_entity_index(e)
    if (index >= uint(g_ecs4.high_water)) return false
    return g_ecs4.generations[index] == ecs_entity_generation(e) && ecs_entity_generation(e) != 0u
}

// ---------------------------------------------------------------- structural queue helpers
//
// A pass iterates archetype rows, so a structural change cannot run immediately: a migration
// would move the row under the iterator. During a pass these helpers append to `pending`;
// `ecs_commit` applies them in call order after the outermost pass ends.

def private QueueComponentAdd(e : Entity; hash : uint64; stride : int; value : void?) {
    var p = EcsPending(kind = uint8(ECS_CMD_ADD), entity = uint64(*e), hash = hash,
        stride = stride, data_at = length(g_ecs4.pending_data))
    g_ecs4.pending_data |> resize(p.data_at + p.stride)
    unsafe {
        memcpy(addr(g_ecs4.pending_data[p.data_at]), value, p.stride)
    }
    g_ecs4.pending |> push(p)
}

def private QueueComponentRemove(e : Entity; hash : uint64) {
    g_ecs4.pending |> push(EcsPending(kind = uint8(ECS_CMD_REMOVE), entity = uint64(*e), hash = hash))
}

def private QueueDestroy(e : Entity) {
    g_ecs4.pending |> push(EcsPending(kind = uint8(ECS_CMD_DESTROY), entity = uint64(*e)))
}

def private QueuePairAdd(e : Entity; rel : uint64; target : Entity; stride : int; value : void?) {
    var p = EcsPending(kind = uint8(ECS_CMD_PAIR_ADD), entity = uint64(*e), rel = rel,
        target = uint64(*target), stride = stride, data_at = length(g_ecs4.pending_data))
    g_ecs4.pending_data |> resize(p.data_at + p.stride)
    unsafe {
        memcpy(addr(g_ecs4.pending_data[p.data_at]), value, p.stride)
    }
    g_ecs4.pending |> push(p)
}

def private QueuePairRemove(e : Entity; rel : uint64; target : Entity) {
    g_ecs4.pending |> push(EcsPending(kind = uint8(ECS_CMD_PAIR_REMOVE), entity = uint64(*e),
        rel = rel, target = uint64(*target)))
}

def public ecs_destroy(e : Entity) {
    //! Removes the entity from its archetype and recycles the slot. During a pass it is queued.
    if (g_ecs4.in_pass != 0) {
        QueueDestroy(e)
        return
    }
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs4.entity_lookup[slot]
    var arch & = ecs4_archetype(info.archetype)
    arch_remove_row(arch, info.row)
    g_ecs4.generations[slot] += 1u
    g_ecs4.free_indices |> push(slot)
    g_ecs4.alive -= 1
    g_ecs4.version += 1ul
}

def public ecs_entity_of_slot(slot : uint) : Entity {
    //! Handle of the live entity in a slot (used by query `eid` bindings).
    return make_entity(slot, g_ecs4.generations[slot])
}

// ---------------------------------------------------------------- component access

def private add_impl(var e : Entity; hash : uint64; stride : int; value : void?) {
    //! Adds a component or overwrites it. Migrates to another archetype when it is new.
    //! Overwriting an existing component is a value write (allowed during a pass); adding a new
    //! one during a pass is queued for the barrier.
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs4.entity_lookup[slot]
    var old_arch & = ecs4_archetype(info.archetype)
    let ci = ecs4_column_index(old_arch, hash)
    if (ci >= 0) {
        let ci_stride = old_arch.columns[ci].stride
        var same = false
        unsafe {
            same = memcmp(addr(old_arch.columns[ci].data[info.row * ci_stride]), value, ci_stride) == 0
        }
        if (same) return
        unsafe {
            memcpy(addr(old_arch.columns[ci].data[info.row * ci_stride]), value, ci_stride)
        }
        MarkChanged(e, hash)
        g_ecs4.version += 1ul
        return
    }
    if (g_ecs4.in_pass != 0) {
        QueueComponentAdd(e, hash, stride, value)
        return
    }
    // Build the target set: old types + the new one, still sorted. The scratch arrays are
    // reused: a local `array` is not finalized at scope exit and would leak per migration.
    var hashes & = g_ecs4.scratch_h
    var strides & = g_ecs4.scratch_s
    hashes |> clear
    strides |> clear
    var inserted = false
    for (i in range(length(old_arch.types))) {
        let t = old_arch.types[i]
        if (!inserted && hash < t) {
            hashes |> push(hash)
            strides |> push(stride)
            inserted = true
        }
        hashes |> push(t)
        strides |> push(old_arch.columns[i].stride)
    }
    if (!inserted) {
        hashes |> push(hash)
        strides |> push(stride)
    }
    let new_idx = archetype_make(hashes, strides)
    var new_arch & = ecs4_archetype(new_idx)
    let nrow = arch_append_row(new_arch, slot)
    for (c in new_arch.columns) {
        if (c.hash == hash) {
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]), value, stride)
            }
        } else {
            let oi = ecs4_column_index(old_arch, c.hash)
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]), addr(old_arch.columns[oi].data[info.row * old_arch.columns[oi].stride]), c.stride)
            }
        }
    }
    arch_remove_row(old_arch, info.row)
    g_ecs4.entity_lookup[slot] = EcsEntityInfo(generation = info.generation, archetype = new_idx, row = nrow)
    g_ecs4.version += 1ul
}

[unsafe_operation]
def public ecs4_add_any(e : Entity; t : type<auto(TT)>; value : void?) {
    add_impl(e, ecs4_hash(type<TT>), int(typeinfo sizeof(type<TT -const>)), value)
}

def private remove_impl(var e : Entity; hash : uint64) {
    //! Removes a component; the entity migrates to the archetype without it. During a pass it
    //! is queued.
    if (g_ecs4.in_pass != 0) {
        QueueComponentRemove(e, hash)
        return
    }
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs4.entity_lookup[slot]
    var old_arch & = ecs4_archetype(info.archetype)
    let ci = ecs4_column_index(old_arch, hash)
    if (ci < 0) return
    var hashes & = g_ecs4.scratch_h
    var strides & = g_ecs4.scratch_s
    hashes |> clear
    strides |> clear
    for (i in range(length(old_arch.types))) {
        let t = old_arch.types[i]
        if (t == hash) continue
        hashes |> push(t)
        strides |> push(old_arch.columns[i].stride)
    }
    let new_idx = archetype_make(hashes, strides)
    var new_arch & = ecs4_archetype(new_idx)
    let nrow = arch_append_row(new_arch, slot)
    for (c in new_arch.columns) {
        let oi = ecs4_column_index(old_arch, c.hash)
        unsafe {
            memcpy(addr(c.data[nrow * c.stride]), addr(old_arch.columns[oi].data[info.row * old_arch.columns[oi].stride]), c.stride)
        }
    }
    arch_remove_row(old_arch, info.row)
    g_ecs4.entity_lookup[slot] = EcsEntityInfo(generation = info.generation, archetype = new_idx, row = nrow)
    g_ecs4.version += 1ul
}

[unsafe_operation]
def public ecs4_remove_any(e : Entity; t : type<auto(TT)>) {
    remove_impl(e, ecs4_hash(type<TT>))
}

[unsafe_operation]
def public ecs4_has_any(t : type<auto(TT)>; e : Entity) : bool {
    if (!ecs_is_alive(e)) return false
    let info = g_ecs4.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs4_archetype(info.archetype)
    return ecs4_column_index(arch, ecs4_hash(type<TT>)) >= 0
}

[unsafe_operation]
def public ecs4_get_into(t : type<auto(TT)>; e : Entity; var out : TT) {
    //! Copies the component into `out`; leaves `out` untouched when the entity lacks it.
    if (!ecs_is_alive(e)) return
    let info = g_ecs4.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs4_archetype(info.archetype)
    let ci = ecs4_column_index(arch, ecs4_hash(type<TT>))
    if (ci < 0) return
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[info.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
}

// ---------------------------------------------------------------- raw-id access
//
// Synthetic ids (relationship pairs) are not `type<T>` values: the target is a runtime
// entity, so one id is created per (relationship, target). These entry points take the hash
// and stride directly and share the same archetype columns as typed components.

def public ecs4_entity_archetype(e : Entity) : int {
    //! Archetype index of a live entity, -1 when the handle is dead.
    if (!ecs_is_alive(e)) return -1
    return g_ecs4.entity_lookup[ecs_entity_index(e)].archetype
}

[unsafe_operation]
def public ecs4_add_raw(e : Entity; hash : uint64; stride : int; value : void?) {
    //! Adds or overwrites a component addressed by a synthetic id.
    add_impl(e, hash, stride, value)
}

def public ecs4_remove_raw(e : Entity; hash : uint64) {
    //! Removes a component addressed by a synthetic id.
    remove_impl(e, hash)
}

def public ecs4_has_raw(e : Entity; hash : uint64) : bool {
    //! True when the entity has the synthetic id.
    if (!ecs_is_alive(e)) return false
    let info = g_ecs4.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs4_archetype(info.archetype)
    return ecs4_column_index(arch, hash) >= 0
}

[unsafe_operation]
def public ecs4_get_raw_into(e : Entity; hash : uint64; out : void?) : bool {
    //! Copies the synthetic-id component into `out`; false when the entity lacks it.
    if (!ecs_is_alive(e) || out == null) return false
    let info = g_ecs4.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs4_archetype(info.archetype)
    let ci = ecs4_column_index(arch, hash)
    if (ci < 0) return false
    unsafe {
        memcpy(out, addr(arch.columns[ci].data[info.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
    return true
}

// ---------------------------------------------------------------- change tracking

// ---------------------------------------------------------------- structural queue

def public ecs_begin_pass() {
    //! Marks the start of an iteration pass: immediate structural changes panic until `ecs_end_pass`.
    g_ecs4.in_pass += 1
}

def public ecs_end_pass() {
    g_ecs4.in_pass -= 1
    if (g_ecs4.in_pass < 0) {
        g_ecs4.in_pass = 0
        panic("ecs4: ecs_end_pass without ecs_begin_pass")
    }
}

[unsafe_operation]
def public ecs4_queue_add(e : Entity; t : type<auto(TT)>; value : void?) {
    //! Queues a component add; applied by `ecs_commit` at the barrier, in call order.
    QueueComponentAdd(e, ecs4_hash(type<TT>), int(typeinfo sizeof(type<TT -const>)), value)
}

[unsafe_operation]
def public ecs4_queue_remove(e : Entity; t : type<auto(TT)>) {
    //! Queues a component remove.
    QueueComponentRemove(e, ecs4_hash(type<TT>))
}

def public ecs_queue_destroy(e : Entity) {
    //! Queues an entity destroy.
    QueueDestroy(e)
}

[unsafe_operation]
def public ecs4_queue_pair_add(e : Entity; rel : uint64; target : Entity; stride : int; value : void?) {
    //! Queues a pair add; the generated `AddPair` queues automatically during a pass.
    QueuePairAdd(e, rel, target, stride, value)
}

def public ecs4_queue_pair_remove(e : Entity; rel : uint64; target : Entity) {
    //! Queues a pair remove.
    QueuePairRemove(e, rel, target)
}

def public ecs_queue_depth() : int {
    return length(g_ecs4.pending)
}

def public ecs_commit() {
    //! Applies the structural queue in order. Call it at the barrier, outside a pass.
    if (g_ecs4.in_pass != 0) {
        panic("ecs4: ecs_commit inside a pass; the barrier is after `ecs_end_pass`")
    }
    if (empty(g_ecs4.pending)) return
    var queue <- g_ecs4.pending
    var data <- g_ecs4.pending_data
    for (p in queue) {
        let e = Entity(p.entity)
        if (p.kind == uint8(ECS_CMD_ADD)) {
            if (ecs_is_alive(e)) {
                add_impl(e, p.hash, p.stride, unsafe(addr(data[p.data_at])))
            }
        } elif (p.kind == uint8(ECS_CMD_REMOVE)) {
            if (ecs_is_alive(e)) {
                remove_impl(e, p.hash)
            }
        } elif (p.kind == uint8(ECS_CMD_DESTROY)) {
            Destroy(e)
        } elif (p.kind == uint8(ECS_CMD_PAIR_ADD)) {
            let target = Entity(p.target)
            if (ecs_is_alive(e) && ecs_is_alive(target)) {
                AddPairValue(e, p.rel, target, p.stride, unsafe(addr(data[p.data_at])))
            }
        } else {
            RemovePairValue(e, p.rel, Entity(p.target))
        }
    }
    g_ecs4.pending_data |> clear
    delete queue
    delete data
}

def public ecs_barrier() {
    //! Commits the queue and runs notification hooks at the outermost pass boundary.
    //! Inside a system the barrier belongs to RunSystems, not to each query.
    if (g_ecs4.in_pass == 0 && g_system_depth == 0) {
        ecs_commit()
        for (f in g_barrier_hooks) {
            f |> invoke()
        }
    }
}

// ---------------------------------------------------------------- queries

def public ecs4_query_archetypes(key : uint64; h0, h1, h2, h3 : uint64) : array<int>& {
    //! Matching archetypes for a query, computed once and kept up to date by
    //! `archetype_register`. Up to four component hashes (zero = unused); a query with more
    //! components would need another argument or a builder, no caller needs it yet.
    var found = g_ecs4.query_lookup?[key] ?? 0
    if (found == 0) {
        var entry <- new EcsQueryEntry()
        for (h in [h0, h1, h2, h3]) {
            if (h != 0ul) {
                entry.req |> push(h)
            }
        }
        entry.req |> sort
        for (ai in range(length(g_ecs4.archetypes))) {
            var arch & = ecs4_archetype(ai)
            var ok = true
            for (rt in entry.req) {
                if (ecs4_column_index(arch, rt) < 0) {
                    ok = false
                    break
                }
            }
            if (ok) {
                entry.archetypes |> push(ai)
            }
        }
        found = length(g_ecs4.queries) + 1
        g_ecs4.queries |> push(entry)
        g_ecs4.query_lookup[key] = found
    }
    var q & = unsafe(*(g_ecs4.queries[found - 1]))
    unsafe {
        return <- q.archetypes
    }
}

// ---------------------------------------------------------------- pair-aware query

struct public QueryScope {
    //! Scope guard: ends the query pass and commits the barrier on normal exit and on `return`.
    active : bool
    def finalize {
        if (active) {
            ecs_end_pass()
            ecs_barrier()
        }
    }
}

def public BeginQueryScope() : QueryScope {
    ecs_begin_pass()
    return <- QueryScope(active = true)
}

struct public QueryRow {
    //! One result row: entity, its archetype row, and the matched pair column (0 = no pair).
    eid    : Entity
    arch   : int
    row    : int
    pair   : uint64
    target : Entity
}

struct public Query {
    //! A small runtime query: components plus at most one pair term.
    components : array<uint64>
    rel        : uint64
    target     : Entity
    has_pair   : bool
}

def public QueryKey(components : array<uint64>) : uint64 {
    var h = 0xcbf2_9ce4_8422_2325ul
    for (c in components) {
        h = (h ^ c) * 0x0000_0100_0000_01b3ul
    }
    return h ^ uint64(length(components))
}

def public QueryWith(var q : Query; t : type<auto(TT)>) {
    //! Adds a required component. More than four components is rejected by `QueryRows`.
    q.components |> push(ecs4_hash(type<TT>))
}

def public QueryWithHash(var q : Query; hash : uint64) {
    //! Adds a required component id directly (script markers, runtime terms).
    q.components |> push(hash)
}

def public HasComponentWatchers(hash : uint64) : bool {
    //! True when any script subscribes to this component with [on_change].
    return key_exists(g_component_handlers, hash)
}

def public QueryPair(var q : Query; t : type<auto(RR)>; target : Entity = ECS_NULL_ENTITY) {
    //! Adds a pair term: `(R, target)` when `target` is alive, `(R, *)` otherwise.
    q.rel = ecs4_hash(type<RR>)
    q.target = target
    q.has_pair = true
}

def private QueryHasComponents(var arch : EcsArchetype; var components : array<uint64>) : bool {
    for (c in components) {
        if (ecs4_column_index(arch, c) < 0) return false
    }
    return true
}

def private QueryPushRows(var rows : array<QueryRow>; var arch : EcsArchetype; ai : int; pair : uint64; target : Entity) {
    for (r in range(arch.size)) {
        rows |> push(QueryRow(eid = ecs_entity_of_slot(arch.entities[r]), arch = ai, row = r,
            pair = pair, target = target))
    }
}

def public QueryRows(var q : Query) : array<QueryRow> {
    //! Matching rows. Components are filtered by the archetype cache; a pair term uses the
    //! pair/rel indexes, so `(R, target)` and `(R, *)` do not scan unrelated rows.
    var rows : array<QueryRow>
    q.components |> sort
    if (!q.has_pair) {
        if (length(q.components) > 4) {
            panic("ecs4: QueryRows supports at most four component terms")
        }
        let key = QueryKey(q.components)
        let h0 = length(q.components) > 0 ? q.components[0] : 0ul
        let h1 = length(q.components) > 1 ? q.components[1] : 0ul
        let h2 = length(q.components) > 2 ? q.components[2] : 0ul
        let h3 = length(q.components) > 3 ? q.components[3] : 0ul
        for (ai in ecs4_query_archetypes(key, h0, h1, h2, h3)) {
            var arch & = ecs4_archetype(ai)
            QueryPushRows(rows, arch, ai, 0ul, ECS_NULL_ENTITY)
        }
        return <- rows
    }
    if (q.target != ECS_NULL_ENTITY) {
        let pair = PairHash(q.rel, q.target)
        for (ai in PairArchetypes(pair)) {
            var arch & = ecs4_archetype(ai)
            if (!QueryHasComponents(arch, q.components)) continue
            QueryPushRows(rows, arch, ai, pair, q.target)
        }
        return <- rows
    }
    for (ai in RelArchetypes(q.rel)) {
        var arch & = ecs4_archetype(ai)
        if (!QueryHasComponents(arch, q.components)) continue
        for (id in arch.types) {
            if (!IsPairHash(id) || PairRelationship(id) != q.rel) continue
            QueryPushRows(rows, arch, ai, id, PairTarget(id))
        }
    }
    return <- rows
}

def public QueryRowGet(var row : QueryRow; t : type<auto(TT)>; var out : TT) : bool {
    //! Copies a component of this row into `out`.
    if (!ecs_is_alive(row.eid)) return false
    var arch & = ecs4_archetype(row.arch)
    let ci = ecs4_column_index(arch, ecs4_hash(type<TT>))
    if (ci < 0) return false
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
    return true
}

def public QueryRowSet(var row : QueryRow; t : type<auto(TT)>; var value : TT) : bool {
    //! Writes a component back to this row; an unchanged value is not a change.
    if (!ecs_is_alive(row.eid)) return false
    var arch & = ecs4_archetype(row.arch)
    let hash = ecs4_hash(type<TT>)
    let ci = ecs4_column_index(arch, hash)
    if (ci < 0) return false
    let stride = arch.columns[ci].stride
    var same = false
    unsafe {
        same = memcmp(addr(arch.columns[ci].data[row.row * stride]), addr(value), stride) == 0
    }
    if (same) return true
    unsafe {
        memcpy(addr(arch.columns[ci].data[row.row * stride]), addr(value), stride)
    }
    MarkChanged(row.eid, hash)
    return true
}

def public QueryRowGetPair(var row : QueryRow; t : type<auto(RR)>; var out : RR) : bool {
    //! Copies the matched pair's value into `out`.
    if (row.pair == 0ul) return false
    var arch & = ecs4_archetype(row.arch)
    let ci = ecs4_column_index(arch, row.pair)
    if (ci < 0) return false
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
    return true
}

def public QueryRowSetPair(var row : QueryRow; t : type<auto(RR)>; var value : RR) : bool {
    //! Writes the matched pair's value back.
    if (row.pair == 0ul) return false
    var arch & = ecs4_archetype(row.arch)
    let ci = ecs4_column_index(arch, row.pair)
    if (ci < 0) return false
    unsafe {
        memcpy(addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), addr(value), arch.columns[ci].stride)
    }
    return true
}

[unsafe_operation]
def public ecs4_view_ro(t : type<auto(TT)>; var col : EcsColumn; size : int) : array<TT -const -& -#> const {
    //! Const view for read-only query arguments; the `for` iterator binds const references.
    var v : array<TT -const -& -#>
    if (size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(col.data[0]), int64(size))
    }
    return <- v
}

[unsafe_operation]
def public ecs4_entities_view(var arch : EcsArchetype) : array<uint -const -& -#> const {
    //! Entity slots of an archetype, for the `eid` query argument.
    var v : array<uint -const -& -#>
    if (arch.size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(arch.entities[0]), int64(arch.size))
    }
    return <- v
}

[unsafe_operation]
def public ecs4_view(t : type<auto(TT)>; var col : EcsColumn; size : int) : array<TT -const -& -#> {
    //! Non-owning typed view over a column, `size` rows.
    var v : array<TT -const -& -#>
    if (size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(col.data[0]), int64(size))
    }
    return <- v
}

// ---------------------------------------------------------------- snapshot

struct public EcsSnapshot {
    //! Whole-world byte copy: per archetype its key, rows and column bytes.
    keys         : array<uint64>
    sizes        : array<int>
    entities     : array<array<uint>>
    data         : array<array<array<uint8>>>
    generations  : array<uint>
    free_indices : array<uint>
    high_water   : int
    alive        : int
    version      : uint64
}

def public ecs_snapshot() : EcsSnapshot {
    var snap : EcsSnapshot
    for (a in g_ecs4.archetypes) {
        if (a == null) continue
        unsafe {
            var arch & = *a
            snap.keys |> push(arch.key)
            snap.sizes |> push(arch.size)
            snap.entities |> push_clone(arch.entities)
            var cols : array<array<uint8>>
            for (c in arch.columns) {
                cols |> push_clone(c.data)
            }
            snap.data |> emplace(cols)
        }
    }
    snap.generations := g_ecs4.generations
    snap.free_indices := g_ecs4.free_indices
    snap.high_water = g_ecs4.high_water
    snap.alive = g_ecs4.alive
    snap.version = g_ecs4.version
    return <- snap
}

def public ecs_restore(var snap : EcsSnapshot) {
    //! Restores a snapshot taken on a world with the same archetype set.
    if (length(snap.keys) != length(g_ecs4.archetypes)) {
        panic("ecs4: snapshot has {length(snap.keys)} archetypes, the world has {length(g_ecs4.archetypes)}")
    }
    for (i in range(length(snap.keys))) {
        var arch & = ecs4_archetype(i)
        if (arch.key != snap.keys[i]) {
            panic("ecs4: snapshot archetype {i} does not match the world")
        }
        arch.size = snap.sizes[i]
        arch.entities := snap.entities[i]
        for (ci in range(length(arch.columns))) {
            arch.columns[ci].data := snap.data[i][ci]
        }
    }
    g_ecs4.generations := snap.generations
    g_ecs4.free_indices := snap.free_indices
    g_ecs4.high_water = snap.high_water
    g_ecs4.alive = snap.alive
    g_ecs4.version += 1ul
}

// ---------------------------------------------------------------- diagnostics

def public ecs_dump() : string {
    return build_string() $(var w) {
        w |> write("ecs4: {g_ecs4.alive} alive, {g_ecs4.high_water} slots, {length(g_ecs4.archetypes)} archetypes\n")
        for (qi in range(length(g_ecs4.queries))) {
            var q & = unsafe(*(g_ecs4.queries[qi]))
            w |> write("  query {qi}: {length(q.req)} types -> {length(q.archetypes)} archetypes\n")
        }
        for (ai in range(length(g_ecs4.archetypes))) {
            var arch & = ecs4_archetype(ai)
            w |> write("  archetype {ai}: {length(arch.types)} types, {arch.size} entities\n")
        }
    }
}

// ---------------------------------------------------------------- script layer
//
// The script layer: typed Ref handles, script registry, events, and relationship
// pairs. It lives in the same module as the storage so `ecs4` is one import.

[template_structure(T), safe_when_uninitialized]
struct template Ref {
    //! Typed entity handle: an ecs4 entity handle plus a phantom script/component type.
    //! It is not a component and is not stored in the world; it lives on the stack.
    eid : Entity
}

[template_structure(T), safe_when_uninitialized]
struct template Pair {
    //! One relationship row in a query: the target and the pair's POD value (pad for a tag).
    target : Entity
    value  : T = default<T>
}

def MakeRef(eid : Entity; t : type<auto(TT)>) : Ref(type<TT -const>) {
    //! `type<auto(TT)>` binds TT as `T const`, so the result strips const explicitly.
    var r : Ref(type<TT -const>) = default<Ref(type<TT -const>)>
    r.eid = eid
    return r
}

def IsAlive(eid : Entity) : bool {
    return ecs_is_alive(eid)
}

struct ScriptRecord {
    //! One script type: its type hash, marker, full detach and fast cleanup.
    script  : uint64
    marker  : uint64
    detach  : lambda<(eid : Entity) : void>
    cleanup : lambda<(eid : Entity) : void>
}

struct HandlerRecord {
    //! One [on(Event)] handler: event type hash, owning script type hash, dispatch lambda.
    event  : uint64
    script : uint64
    fn     : lambda<(eid : Entity; evp : void?) : void>
}

struct NonPodRecord {
    //! A shared non-POD component: its type hash and how to erase its side-table entry.
    hash  : uint64
    erase : lambda<(eid : Entity) : void>
}

var g_scripts : array<ScriptRecord>
var g_script_markers : table<uint64; uint64>
var g_script_uses : table<uint64; lambda<(eid : Entity) : void>>
var g_scripts_on : table<uint64; array<uint64>>   //! entity -> script hashes in attach order
var g_nonpod : array<NonPodRecord>
var g_handlers : array<HandlerRecord>
var g_handlers_by_event : table<uint64; array<HandlerRecord>>

struct EventRecord {
    //! One queued event: type hash, target entity and the event bytes.
    event : uint64
    eid   : Entity
    data  : array<uint8>
}

var g_events : array<EventRecord>

def RegisterScript(script : uint64; marker : uint64; detach : lambda<(eid : Entity) : void>;
                   cleanup : lambda<(eid : Entity) : void>) {
    //! Called from a generated [init] of every [Script].
    g_scripts |> push(ScriptRecord(script = script, marker = marker, detach = detach, cleanup = cleanup))
    g_script_markers[script] = marker
}

def public RegisterScriptUses(script : uint64; fn : lambda<(eid : Entity) : void>) {
    //! Called from the generated [init] of every [Script, uses(...)].
    g_script_uses[script] = fn
}

def public AttachScriptUses(eid : Entity; script : uint64) {
    //! Adds missing shared components declared by [uses] before the script marker.
    if (key_exists(g_script_uses, script)) {
        g_script_uses[script] |> invoke(eid)
    }
}

def RegisterAttached(eid : Entity; script : uint64) {
    //! Records a script in the entity's attach order. Called by the generated Attach<S>.
    let key = uint64(*eid)
    unsafe {
        var list & = g_scripts_on[key]
        for (s in list) {
            if (s == script) return
        }
        list |> push(script)
    }
}

def UnregisterAttached(eid : Entity; script : uint64) {
    //! Removes a script from the entity's attach order. Called by the generated Detach<S>.
    let key = uint64(*eid)
    if (!key_exists(g_scripts_on, key)) return
    unsafe {
        var list & = g_scripts_on[key]
        for (i in range(length(list))) {
            if (list[i] == script) {
                list |> erase(i)
                return
            }
        }
    }
}

def ScriptsOn(eid : Entity) : array<uint64> {
    //! Script type hashes on the entity, in attach order.
    var res : array<uint64>
    let key = uint64(*eid)
    if (!key_exists(g_scripts_on, key)) return <- res
    for (s in g_scripts_on[key]) {
        res |> push(s)
    }
    return <- res
}

def private ClearScriptsOn(eid : Entity) {
    g_scripts_on |> erase(uint64(*eid))
}

def RegisterNonPod(hash : uint64; erase : lambda<(eid : Entity) : void>) {
    g_nonpod |> push(NonPodRecord(hash = hash, erase = erase))
}

def RegisterHandler(event : uint64; script : uint64; fn : lambda<(eid : Entity; evp : void?) : void>) {
    var h = HandlerRecord(event = event, script = script, fn = fn)
    g_handlers |> push(h)
    unsafe {
        var byEvent & = g_handlers_by_event[event]
        byEvent |> push(h)
    }
}

[unsafe_operation]
def public EnqueueEvent(event : uint64; eid : Entity; evp : void?; stride : int) {
    //! Copies one event into the global FIFO; generated `emit` calls this.
    var data : array<uint8>
    let n = stride > 0 ? stride : 1
    data |> resize(n)
    if (stride > 0) {
        unsafe {
            memcpy(addr(data[0]), evp, stride)
        }
    }
    var rec : EventRecord
    rec.event = event
    rec.eid = eid
    rec.data <- data
    g_events |> emplace(rec)
}

def FlushEvents() {
    //! Delivers the current FIFO in global order; events emitted by handlers wait for the next call.
    if (empty(g_events)) return
    var events <- g_events
    let nested = g_ecs4.in_pass != 0
    if (!nested) {
        ecs_begin_pass()
    }
    for (r in events) {
        unsafe {
            DispatchEvent(r.event, r.eid, addr(r.data[0]))
        }
    }
    if (!nested) {
        ecs_end_pass()
    }
}

[init]
def ecs4_register_event_barrier() {
    RegisterBarrierHook(@() {
        FlushEvents()
    })
}

def DispatchEvent(event : uint64; eid : Entity; evp : void?) {
    //! Handlers run for scripts in attach order, then in registration order within a script.
    if (!key_exists(g_handlers_by_event, event)) return
    let scripts <- ScriptsOn(eid)
    for (s in scripts) {
        if (!HasScript(eid, s)) continue
        for (h in g_handlers_by_event[event]) {
            if (h.script == s) {
                h.fn |> invoke(eid, evp)
            }
        }
    }
}

struct SystemRecord {
    //! One [system] function: phase, dependencies, declared access and the entry point.
    name   : string
    phase  : string
    after  : string
    before : string
    reads  : string
    writes : string
    fn     : lambda<() : void>
}

var g_systems : array<SystemRecord>
var g_system_depth : int

def public BeginSystem() {
    g_system_depth += 1
}

def public EndSystem() {
    g_system_depth -= 1
    if (g_system_depth < 0) {
        g_system_depth = 0
        panic("ecs4: EndSystem without BeginSystem")
    }
}

def public RegisterSystem(name : string; phase : string; after : string; before : string;
                          reads : string; writes : string; fn : lambda<() : void>) {
    //! Called from the generated [init] of every [system].
    for (r in g_systems) {
        if (r.name == name) {
            panic("ecs4: duplicate system '{name}'")
        }
    }
    g_systems |> push(SystemRecord(name = name, phase = phase, after = after, before = before,
        reads = reads, writes = writes, fn = fn))
}

def private SystemNames(spec : string) : array<string> {
    var res : array<string>
    for (part in split(spec, ",")) {
        let name = trim(part)
        if (!empty(name)) {
            res |> push(name)
        }
    }
    return <- res
}

def public RunSystems(phase : string) {
    //! Runs systems of one phase in phase -> after/before -> declaration order.
    var idxs : array<int>
    var phaseNames : table<string; bool>
    for (i in range(length(g_systems))) {
        if (g_systems[i].phase != phase) continue
        idxs |> push(i)
        phaseNames[g_systems[i].name] = true
    }
    for (i in idxs) {
        for (dep in SystemNames(g_systems[i].after)) {
            if (!key_exists(phaseNames, dep)) {
                panic("ecs4: system '{g_systems[i].name}' waits for unknown system '{dep}' in phase '{phase}'")
            }
        }
        for (dep in SystemNames(g_systems[i].before)) {
            if (!key_exists(phaseNames, dep)) {
                panic("ecs4: system '{g_systems[i].name}' must run before unknown system '{dep}' in phase '{phase}'")
            }
        }
    }
    // Predecessors: `after = X` means this depends on X; `before = X` means X depends on this.
    var deps : table<string; array<string>>
    for (i in idxs) {
        for (dep in SystemNames(g_systems[i].after)) {
            unsafe {
                deps[g_systems[i].name] |> push(dep)
            }
        }
        for (dep in SystemNames(g_systems[i].before)) {
            unsafe {
                deps[dep] |> push(g_systems[i].name)
            }
        }
    }
    var done : table<string; bool>
    var count = 0
    while (count < length(idxs)) {
        var picked = -1
        for (i in idxs) {
            let name = g_systems[i].name
            if (done?[name] ?? false) continue
            var ready = true
            if (key_exists(deps, name)) {
                for (dep in deps[name]) {
                    if (!(done?[dep] ?? false)) {
                        ready = false
                        break
                    }
                }
            }
            if (ready) {
                picked = i
                break
            }
        }
        if (picked < 0) {
            panic("ecs4: system order cycle in phase '{phase}'")
        }
        BeginSystem()
        g_systems[picked].fn |> invoke()
        EndSystem()
        ecs_barrier()
        done[g_systems[picked].name] = true
        count += 1
    }
}

def public RunFrameSystems() {
    //! Canonical phase order. The host can call one phase explicitly instead.
    for (phase in ["load", "fixed", "update", "present"]) {
        RunSystems(phase)
    }
}

def HasHash(eid : Entity; hash : uint64) : bool {
    //! True when the entity has the component type with this hash.
    if (!ecs_is_alive(eid)) return false
    let slot = ecs_entity_index(eid)
    let info = g_ecs4.entity_lookup[slot]
    var arch & = ecs4_archetype(info.archetype)
    return ecs4_column_index(arch, hash) >= 0
}

def HasScript(eid : Entity; script : uint64) : bool {
    if (!key_exists(g_script_markers, script)) return false
    return HasHash(eid, g_script_markers[script])
}

def Spawn() : Entity {
    return ecs_create()
}

// ---------------------------------------------------------------- relationships
//
// A relationship is an archetype id, exactly like flecs: `(Relationship, target)` is one
// synthetic id in the entity's type, so an entity can have many targets of the same
// relationship, every target is its own archetype, and `has` is a column lookup.
//
//     PairHash(rel, target) = mix(rel, target) | ECS4_SYNTHETIC_BIT
//
// The target is part of the id, so a reused slot with a new generation never matches an old
// pair. The archetype is shared by every source that has the same `(rel, target)` pair; pair
// data, if any, is a POD value stored in the pair's column (migration copies it like any
// component).

let public ECS4_ON_DELETE_REMOVE : uint8 = 0
let public ECS4_ON_DELETE_DELETE : uint8 = 1
let public ECS4_ON_DELETE_PANIC : uint8 = 2

struct RelationshipInfo {
    //! Static behavior of one relationship type.
    name             : string
    exclusive        : bool
    transitive       : bool
    symmetric        : bool
    reflexive        : bool
    acyclic          : bool
    on_delete_target : uint8
}

struct PairInfo {
    //! Runtime facts about one `(relationship, target)` id.
    rel    : uint64
    target : Entity
    stride : int
}

struct public PairEvent {
    //! One add/remove notification. Both sides receive the same record.
    source : Entity
    target : Entity
    rel    : uint64
    added  : bool
}

struct PairHandlerRecord {
    //! A script method subscribed to pair changes of one relationship.
    rel    : uint64
    added  : bool
    script : uint64
    fn     : lambda<(eid : Entity; evp : void?) : void>
}

var g_relationships : table<uint64; RelationshipInfo>
var g_pairs : table<uint64; PairInfo>
var g_pair_archs : table<uint64; array<int>>     //! pair id -> archetypes containing it
var g_rel_archs : table<uint64; array<int>>      //! relationship -> archetypes with any target
var g_target_pairs : table<uint64; array<uint64>> //! target -> pair ids targeting it
var g_has_pairs : bool
var g_destroying : table<uint64; bool>
var g_pair_handlers : table<uint64; array<PairHandlerRecord>>
var g_pair_changes : array<PairEvent>
var g_suppress_pair_changes : int

def public PairHash(rel : uint64; target : Entity) : uint64 {
    //! One archetype id per `(relationship, target)` pair. Stable for the target's handle.
    var h = 0xcbf2_9ce4_8422_2325ul
    h = (h ^ rel) * 0x0000_0100_0000_01b3ul
    h = (h ^ uint64(*target)) * 0x0000_0100_0000_01b3ul
    return h | ECS4_SYNTHETIC_BIT
}

def public IsPairHash(id : uint64) : bool {
    return (id & ECS4_SYNTHETIC_BIT) != 0ul
}

def public RelationshipOf(rel : uint64) : RelationshipInfo {
    //! Traits of a relationship; an unregistered relationship behaves like a plain tag.
    if (key_exists(g_relationships, rel)) {
        return g_relationships[rel]
    }
    return RelationshipInfo(name = "?", on_delete_target = ECS4_ON_DELETE_REMOVE)
}

def public RegisterRelationship(rel : uint64; name : string; exclusive : bool; transitive : bool;
                                symmetric : bool; reflexive : bool; acyclic : bool; on_delete_target : uint8) {
    //! Called from the generated `[init]` of every `[Relationship]`.
    g_relationships[rel] = RelationshipInfo(name = name, exclusive = exclusive, transitive = transitive,
        symmetric = symmetric, reflexive = reflexive, acyclic = acyclic,
        on_delete_target = on_delete_target)
}

def private PushUniqueInt(var idx : table<uint64; array<int>>; key : uint64; value : int) {
    unsafe {
        var values & = idx[key]
        for (v in values) {
            if (v == value) return
        }
        values |> push(value)
    }
}

def private PushUniquePair(var idx : table<uint64; array<uint64>>; key : uint64; value : uint64) {
    unsafe {
        var values & = idx[key]
        for (v in values) {
            if (v == value) return
        }
        values |> push(value)
    }
}

def private PushUniqueEntity(var values : array<Entity>; value : Entity) {
    for (v in values) {
        if (v == value) return
    }
    values |> push(value)
}

def public IndexArchetype(ai : int) {
    //! Teaches the pair indexes about a newly created archetype. Registered as an ecs4
    //! observer, so a pair survives migration into a new component set automatically.
    if (!g_has_pairs || ai < 0) return
    var arch & = ecs4_archetype(ai)
    for (id in arch.types) {
        if (!IsPairHash(id)) continue
        if (!key_exists(g_pairs, id)) continue
        PushUniqueInt(g_pair_archs, id, ai)
        PushUniqueInt(g_rel_archs, g_pairs[id].rel, ai)
    }
}

def private PushPairChange(source : Entity; target : Entity; rel : uint64; added : bool) {
    if (g_suppress_pair_changes != 0) return
    g_pair_changes |> push(PairEvent(source = source, target = target, rel = rel, added = added))
}

def public RegisterPairHandler(rel : uint64; added : bool; script : uint64;
                               fn : lambda<(eid : Entity; evp : void?) : void>) {
    //! Called from the generated [init] of every [on_pair] method.
    unsafe {
        var list & = g_pair_handlers[rel]
        list |> push(PairHandlerRecord(rel = rel, added = added, script = script, fn = fn))
    }
}

def private DispatchPairSide(side : Entity; var ev : PairEvent) {
    if (!ecs_is_alive(side)) return
    let scripts <- ScriptsOn(side)
    for (s in scripts) {
        if (!HasScript(side, s)) continue
        if (!key_exists(g_pair_handlers, ev.rel)) continue
        for (h in g_pair_handlers[ev.rel]) {
            if (h.script == s && h.added == ev.added) {
                unsafe {
                    h.fn |> invoke(side, addr(ev))
                }
            }
        }
    }
}

def private DispatchNotifications() {
    //! Snapshot both queues, then run pair callbacks and component changes in a pass.
    //! Writes made by the callbacks land in the next barrier, so one barrier has no cascades.
    if (empty(g_pair_changes) && empty(g_dirty_components)) return
    var pairChanges <- g_pair_changes
    var dirty <- g_dirty_components
    clear(g_dirty_seen)
    ecs_begin_pass()
    for (ev in pairChanges) {
        DispatchPairSide(ev.source, ev)
        if (ev.target != ev.source) {
            DispatchPairSide(ev.target, ev)
        }
    }
    for (d in dirty) {
        if (!ecs_is_alive(d.eid)) continue
        if (!HasHash(d.eid, d.hash)) continue
        let scripts <- ScriptsOn(d.eid)
        for (s in scripts) {
            if (!HasScript(d.eid, s)) continue
            for (h in g_component_handlers[d.hash]) {
                if (h.script == s) {
                    h.fn |> invoke(d.eid)
                }
            }
        }
    }
    ecs_end_pass()
}

[init]
def ecs4_register_notification_barrier() {
    RegisterBarrierHook(@() {
        DispatchNotifications()
    })
}

def private RegisterPair(pair : uint64; rel : uint64; target : Entity; stride : int) {
    if (key_exists(g_pairs, pair)) return
    g_pairs[pair] = PairInfo(rel = rel, target = target, stride = stride)
    PushUniquePair(g_target_pairs, uint64(*target), pair)
    g_has_pairs = true
}

def public PairArchetypes(pair : uint64) : array<int> {
    var res : array<int>
    if (!key_exists(g_pair_archs, pair)) return <- res
    for (ai in g_pair_archs[pair]) {
        res |> push(ai)
    }
    return <- res
}

def public RelArchetypes(rel : uint64) : array<int> {
    var res : array<int>
    if (!key_exists(g_rel_archs, rel)) return <- res
    for (ai in g_rel_archs[rel]) {
        res |> push(ai)
    }
    return <- res
}

def public PairsTo(target : Entity) : array<uint64> {
    var res : array<uint64>
    let key = uint64(*target)
    if (!key_exists(g_target_pairs, key)) return <- res
    for (p in g_target_pairs[key]) {
        res |> push(p)
    }
    return <- res
}

def public PairTarget(pair : uint64) : Entity {
    if (!key_exists(g_pairs, pair)) return ECS_NULL_ENTITY
    return g_pairs[pair].target
}

def public PairRelationship(pair : uint64) : uint64 {
    if (!key_exists(g_pairs, pair)) return 0ul
    return g_pairs[pair].rel
}

def public SourcesOfPair(pair : uint64) : array<Entity> {
    //! Entities that have this exact pair. One entity lives in one archetype, so no duplicates.
    var res : array<Entity>
    for (ai in PairArchetypes(pair)) {
        var arch & = ecs4_archetype(ai)
        let ci = ecs4_column_index(arch, pair)
        if (ci < 0) continue
        for (row in range(arch.size)) {
            res |> push(ecs_entity_of_slot(arch.entities[row]))
        }
    }
    return <- res
}

def public TargetsOfHash(eid : Entity; rel : uint64) : array<Entity> {
    //! Stored targets of `rel` on one entity, in archetype type order.
    var res : array<Entity>
    let ai = ecs4_entity_archetype(eid)
    if (ai < 0) return <- res
    var arch & = ecs4_archetype(ai)
    for (id in arch.types) {
        if (!IsPairHash(id)) continue
        if (!key_exists(g_pairs, id)) continue
        if (g_pairs[id].rel == rel) {
            res |> push(g_pairs[id].target)
        }
    }
    return <- res
}

def public TargetOfHash(eid : Entity; rel : uint64) : Entity {
    //! First stored target of `rel`; `ECS_NULL_ENTITY` when there is none.
    let ai = ecs4_entity_archetype(eid)
    if (ai < 0) return ECS_NULL_ENTITY
    var arch & = ecs4_archetype(ai)
    for (id in arch.types) {
        if (!IsPairHash(id)) continue
        if (!key_exists(g_pairs, id)) continue
        if (g_pairs[id].rel == rel) return g_pairs[id].target
    }
    return ECS_NULL_ENTITY
}

def public HasPairAny(eid : Entity; rel : uint64) : bool {
    let ai = ecs4_entity_archetype(eid)
    if (ai < 0) return false
    var arch & = ecs4_archetype(ai)
    for (id in arch.types) {
        if (!IsPairHash(id)) continue
        if (!key_exists(g_pairs, id)) continue
        if (g_pairs[id].rel == rel) return true
    }
    return false
}

def public HasPair(eid : Entity; rel : uint64; target : Entity) : bool {
    if (rel == 0ul) return false
    if (eid == target && RelationshipOf(rel).reflexive && ecs_is_alive(eid)) return true
    if (!ecs_is_alive(eid)) return false
    return ecs4_has_raw(eid, PairHash(rel, target))
}

def public GetPairValue(eid : Entity; rel : uint64; target : Entity; out : void?) : bool {
    //! Copies the pair's POD value into `out`; false when the pair is absent.
    if (!ecs_is_alive(eid)) return false
    return unsafe(ecs4_get_raw_into(eid, PairHash(rel, target), out))
}

def public WouldCycle(rel : uint64; source : Entity; target : Entity) : bool {
    //! True when adding `(rel, source -> target)` would close a cycle. For an exclusive
    //! relationship the parent chain is a single path, so this is a walk, not a search.
    if (source == target) return true
    if (!ecs_is_alive(source) || !ecs_is_alive(target)) return false
    if (RelationshipOf(rel).exclusive) {
        var cur = target
        var guard = 0
        while (cur != ECS_NULL_ENTITY && guard < 65536) {
            if (cur == source) return true
            cur = TargetOfHash(cur, rel)
            guard += 1
        }
        return false
    }
    var seen : table<uint64; bool>
    var stack : array<Entity>
    stack |> push(target)
    seen[uint64(*target)] = true
    while (!empty(stack)) {
        let cur = stack[length(stack) - 1]
        stack |> pop
        if (cur == source) return true
        for (nxt in TargetsOfHash(cur, rel)) {
            if (!(seen?[uint64(*nxt)] ?? false)) {
                seen[uint64(*nxt)] = true
                stack |> push(nxt)
            }
        }
    }
    return false
}

def public AddPairValue(eid : Entity; rel : uint64; target : Entity; stride : int; value : void?) {
    //! Adds one `(rel, target)` pair; the generated typed `AddPair` calls this.
    if (!ecs_is_alive(eid)) {
        panic("ecs4: AddPair on a dead entity")
    }
    if (target == ECS_NULL_ENTITY || !ecs_is_alive(target)) {
        panic("ecs4: AddPair with a dead target")
    }
    if (g_ecs4.in_pass != 0) {
        QueuePairAdd(eid, rel, target, stride, value)
        return
    }
    let info = RelationshipOf(rel)
    if (info.exclusive) {
        let old <- TargetsOfHash(eid, rel)
        for (other in old) {
            if (other != target) {
                RemovePairValue(eid, rel, other)
            }
        }
    }
    if (info.acyclic && WouldCycle(rel, eid, target)) {
        panic("ecs4: relationship '{info.name}' is acyclic; adding ({eid} -> {target}) would close a cycle")
    }
    let pair = PairHash(rel, target)
    let existed = ecs4_has_raw(eid, pair)
    RegisterPair(pair, rel, target, stride)
    unsafe {
        ecs4_add_raw(eid, pair, stride, value)
    }
    if (!existed) {
        PushPairChange(eid, target, rel, true)
    }
    if (info.symmetric && ecs_is_alive(target) && target != eid) {
        if (info.exclusive) {
            let old <- TargetsOfHash(target, rel)
            for (other in old) {
                if (other != eid) {
                    RemovePairValue(target, rel, other)
                }
            }
        }
        let rev = PairHash(rel, eid)
        RegisterPair(rev, rel, eid, stride)
        unsafe {
            ecs4_add_raw(target, rev, stride, value)
        }
    }
}

def public RemovePairValue(eid : Entity; rel : uint64; target : Entity) {
    //! Removes one `(rel, target)` pair; a symmetric relationship also drops the reverse.
    if (g_ecs4.in_pass != 0) {
        QueuePairRemove(eid, rel, target)
        return
    }
    let info = RelationshipOf(rel)
    let pair = PairHash(rel, target)
    let existed = ecs4_has_raw(eid, pair)
    ecs4_remove_raw(eid, pair)
    if (info.symmetric && ecs_is_alive(target) && target != eid) {
        ecs4_remove_raw(target, PairHash(rel, eid))
    }
    if (existed) {
        PushPairChange(eid, target, rel, false)
    }
}

def public ReachableSources(rel : uint64; target : Entity) : array<Entity> {
    //! Sources that match `(rel, target)`: direct sources, plus transitive ancestors, plus
    //! the target itself for a reflexive relationship.
    var res : array<Entity>
    let info = RelationshipOf(rel)
    if (info.reflexive && ecs_is_alive(target)) {
        PushUniqueEntity(res, target)
    }
    if (!info.transitive) {
        for (e in SourcesOfPair(PairHash(rel, target))) {
            PushUniqueEntity(res, e)
        }
        return <- res
    }
    var seen : table<uint64; bool>
    var stack : array<Entity>
    stack |> push(target)
    seen[uint64(*target)] = true
    while (!empty(stack)) {
        let cur = stack[length(stack) - 1]
        stack |> pop
        for (e in SourcesOfPair(PairHash(rel, cur))) {
            PushUniqueEntity(res, e)
            if (!(seen?[uint64(*e)] ?? false)) {
                seen[uint64(*e)] = true
                stack |> push(e)
            }
        }
    }
    return <- res
}

def ForEachRelation(rel : type<auto(RR)>; target : Entity;
                    blk : block<(eid : Entity; target : Entity) : void>) {
    //! Typed reverse query: every entity that reaches `target` through this relationship.
    let h = ecs4_hash(type<RR>)
    var hits <- ReachableSources(h, target)
    for (e in hits) {
        blk(e, target)
    }
}

def relations_of(rel : type<auto(RR)>; target : Entity) : array<Entity> {
    var res : array<Entity>
    ForEachRelation(type<RR>, target) $(eid, tgt) {
        res |> push(eid)
    }
    return <- res
}

def ForEachPairTo(target : Entity; blk : block<(eid : Entity; rel : uint64) : void>) {
    //! `(*, target)`: every relationship pair that ends at `target`, one row per pair.
    var hits : array<Entity>
    var rels : array<uint64>
    for (pair in PairsTo(target)) {
        let rel = PairRelationship(pair)
        for (e in SourcesOfPair(pair)) {
            hits |> push(e)
            rels |> push(rel)
        }
    }
    for (i in range(length(hits))) {
        blk(hits[i], rels[i])
    }
}

def private CleanupTargets(target : Entity) {
    //! Applies the OnDeleteTarget policy for every pair that targets the entity being deleted.
    if (!g_has_pairs) return
    let pairs <- PairsTo(target)
    for (pair in pairs) {
        let rel = PairRelationship(pair)
        let info = RelationshipOf(rel)
        let sources <- SourcesOfPair(pair)
        if (info.on_delete_target == ECS4_ON_DELETE_DELETE) {
            for (src in sources) {
                if (src == target) continue
                Destroy(src)
            }
        } elif (info.on_delete_target == ECS4_ON_DELETE_PANIC) {
            var liveSources = 0
            for (src in sources) {
                if (src != target) {
                    liveSources += 1
                }
            }
            if (liveSources != 0) {
                panic("ecs4: entity {target} is the target of relationship '{info.name}' with on_delete_target = panic")
            }
        } else {
            for (src in sources) {
                RemovePairValue(src, rel, target)
            }
        }
    }
}

def private ClearPairIndexes() {
    //! An `ecs_reset` destroys the world; pair ids point at archetypes that no longer exist.
    clear(g_pairs)
    clear(g_pair_archs)
    clear(g_rel_archs)
    clear(g_target_pairs)
    clear(g_destroying)
    clear(g_pair_changes)
    g_suppress_pair_changes = 0
    g_has_pairs = false
}

[init]
def ecs4_relationship_index_init() {
    ecs4_on_archetype(@(ai : int) {
        IndexArchetype(ai)
    })
    ecs4_on_reset(@() {
        ClearPairIndexes()
    })
}

def Destroy(eid : Entity) {
    //! Detaches every registered script (including side tables), applies relationship cleanup
    //! and destroys the row in one archetype removal. During a pass it is queued.
    if (!ecs_is_alive(eid)) return
    if (g_ecs4.in_pass != 0) {
        QueueDestroy(eid)
        return
    }
    let key = uint64(*eid)
    if (g_destroying?[key] ?? false) return
    g_destroying[key] = true
    for (r in g_scripts) {
        if (HasHash(eid, r.marker)) {
            r.cleanup |> invoke(eid)
        }
    }
    for (r in g_nonpod) {
        r.erase |> invoke(eid)
    }
    g_suppress_pair_changes += 1
    CleanupTargets(eid)
    g_suppress_pair_changes -= 1
    ClearScriptsOn(eid)
    ecs_destroy(eid)
    g_destroying |> erase(key)
}

