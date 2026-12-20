options gen2
options no_aot
options relaxed_assign = false

module Ecs shared public

//! Typed archetype ECS for tryengine (experiment, not wired into the engine).
//!
//! The point of ecs is to separate two decisions that ecs2 merged: the *data model* (typed
//! POD components, compile-time component set, safe handles, memcpy snapshots) and the
//! *storage model*. ecs keeps the data model and goes back to archetypes:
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

require daslib/archive
require daslib/rtti public
require daslib/typemacro_boost
require daslib/algorithm
require strings
require daslib/strings_boost

// ---------------------------------------------------------------- entity handle

typedef distinct Entity = uint64
//! Entity handle: slot index in the low 32 bits, generation in the high 32 bits.

//! The rest of tryengine names an entity handle `EntityId`; both names are the same type.
typedef public EntityId = Entity

let public ECS_NULL_ENTITY : Entity = Entity(0ul)
//! A handle that is never alive, so "no entity" needs no nullable type.
let public INVALID_ENTITY_ID : EntityId = ECS_NULL_ENTITY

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
    without    : array<uint64>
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
    empty_idx        : int = -1             //! cached index of the empty archetype, -1 before first use
    scratch_h        : array<uint64>          //! reused component-hash scratch (locals are not freed)
    scratch_s        : array<int>             //! reused stride scratch
    pending          : array<EcsPending>      //! structural queue, see `ecs_commit`
    pending_data     : array<uint8>
    in_pass          : int                    //! >0 while a pass iterates; immediate changes are refused
    generation       : uint64
    version          : uint64
}

var public g_ecs <- EcsWorld()

//! Observers used by layers on top of ecs (ecs relationship pairs keep a pair -> archetype
//! index that must learn about every archetype, including ones created by a migration).
var g_archetype_observers : array<lambda<(idx : int) : void>>
var g_reset_observers : array<lambda<() : void>>
var g_barrier_hooks : array<lambda<() : void>>

//! Buffers the components an `Attach<S>` adds, so N fields cost one archetype migration and
//! not N. See `BeginAttachBatch`; an existing component is still written immediately.
struct AttachBatch {
    active  : bool
    eid     : Entity
    depth   : int
    hashes  : array<uint64>
    strides : array<int>
    offsets : array<int>
    data    : array<uint8>
}

var private g_attach_batch : AttachBatch

def public ecs_on_archetype(fn : lambda<(idx : int) : void>) {
    g_archetype_observers |> push(fn)
}

def public ecs_on_reset(fn : lambda<() : void>) {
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
    for (a in g_ecs.archetypes) {
        if (a != null) {
            unsafe { delete a }
        }
    }
    clear(g_ecs.archetypes)
    clear(g_ecs.archetype_lookup)
    clear(g_ecs.entity_lookup)
    clear(g_ecs.generations)
    clear(g_ecs.free_indices)
    for (q in g_ecs.queries) {
        if (q != null) {
            unsafe { delete q }
        }
    }
    clear(g_ecs.queries)
    clear(g_ecs.query_lookup)
    clear(g_ecs.pending)
    clear(g_ecs.pending_data)
    // A script start queued before the reset belongs to the old world; entity handles are
    // reused, so it must not run against the new one. The attach order has the same problem.
    clear(g_script_attach_queue)
    clear(g_script_attach_seen)
    clear(g_scripts_on)
    BatchReset()
    g_ecs.in_pass = 0
    g_ecs.high_water = 0
    g_ecs.alive = 0
    g_ecs.empty_idx = -1
    g_ecs.generation += 1ul
    g_ecs.version += 1ul
    for (f in g_reset_observers) {
        f |> invoke()
    }
}

def public ecs_alive_count() : int {
    return g_ecs.alive
}

def public ecs_archetype_count() : int {
    return length(g_ecs.archetypes)
}

def public ecs_component_count() : int {
    //! Number of component types in use (union over archetypes).
    var seen : array<uint64>
    for (a in g_ecs.archetypes) {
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

let public ECS_SYNTHETIC_BIT : uint64 = 0x8000_0000_0000_0000ul
//! Component hashes never use the top bit, so a caller can build synthetic ids (relationship
//! pairs) that cannot collide with a real component type.

def public ecs_hash(t : type<auto(TT)>) : uint64 {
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

def public ecs_archetype(idx : int) : EcsArchetype& {
    //! Archetype by index. Heap objects keep the reference valid across archetype creation.
    unsafe {
        return <- *(g_ecs.archetypes[idx])
    }
}

def public ecs_column_index(var arch : EcsArchetype; hash : uint64) : int {
    //! Column index of a component in an archetype, -1 when absent (linear: sets are small).
    for (i in range(length(arch.types))) {
        let t = arch.types[i]
        if (t == hash) return i
        if (t > hash) return -1
    }
    return -1
}

def private QueryMatches(var arch : EcsArchetype; req : array<uint64>; without : array<uint64>) : bool {
    //! True when the archetype has every required component and none of the excluded ones.
    for (c in req) {
        if (ecs_column_index(arch, c) < 0) return false
    }
    for (c in without) {
        if (ecs_column_index(arch, c) >= 0) return false
    }
    return true
}

def private archetype_register(var arch : EcsArchetype?) : int {
    //! Appends a freshly built archetype, teaches every cached query about it, returns its index.
    let idx = length(g_ecs.archetypes)
    g_ecs.archetypes |> push(arch)
    unsafe {
        var a & = *arch
        g_ecs.archetype_lookup[a.key] = idx + 1
        for (q in g_ecs.queries) {
            if (q == null) continue
            if (QueryMatches(a, q.req, q.without)) {
                q.archetypes |> push(idx)
            }
        }
    }
    g_ecs.version += 1ul
    for (f in g_archetype_observers) {
        f |> invoke(idx)
    }
    return idx
}

def private archetype_make(var hashes : array<uint64>; var strides : array<int>) : int {
    //! Finds or creates the archetype for a sorted component set.
    let key = key_hash(hashes)
    let found = g_ecs.archetype_lookup?[key] ?? 0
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
    if (g_ecs.empty_idx >= 0) return g_ecs.empty_idx
    g_ecs.scratch_h |> clear
    g_ecs.scratch_s |> clear
    g_ecs.empty_idx = archetype_make(g_ecs.scratch_h, g_ecs.scratch_s)
    return g_ecs.empty_idx
}

def public ecs_finish_request(var hashes : array<uint64>) : array<uint64> {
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
        g_ecs.entity_lookup[moved].row = row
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
    if (!empty(g_ecs.free_indices)) {
        index = g_ecs.free_indices[length(g_ecs.free_indices) - 1]
        g_ecs.free_indices |> pop
        g_ecs.alive += 1
        let e = make_entity(index, g_ecs.generations[index])
        let ai = empty_archetype()
        var arch & = ecs_archetype(ai)
        let row = arch_append_row(arch, index)
        g_ecs.entity_lookup[index] = EcsEntityInfo(generation = g_ecs.generations[index], archetype = ai, row = row)
        return e
    }
    index = uint(g_ecs.high_water)
    g_ecs.high_water += 1
    g_ecs.generations |> push(1u)
    g_ecs.entity_lookup |> push(EcsEntityInfo(generation = 1u, archetype = -1, row = -1))
    g_ecs.alive += 1
    let e = make_entity(index, 1u)
    let ai = empty_archetype()
    var arch & = ecs_archetype(ai)
    let row = arch_append_row(arch, index)
    g_ecs.entity_lookup[index] = EcsEntityInfo(generation = 1u, archetype = ai, row = row)
    return e
}

def public ecs_is_alive(e : Entity) : bool {
    if (e == ECS_NULL_ENTITY) return false
    let index = ecs_entity_index(e)
    if (index >= uint(g_ecs.high_water)) return false
    let gen = ecs_entity_generation(e)
    if (gen == 0u || g_ecs.generations[index] != gen) return false
    // A destroyed slot keeps the bumped generation but has no row; without this check the
    // "next" handle would read as alive while the slot still sits in the free list.
    return g_ecs.entity_lookup[index].archetype >= 0
}

// ---------------------------------------------------------------- structural queue helpers
//
// A pass iterates archetype rows, so a structural change cannot run immediately: a migration
// would move the row under the iterator. During a pass these helpers append to `pending`;
// `ecs_commit` applies them in call order after the outermost pass ends.

def private QueueComponentAdd(e : Entity; hash : uint64; stride : int; value : void?) {
    var p = EcsPending(kind = uint8(ECS_CMD_ADD), entity = uint64(*e), hash = hash,
        stride = stride, data_at = length(g_ecs.pending_data))
    g_ecs.pending_data |> resize(p.data_at + p.stride)
    unsafe {
        memcpy(addr(g_ecs.pending_data[p.data_at]), value, p.stride)
    }
    g_ecs.pending |> push(p)
}

def private QueueComponentRemove(e : Entity; hash : uint64) {
    g_ecs.pending |> push(EcsPending(kind = uint8(ECS_CMD_REMOVE), entity = uint64(*e), hash = hash))
}

def private QueueDestroy(e : Entity) {
    g_ecs.pending |> push(EcsPending(kind = uint8(ECS_CMD_DESTROY), entity = uint64(*e)))
}

def private QueuePairAdd(e : Entity; rel : uint64; target : Entity; stride : int; value : void?) {
    var p = EcsPending(kind = uint8(ECS_CMD_PAIR_ADD), entity = uint64(*e), rel = rel,
        target = uint64(*target), stride = stride, data_at = length(g_ecs.pending_data))
    g_ecs.pending_data |> resize(p.data_at + p.stride)
    unsafe {
        memcpy(addr(g_ecs.pending_data[p.data_at]), value, p.stride)
    }
    g_ecs.pending |> push(p)
}

def private QueuePairRemove(e : Entity; rel : uint64; target : Entity) {
    g_ecs.pending |> push(EcsPending(kind = uint8(ECS_CMD_PAIR_REMOVE), entity = uint64(*e),
        rel = rel, target = uint64(*target)))
}

def public ecs_destroy(e : Entity) {
    //! Removes the entity from its archetype and recycles the slot. During a pass it is queued.
    if (g_ecs.in_pass != 0) {
        QueueDestroy(e)
        return
    }
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs.entity_lookup[slot]
    var arch & = ecs_archetype(info.archetype)
    arch_remove_row(arch, info.row)
    g_ecs.generations[slot] += 1u
    g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = g_ecs.generations[slot], archetype = -1, row = -1)
    g_ecs.free_indices |> push(slot)
    g_ecs.alive -= 1
    g_ecs.version += 1ul
}

def public ecs_entity_of_slot(slot : uint) : Entity {
    //! Handle of the live entity in a slot (used by query `eid` bindings).
    return make_entity(slot, g_ecs.generations[slot])
}

// ---------------------------------------------------------------- bulk
//
// `BulkSpawn` allocates the entity handles first; `BulkAdd`/`BulkRemove` then migrate every
// matching entity of one source archetype in a single pass over the rows (one memcpy per
// column, one compaction of the source), instead of one migration per entity.

def public BulkSpawn(count : int) : array<Entity> {
    var res : array<Entity>
    for (i in range(count)) {
        res |> push(ecs_create())
    }
    return <- res
}

def private BulkTargetTypes(var old_arch : EcsArchetype; add : bool; hash : uint64; stride : int) : int {
    var hashes & = g_ecs.scratch_h
    var strides & = g_ecs.scratch_s
    hashes |> clear
    strides |> clear
    var inserted = false
    for (i in range(length(old_arch.types))) {
        let t = old_arch.types[i]
        if (t == hash) continue
        if (add && !inserted && hash < t) {
            hashes |> push(hash)
            strides |> push(stride)
            inserted = true
        }
        hashes |> push(t)
        strides |> push(old_arch.columns[i].stride)
    }
    if (add && !inserted) {
        hashes |> push(hash)
        strides |> push(stride)
    }
    return archetype_make(hashes, strides)
}

def private BulkMoveArchetype(ai : int; eids : array<Entity>; hash : uint64; stride : int; add : bool) : int {
    var old_arch & = ecs_archetype(ai)
    var rows : table<int; bool>
    for (e in eids) {
        let info = g_ecs.entity_lookup[ecs_entity_index(e)]
        if (info.archetype == ai) {
            rows[info.row] = true
        }
    }
    if (empty(rows)) return 0
    let new_idx = BulkTargetTypes(old_arch, add, hash, stride)
    if (new_idx == ai) return 0
    var new_arch & = ecs_archetype(new_idx)
    var moved = 0
    for (row in range(old_arch.size)) {
        if (!(rows?[row] ?? false)) continue
        let slot = old_arch.entities[row]
        let nrow = arch_append_row(new_arch, slot)
        for (ci in range(length(new_arch.columns))) {
            let h = new_arch.types[ci]
            if (add && h == hash) continue
            let oi = ecs_column_index(old_arch, h)
            if (oi < 0) continue
            unsafe {
                memcpy(addr(new_arch.columns[ci].data[nrow * new_arch.columns[ci].stride]),
                    addr(old_arch.columns[oi].data[row * old_arch.columns[oi].stride]),
                    new_arch.columns[ci].stride)
            }
        }
        let gen = g_ecs.entity_lookup[slot].generation
        g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = gen, archetype = new_idx, row = nrow)
        moved += 1
    }
    // Compact the source: keep the rows that stayed, in their original relative order.
    var write = 0
    for (row in range(old_arch.size)) {
        if (rows?[row] ?? false) continue
        if (write != row) {
            for (ci in range(length(old_arch.columns))) {
                var c & = unsafe(old_arch.columns[ci])
                unsafe {
                    memcpy(addr(old_arch.columns[ci].data[write * c.stride]),
                        addr(old_arch.columns[ci].data[row * c.stride]), c.stride)
                }
            }
            old_arch.entities[write] = old_arch.entities[row]
            g_ecs.entity_lookup[old_arch.entities[write]].row = write
        }
        write += 1
    }
    old_arch.size = write
    old_arch.entities |> resize(write)
    for (ci in range(length(old_arch.columns))) {
        var c & = unsafe(old_arch.columns[ci])
        old_arch.columns[ci].data |> resize(write * c.stride)
    }
    g_ecs.version += 1ul
    return moved
}

def private BulkMove(eids : array<Entity>; hash : uint64; stride : int; add : bool) : int {
    var groups : table<int; array<Entity>>
    for (e in eids) {
        if (!ecs_is_alive(e)) continue
        let ai = ecs_entity_archetype(e)
        if (ai < 0) continue
        var arch & = ecs_archetype(ai)
        let has = ecs_column_index(arch, hash) >= 0
        if (add == has) continue
        unsafe {
            var group & = groups[ai]
            group |> push(e)
        }
    }
    var moved = 0
    for (ai, group in keys(groups), values(groups)) {
        if (empty(group)) continue
        moved += BulkMoveArchetype(ai, group, hash, stride, add)
    }
    return <- moved
}

def public BulkAdd(eids : array<Entity>; comp : type<auto(T)>) : int {
    //! Adds a default-valued component to every entity that lacks it, one migration per
    //! source archetype.
    return BulkMove(eids, ecs_hash(type<T>), int(typeinfo sizeof(type<T -const>)), true)
}

def public BulkRemove(eids : array<Entity>; comp : type<auto(T)>) : int {
    //! Removes a component from every entity that has it, one migration per source archetype.
    return BulkMove(eids, ecs_hash(type<T>), 0, false)
}

def public SetVersion(e : Entity; generation : uint) : Entity {
    //! Forces the slot to `generation` and makes it alive; used by snapshot/undo tooling.
    if (g_ecs.in_pass != 0) {
        panic("ecs: SetVersion inside a pass")
    }
    if (generation == 0u) {
        panic("ecs: entity generation 0 is reserved")
    }
    let slot = ecs_entity_index(e)
    while (uint(length(g_ecs.generations)) <= slot) {
        g_ecs.generations |> push(0u)
        g_ecs.entity_lookup |> push(EcsEntityInfo(generation = 0u, archetype = -1, row = -1))
    }
    if (int(slot) + 1 > g_ecs.high_water) {
        g_ecs.high_water = int(slot) + 1
    }
    let cur = make_entity(slot, g_ecs.generations[slot])
    if (ecs_is_alive(cur)) {
        if (g_ecs.generations[slot] == generation) return cur
        Destroy(cur)
    }
    for (i in range(length(g_ecs.free_indices))) {
        if (g_ecs.free_indices[i] == slot) {
            g_ecs.free_indices |> erase(i)
            break
        }
    }
    g_ecs.generations[slot] = generation
    let ai = empty_archetype()
    var arch & = ecs_archetype(ai)
    let row = arch_append_row(arch, slot)
    g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = generation, archetype = ai, row = row)
    g_ecs.alive += 1
    g_ecs.version += 1ul
    return make_entity(slot, generation)
}

def public MakeAlive(e : Entity) : Entity {
    //! Resurrects the handle's exact id; returns the live handle.
    return SetVersion(e, ecs_entity_generation(e))
}

// ---------------------------------------------------------------- component access

def private BatchReset() {
    g_attach_batch.active = false
    g_attach_batch.depth = 0
    g_attach_batch.hashes |> clear
    g_attach_batch.strides |> clear
    g_attach_batch.offsets |> clear
    g_attach_batch.data |> clear
}

def private BatchAdd(hash : uint64; stride : int; value : void?) {
    //! Appends one new component; a repeated hash keeps the last value.
    for (i in range(length(g_attach_batch.hashes))) {
        if (g_attach_batch.hashes[i] == hash) {
            unsafe {
                memcpy(addr(g_attach_batch.data[g_attach_batch.offsets[i]]), value, stride)
            }
            return
        }
    }
    let offset = length(g_attach_batch.data)
    g_attach_batch.data |> resize(offset + stride)
    unsafe {
        memcpy(addr(g_attach_batch.data[offset]), value, stride)
    }
    g_attach_batch.hashes |> push(hash)
    g_attach_batch.strides |> push(stride)
    g_attach_batch.offsets |> push(offset)
}

def private add_impl(var e : Entity; hash : uint64; stride : int; value : void?) {
    //! Adds a component or overwrites it. Migrates to another archetype when it is new.
    //! Overwriting an existing component is a value write (allowed during a pass); adding a new
    //! one during a pass is queued for the barrier.
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs.entity_lookup[slot]
    var old_arch & = ecs_archetype(info.archetype)
    let ci = ecs_column_index(old_arch, hash)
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
        g_ecs.version += 1ul
        return
    }
    if (g_attach_batch.active) {
        BatchAdd(hash, stride, value)
        return
    }
    if (g_ecs.in_pass != 0) {
        QueueComponentAdd(e, hash, stride, value)
        return
    }
    // Build the target set: old types + the new one, still sorted. The scratch arrays are
    // reused: a local `array` is not finalized at scope exit and would leak per migration.
    var hashes & = g_ecs.scratch_h
    var strides & = g_ecs.scratch_s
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
    var new_arch & = ecs_archetype(new_idx)
    let nrow = arch_append_row(new_arch, slot)
    for (c in new_arch.columns) {
        if (c.hash == hash) {
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]), value, stride)
            }
        } else {
            let oi = ecs_column_index(old_arch, c.hash)
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]), addr(old_arch.columns[oi].data[info.row * old_arch.columns[oi].stride]), c.stride)
            }
        }
    }
    arch_remove_row(old_arch, info.row)
    g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = info.generation, archetype = new_idx, row = nrow)
    g_ecs.version += 1ul
}

def public BeginAttachBatch(eid : Entity) {
    //! Opens the batch for one `Attach<S>`. Inside a pass the adds queue as usual, so the
    //! generated Attach calls this unconditionally and `EndAttachBatch` is a no-op then.
    if (g_attach_batch.active) {
        if (g_attach_batch.eid != eid) {
            panic("ecs: an attach batch is already open for another entity")
        }
        g_attach_batch.depth += 1
        return
    }
    if (g_ecs.in_pass != 0) return
    BatchReset()
    g_attach_batch.active = true
    g_attach_batch.eid = eid
    g_attach_batch.depth = 1
}

def public EndAttachBatch() {
    //! Applies every buffered component in one archetype migration.
    if (!g_attach_batch.active) return
    g_attach_batch.depth -= 1
    if (g_attach_batch.depth > 0) return
    g_attach_batch.active = false
    let e = g_attach_batch.eid
    if (empty(g_attach_batch.hashes) || !ecs_is_alive(e)) {
        BatchReset()
        return
    }
    let slot = ecs_entity_index(e)
    let info = g_ecs.entity_lookup[slot]
    var old_arch & = ecs_archetype(info.archetype)

    var hashes & = g_ecs.scratch_h
    var strides & = g_ecs.scratch_s
    hashes |> clear
    strides |> clear
    for (i in range(length(old_arch.types))) {
        hashes |> push(old_arch.types[i])
        strides |> push(old_arch.columns[i].stride)
    }
    // The batch hashes are few; insert them into the sorted set by hand.
    for (bi in range(length(g_attach_batch.hashes))) {
        let h = g_attach_batch.hashes[bi]
        let s = g_attach_batch.strides[bi]
        var pos = length(hashes)
        for (i in range(length(hashes))) {
            if (h < hashes[i]) {
                pos = i
                break
            }
        }
        hashes |> push(h)
        strides |> push(s)
        var j = length(hashes) - 1
        while (j > pos) {
            hashes[j] = hashes[j - 1]
            strides[j] = strides[j - 1]
            j -= 1
        }
        hashes[pos] = h
        strides[pos] = s
    }

    let new_idx = archetype_make(hashes, strides)
    var new_arch & = ecs_archetype(new_idx)
    let nrow = arch_append_row(new_arch, slot)
    for (c in new_arch.columns) {
        var found = -1
        for (bi in range(length(g_attach_batch.hashes))) {
            if (g_attach_batch.hashes[bi] == c.hash) {
                found = bi
                break
            }
        }
        if (found >= 0) {
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]),
                    addr(g_attach_batch.data[g_attach_batch.offsets[found]]), c.stride)
            }
        } else {
            let oi = ecs_column_index(old_arch, c.hash)
            unsafe {
                memcpy(addr(c.data[nrow * c.stride]),
                    addr(old_arch.columns[oi].data[info.row * old_arch.columns[oi].stride]), c.stride)
            }
        }
    }
    arch_remove_row(old_arch, info.row)
    g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = info.generation, archetype = new_idx, row = nrow)
    g_ecs.version += 1ul
    BatchReset()
}

[unsafe_operation]
def public ecs_add_any(e : Entity; t : type<auto(TT)>; value : void?) {
    add_impl(e, ecs_hash(type<TT>), int(typeinfo sizeof(type<TT -const>)), value)
}

def private remove_impl(var e : Entity; hash : uint64) {
    //! Removes a component; the entity migrates to the archetype without it. During a pass it
    //! is queued.
    if (g_ecs.in_pass != 0) {
        QueueComponentRemove(e, hash)
        return
    }
    if (!ecs_is_alive(e)) return
    let slot = ecs_entity_index(e)
    let info = g_ecs.entity_lookup[slot]
    var old_arch & = ecs_archetype(info.archetype)
    let ci = ecs_column_index(old_arch, hash)
    if (ci < 0) return
    var hashes & = g_ecs.scratch_h
    var strides & = g_ecs.scratch_s
    hashes |> clear
    strides |> clear
    for (i in range(length(old_arch.types))) {
        let t = old_arch.types[i]
        if (t == hash) continue
        hashes |> push(t)
        strides |> push(old_arch.columns[i].stride)
    }
    let new_idx = archetype_make(hashes, strides)
    var new_arch & = ecs_archetype(new_idx)
    let nrow = arch_append_row(new_arch, slot)
    for (c in new_arch.columns) {
        let oi = ecs_column_index(old_arch, c.hash)
        unsafe {
            memcpy(addr(c.data[nrow * c.stride]), addr(old_arch.columns[oi].data[info.row * old_arch.columns[oi].stride]), c.stride)
        }
    }
    arch_remove_row(old_arch, info.row)
    g_ecs.entity_lookup[slot] = EcsEntityInfo(generation = info.generation, archetype = new_idx, row = nrow)
    g_ecs.version += 1ul
}

[unsafe_operation]
def public ecs_remove_any(e : Entity; t : type<auto(TT)>) {
    remove_impl(e, ecs_hash(type<TT>))
}

[unsafe_operation]
def public ecs_has_any(t : type<auto(TT)>; e : Entity) : bool {
    if (!ecs_is_alive(e)) return false
    let info = g_ecs.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs_archetype(info.archetype)
    return ecs_column_index(arch, ecs_hash(type<TT>)) >= 0
}

[unsafe_operation]
def public ecs_get_into(t : type<auto(TT)>; e : Entity; var out : TT) {
    //! Copies the component into `out`; leaves `out` untouched when the entity lacks it.
    if (!ecs_is_alive(e)) return
    let info = g_ecs.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs_archetype(info.archetype)
    let ci = ecs_column_index(arch, ecs_hash(type<TT>))
    if (ci < 0) return
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[info.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
}

//! Entity handles travel as their raw 64-bit value: the handle is a number, and a distinct
//! type needs its own serializer for `@live` variables, tables and archives.
def public serialize(var arch : archive::Archive; var value : Entity) {
    var raw = *value
    archive::serialize(arch, raw)
    value = Entity(raw)
}

// ---------------------------------------------------------------- value access
//
// A POD component lives in an archetype column; a component that owns das-managed values
// (string, array, table) lives in a typed side table of its declaring module. The per-entity
// helpers below must not care which, so the declaring macro registers an accessor for the
// side-table kind and the helpers route by hash.

//! Typed side-table access to one component.
struct public EcsValueAccess {
    get    : lambda<(eid : EntityId; out : void?) : bool>
    set    : lambda<(eid : EntityId; value : void?) : void>
    ensure : lambda<(eid : EntityId) : void>
    remove : lambda<(eid : EntityId) : void>
}

var private g_value_access : table<uint64; EcsValueAccess>

def public RegisterValueAccess(hash : uint64; access : EcsValueAccess) {
    //! Called from the generated `[init]` of a GC-owning `[Component]`.
    g_value_access[hash] = access
}

// ---------------------------------------------------------------- world state
//
// `ecs_snapshot` copies the archetype bytes. A component that owns das-managed values
// (string, array, table) lives in a typed side table instead, and a side table is a module
// global that a reload replaces: it must be archived on its own. Every declaring macro
// registers one chunk per side table, and `LiveEcs` writes the snapshot plus the chunks.

//! One GC side table of the world: a name to match it across generations plus the two
//! archive directions.
struct public EcsStateChunk {
    name : string
    save : lambda<(var out : array<uint8>) : void>
    load : lambda<(var data : array<uint8>) : void>
}

var public g_ecs_state_chunks : array<EcsStateChunk>

def public RegisterStateChunk(chunk : EcsStateChunk) {
    //! Called from the generated `[init]` of a GC-owning `[Component]`/`[Script]` field.
    g_ecs_state_chunks |> push(chunk)
}

//! Saves every registered side table: its name and its bytes. A side table is a module
//! global that a reload or a Play session replaces, so it travels beside the snapshot.
def public SaveStateChunks(var names : array<string>; var data : array<array<uint8>>) {
    for (i in range(length(g_ecs_state_chunks))) {
        let chunk & = unsafe(g_ecs_state_chunks[i])
        var bytes : array<uint8>
        chunk.save(bytes)
        names |> push(chunk.name)
        data |> push_clone(bytes)
    }
}

//! Restores side tables saved by `SaveStateChunks`, matching by name: a new generation has
//! its own tables and the order may differ.
def public LoadStateChunks(names : array<string>; var data : array<array<uint8>>) {
    for (i in range(length(names))) {
        if (i >= length(data)) {
            break
        }
        let idx = FindStateChunk(names[i])
        if (idx < 0) {
            continue
        }
        let chunk & = unsafe(g_ecs_state_chunks[idx])
        chunk.load(data[i])
    }
}

//! Chunk registered under `name`, -1 when the new generation has no such table.
def public FindStateChunk(name : string) : int {
    for (i in range(length(g_ecs_state_chunks))) {
        if (g_ecs_state_chunks[i].name == name) {
            return i
        }
    }
    return -1
}

// ---------------------------------------------------------------- per-entity access
//
// One entity, one component, no query block: what an editor panel, a spawn callback or a
// gameplay rule outside a system needs. A hot loop belongs in `query()` instead, which
// resolves the column once per archetype.

//! Raw 64-bit handle: the low half is the slot index, the high half the generation. Packing
//! numbers instead of reinterpreting keeps the LLVM JIT happy and lets C++ take an entity id
//! as a plain `uint64`.
def public EcsRaw(e : EntityId) : uint64 {
    return *e
}

def public EcsFromRaw(raw : uint64) : EntityId {
    return Entity(raw)
}

//! True while the handle names a live entity.
def public EcsIsAlive(e : EntityId) : bool {
    return ecs_is_alive(e)
}

//! True when the entity carries the component `TT`.
def public EcsHas(e : EntityId; t : type<auto(TT)>) : bool {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        var probe <- default<TT -const>
        return g_value_access[hash].get(e, unsafe(addr(probe)))
    }
    return unsafe(ecs_has_any(type<TT>, e))
}

//! Copy of the component; the default value when the entity does not carry it.
def public EcsGet(e : EntityId; t : type<auto(TT)>) : TT {
    var out <- default<TT -const>
    EcsTryGet(e, type<TT>, out)
    return out
}

//! Copies the component into `out`; false (and `out` untouched) when it is missing.
def public EcsTryGet(e : EntityId; t : type<auto(TT)>; var out : TT) : bool {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        return g_value_access[hash].get(e, unsafe(addr(out)))
    }
    if (!unsafe(ecs_has_any(type<TT>, e))) return false
    unsafe {
        ecs_get_into(type<TT>, e, out)
    }
    return true
}

//! Writes the component, adding it when the entity does not carry it yet. Immediate: a
//! structural change inside a pass is refused, queue it with `EcsAdd` instead.
def public EcsSet(e : EntityId; value : auto(TT)) {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].set(e, unsafe(addr(value)))
        return
    }
    unsafe {
        ecs_add_any(e, type<TT>, unsafe(addr(value)))
    }
}

//! Queues a component add with this value; `commit()` applies it. A side-table component has
//! no archetype row to move, so it is written immediately.
def public EcsAdd(e : EntityId; value : auto(TT)) {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].set(e, unsafe(addr(value)))
        return
    }
    unsafe {
        ecs_queue_add(e, type<TT>, unsafe(addr(value)))
    }
}

//! Adds the component with its default value when it is missing. Immediate, like `EcsSet`.
def public EcsEnsure(e : EntityId; t : type<auto(TT)>) {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].ensure(e)
        return
    }
    if (unsafe(ecs_has_any(type<TT>, e))) return
    var v <- default<TT -const>
    unsafe {
        ecs_add_any(e, type<TT>, addr(v))
    }
}

//! Queues a component removal; `commit()` applies it.
def public EcsRemove(e : EntityId; t : type<auto(TT)>) {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].remove(e)
        return
    }
    unsafe {
        ecs_queue_remove(e, type<TT>)
    }
}

//! Removes the component now, without the queue.
def public EcsRemoveNow(e : EntityId; t : type<auto(TT)>) {
    let hash = ecs_hash(type<TT>)
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].remove(e)
        return
    }
    unsafe {
        ecs_remove_any(e, type<TT>)
    }
}

//! Removes a component by its type hash. The text layer names types, not statically typed
//! components, so a removal override resolves the name to a hash and lands here.
def public EcsRemoveHash(e : EntityId; hash : uint64) {
    if (key_exists(g_value_access, hash)) {
        g_value_access[hash].remove(e)
        return
    }
    unsafe {
        remove_impl(e, hash)
    }
}

//! Applies the structural queue: the barrier between "I edited entities" and "queries see
//! it". Value writes need no commit; adds, removals, destroys and pair changes do.
def public commit() {
    ecs_commit()
}

//! Address of the component inside archetype storage, null when the entity lacks it.
//! Valid until the next structural change that moves the entity; the Inspector draws one
//! value in place and never keeps the pointer. A side-table component is not addressed this
//! way: its catalog row returns the table entry instead.
[unsafe_operation]
def public EcsPtr(e : EntityId; t : type<auto(TT)>) : void? {
    if (!ecs_is_alive(e)) return null
    let info = g_ecs.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs_archetype(info.archetype)
    let ci = ecs_column_index(arch, ecs_hash(type<TT>))
    if (ci < 0) return null
    return unsafe(addr(arch.columns[ci].data[info.row * arch.columns[ci].stride]))
}

// ---------------------------------------------------------------- raw-id access
//
// Synthetic ids (relationship pairs) are not `type<T>` values: the target is a runtime
// entity, so one id is created per (relationship, target). These entry points take the hash
// and stride directly and share the same archetype columns as typed components.

def public ecs_entity_archetype(e : Entity) : int {
    //! Archetype index of a live entity, -1 when the handle is dead.
    if (!ecs_is_alive(e)) return -1
    return g_ecs.entity_lookup[ecs_entity_index(e)].archetype
}

[unsafe_operation]
def public ecs_add_raw(e : Entity; hash : uint64; stride : int; value : void?) {
    //! Adds or overwrites a component addressed by a synthetic id.
    add_impl(e, hash, stride, value)
}

def public ecs_remove_raw(e : Entity; hash : uint64) {
    //! Removes a component addressed by a synthetic id.
    remove_impl(e, hash)
}

def public ecs_has_raw(e : Entity; hash : uint64) : bool {
    //! True when the entity has the synthetic id.
    if (!ecs_is_alive(e)) return false
    let info = g_ecs.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs_archetype(info.archetype)
    return ecs_column_index(arch, hash) >= 0
}

[unsafe_operation]
def public ecs_get_raw_into(e : Entity; hash : uint64; out : void?) : bool {
    //! Copies the synthetic-id component into `out`; false when the entity lacks it.
    if (!ecs_is_alive(e) || out == null) return false
    let info = g_ecs.entity_lookup[ecs_entity_index(e)]
    var arch & = ecs_archetype(info.archetype)
    let ci = ecs_column_index(arch, hash)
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
    g_ecs.in_pass += 1
}

def public ecs_end_pass() {
    g_ecs.in_pass -= 1
    if (g_ecs.in_pass < 0) {
        g_ecs.in_pass = 0
        panic("ecs: ecs_end_pass without ecs_begin_pass")
    }
}

[unsafe_operation]
def public ecs_queue_add(e : Entity; t : type<auto(TT)>; value : void?) {
    //! Queues a component add; applied by `ecs_commit` at the barrier, in call order.
    QueueComponentAdd(e, ecs_hash(type<TT>), int(typeinfo sizeof(type<TT -const>)), value)
}

[unsafe_operation]
def public ecs_queue_remove(e : Entity; t : type<auto(TT)>) {
    //! Queues a component remove.
    QueueComponentRemove(e, ecs_hash(type<TT>))
}

def public ecs_queue_destroy(e : Entity) {
    //! Queues an entity destroy.
    QueueDestroy(e)
}

[unsafe_operation]
def public ecs_queue_pair_add(e : Entity; rel : uint64; target : Entity; stride : int; value : void?) {
    //! Queues a pair add; the generated `AddPair` queues automatically during a pass.
    QueuePairAdd(e, rel, target, stride, value)
}

def public ecs_queue_pair_remove(e : Entity; rel : uint64; target : Entity) {
    //! Queues a pair remove.
    QueuePairRemove(e, rel, target)
}

def public ecs_queue_depth() : int {
    return length(g_ecs.pending)
}

def public ecs_commit() {
    //! Applies the structural queue in order. Call it at the barrier, outside a pass.
    if (g_ecs.in_pass != 0) {
        panic("ecs: ecs_commit inside a pass; the barrier is after `ecs_end_pass`")
    }
    if (empty(g_ecs.pending)) return
    var queue <- g_ecs.pending
    var data <- g_ecs.pending_data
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
    g_ecs.pending_data |> clear
    delete queue
    delete data
}

def public DispatchScripts() {
    //! Publishes what the code before it queued: attach callbacks, pair/change notifications
    //! and events. This is the one place reactions run, so the caller decides when; a query or
    //! a system never publishes on its own.
    if (g_ecs.in_pass != 0) {
        panic("ecs: DispatchScripts inside a query pass")
    }
    if (g_system_depth != 0) {
        panic("ecs: DispatchScripts inside a system; call it after the system returns")
    }
    ecs_commit()
    for (f in g_barrier_hooks) {
        f |> invoke()
    }
}

def public ecs_barrier() {
    //! Old name of `DispatchScripts`, kept for explicit flushes in tests and tools.
    if (g_ecs.in_pass == 0 && g_system_depth == 0) {
        DispatchScripts()
    }
}

// ---------------------------------------------------------------- queries

def public ecs_query_archetypes(key : uint64; req : array<uint64>; without : array<uint64>) : array<int>& {
    //! Matching archetypes for a query, computed once and kept up to date by
    //! `archetype_register`. `key` covers both the required and the excluded terms.
    var found = g_ecs.query_lookup?[key] ?? 0
    if (found == 0) {
        var entry <- new EcsQueryEntry()
        for (h in req) {
            entry.req |> push(h)
        }
        for (h in without) {
            entry.without |> push(h)
        }
        for (ai in range(length(g_ecs.archetypes))) {
            var arch & = ecs_archetype(ai)
            if (QueryMatches(arch, entry.req, entry.without)) {
                entry.archetypes |> push(ai)
            }
        }
        found = length(g_ecs.queries) + 1
        g_ecs.queries |> push(entry)
        g_ecs.query_lookup[key] = found
    }
    var q & = unsafe(*(g_ecs.queries[found - 1]))
    unsafe {
        return <- q.archetypes
    }
}

// ---------------------------------------------------------------- pair-aware query

struct public QueryScope {
    //! Scope guard: ends the query pass and applies the structural queue on normal exit and on
    //! `return`. It does not publish: script reactions run only in `DispatchScripts`.
    active : bool
    def finalize {
        if (active) {
            ecs_end_pass()
            // Inside a system the queue belongs to the system scope: one structure per system.
            if (g_system_depth == 0) {
                ecs_commit()
            }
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
    //! A small runtime query: required and excluded components plus at most one pair term.
    components : array<uint64>
    without    : array<uint64>
    rel        : uint64
    target     : Entity
    has_pair   : bool
}

def public QueryKey(components : array<uint64>; without : array<uint64>) : uint64 {
    //! Cache key of both term lists. The separator keeps `[A]` + `[B]` distinct from
    //! `[A, B]` + `[]`; the lengths are mixed in last.
    var h = 0xcbf2_9ce4_8422_2325ul
    for (c in components) {
        h = (h ^ c) * 0x0000_0100_0000_01b3ul
    }
    h = (h ^ 0xFFFF_FFFF_FFFF_FFFFul) * 0x0000_0100_0000_01b3ul
    for (c in without) {
        h = (h ^ c) * 0x0000_0100_0000_01b3ul
    }
    return h ^ uint64(length(components)) ^ (uint64(length(without)) << 32ul)
}

def public QueryWith(var q : Query; t : type<auto(TT)>) {
    //! Adds a required component.
    q.components |> push(ecs_hash(type<TT>))
}

def public QueryWithHash(var q : Query; hash : uint64) {
    //! Adds a required component id directly (script markers, runtime terms).
    q.components |> push(hash)
}

def public QueryWithout(var q : Query; t : type<auto(TT)>) {
    //! Excludes every entity that has this component: the filter is resolved per archetype,
    //! so a matching row costs nothing extra.
    q.without |> push(ecs_hash(type<TT>))
}

def public QueryWithoutHash(var q : Query; hash : uint64) {
    //! Excludes a component id directly (script markers, runtime terms).
    q.without |> push(hash)
}

def public HasComponentWatchers(hash : uint64) : bool {
    //! True when any script subscribes to this component with [on_change].
    return key_exists(g_component_handlers, hash)
}

def public QueryPair(var q : Query; t : type<auto(RR)>; target : Entity = ECS_NULL_ENTITY) {
    //! Adds a pair term: `(R, target)` when `target` is alive, `(R, *)` otherwise.
    q.rel = ecs_hash(type<RR>)
    q.target = target
    q.has_pair = true
}

def private QueryPushRows(var rows : array<QueryRow>; var arch : EcsArchetype; ai : int; pair : uint64; target : Entity) {
    for (r in range(arch.size)) {
        rows |> push(QueryRow(eid = ecs_entity_of_slot(arch.entities[r]), arch = ai, row = r,
            pair = pair, target = target))
    }
}

def public QueryRows(var q : Query) : array<QueryRow> {
    //! Matching rows. Required and excluded components are filtered by the archetype cache; a
    //! pair term uses the pair/rel indexes, so `(R, target)` and `(R, *)` do not scan unrelated
    //! rows.
    var rows : array<QueryRow>
    q.components |> sort
    q.without |> sort
    if (!q.has_pair) {
        let key = QueryKey(q.components, q.without)
        for (ai in ecs_query_archetypes(key, q.components, q.without)) {
            var arch & = ecs_archetype(ai)
            QueryPushRows(rows, arch, ai, 0ul, ECS_NULL_ENTITY)
        }
        return <- rows
    }
    if (q.target != ECS_NULL_ENTITY) {
        let pair = PairHash(q.rel, q.target)
        for (ai in PairArchetypes(pair)) {
            var arch & = ecs_archetype(ai)
            if (!QueryMatches(arch, q.components, q.without)) continue
            QueryPushRows(rows, arch, ai, pair, q.target)
        }
        return <- rows
    }
    for (ai in RelArchetypes(q.rel)) {
        var arch & = ecs_archetype(ai)
        if (!QueryMatches(arch, q.components, q.without)) continue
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
    var arch & = ecs_archetype(row.arch)
    let ci = ecs_column_index(arch, ecs_hash(type<TT>))
    if (ci < 0) return false
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
    return true
}

def public QueryRowSet(var row : QueryRow; t : type<auto(TT)>; var value : TT) : bool {
    //! Writes a component back to this row; an unchanged value is not a change.
    if (!ecs_is_alive(row.eid)) return false
    var arch & = ecs_archetype(row.arch)
    let hash = ecs_hash(type<TT>)
    let ci = ecs_column_index(arch, hash)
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
    var arch & = ecs_archetype(row.arch)
    let ci = ecs_column_index(arch, row.pair)
    if (ci < 0) return false
    unsafe {
        memcpy(addr(out), addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), arch.columns[ci].stride)
    }
    return true
}

def public QueryRowSetPair(var row : QueryRow; t : type<auto(RR)>; var value : RR) : bool {
    //! Writes the matched pair's value back.
    if (row.pair == 0ul) return false
    var arch & = ecs_archetype(row.arch)
    let ci = ecs_column_index(arch, row.pair)
    if (ci < 0) return false
    unsafe {
        memcpy(addr(arch.columns[ci].data[row.row * arch.columns[ci].stride]), addr(value), arch.columns[ci].stride)
    }
    return true
}

[unsafe_operation]
def public ecs_view_ro(t : type<auto(TT)>; var col : EcsColumn; size : int) : array<TT -const -& -#> const {
    //! Const view for read-only query arguments; the `for` iterator binds const references.
    var v : array<TT -const -& -#>
    if (size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(col.data[0]), int64(size))
    }
    return <- v
}

[unsafe_operation]
def public ecs_entities_view(var arch : EcsArchetype) : array<uint -const -& -#> const {
    //! Entity slots of an archetype, for the `eid` query argument.
    var v : array<uint -const -& -#>
    if (arch.size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(arch.entities[0]), int64(arch.size))
    }
    return <- v
}

[unsafe_operation]
def public ecs_view(t : type<auto(TT)>; var col : EcsColumn; size : int) : array<TT -const -& -#> {
    //! Non-owning typed view over a column, `size` rows.
    var v : array<TT -const -& -#>
    if (size == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(col.data[0]), int64(size))
    }
    return <- v
}

// ---------------------------------------------------------------- component refs
//
// `EcsRef` is the flecs `ref<T>` equivalent: it caches where the component currently lives,
// so a hot loop does not repeat the entity -> archetype -> column lookup. A structural change
// bumps the world version and the next access re-resolves the row. The cached value is the
// (archetype, row, column) triple, never a raw pointer into a column: a column grows and
// moves its bytes, so only the row indices are stable until the next structural change.

struct public EcsRef {
    //! Cached address of one component or pair column.
    eid     : Entity
    hash    : uint64
    arch    : int
    row     : int
    col     : int
    version : uint64
    valid   : bool
}

def private ResolveEcsRef(var r : EcsRef) {
    r.valid = false
    r.arch = -1
    r.row = -1
    r.col = -1
    r.version = g_ecs.version
    if (!ecs_is_alive(r.eid)) return
    let info = g_ecs.entity_lookup[ecs_entity_index(r.eid)]
    r.arch = info.archetype
    r.row = info.row
    var arch & = ecs_archetype(r.arch)
    r.col = ecs_column_index(arch, r.hash)
    r.valid = r.col >= 0
}

def private TouchEcsRef(var r : EcsRef) {
    if (r.version != g_ecs.version) {
        ResolveEcsRef(r)
    }
}

def public MakeEcsRef(e : Entity; comp : type<auto(T)>) : EcsRef {
    var r = EcsRef(eid = e, hash = ecs_hash(type<T>))
    ResolveEcsRef(r)
    return r
}

def public MakeEcsRefHash(e : Entity; hash : uint64) : EcsRef {
    var r = EcsRef(eid = e, hash = hash)
    ResolveEcsRef(r)
    return r
}

def public EcsRefValid(var r : EcsRef) : bool {
    TouchEcsRef(r)
    return r.valid
}

def public EcsRefGet(var r : EcsRef; comp : type<auto(T)>) : T {
    //! Copy of the component through the cached row; panics when the entity lost it.
    //! A write goes through `EcsRefSet`, so a ref cannot dangle across a migration.
    TouchEcsRef(r)
    if (!r.valid) panic("ecs: EcsRef is invalid")
    var arch & = ecs_archetype(r.arch)
    var col & = unsafe(arch.columns[r.col])
    var out := default<T>
    unsafe {
        memcpy(addr(out), addr(col.data[r.row * col.stride]), int(typeinfo sizeof(type<T -const>)))
    }
    return out
}

def public EcsRefSet(var r : EcsRef; comp : type<auto(T)>; value : T) {
    //! Writes the value through the cached row and marks `[on_change]` subscribers.
    TouchEcsRef(r)
    if (!r.valid) panic("ecs: EcsRef is invalid")
    var arch & = ecs_archetype(r.arch)
    var col & = unsafe(arch.columns[r.col])
    unsafe {
        memcpy(addr(col.data[r.row * col.stride]), addr(value), int(typeinfo sizeof(type<T -const>)))
    }
    MarkChanged(r.eid, r.hash)
}

def public MakePairRef(e : Entity; rel : uint64; target : Entity) : EcsRef {
    //! Cached address of the `(rel, target)` pair value, used like a component ref.
    return MakeEcsRefHash(e, PairHash(rel, target))
}

// ---------------------------------------------------------------- snapshot

struct public EcsSnapshot {
    //! Whole-world byte copy: per archetype its key, rows and column bytes, plus the pair
    //! registry (a pair id is a hash, so the relationship and target cannot be recovered from
    //! the archetype id alone and must travel with the snapshot).
    keys         : array<uint64>
    //! Component hashes and strides per archetype, so a snapshot can rebuild an empty world
    //! instead of only refilling one that already has the same archetypes.
    types        : array<array<uint64>>
    strides      : array<array<int>>
    sizes        : array<int>
    entities     : array<array<uint>>
    data         : array<array<array<uint8>>>
    generations  : array<uint>
    free_indices : array<uint>
    high_water   : int
    alive        : int
    version      : uint64
    pair_ids     : array<uint64>
    pair_rels    : array<uint64>
    pair_targets : array<uint64>
    pair_strides : array<int>
    //! Script attach order per entity, flattened as (entity handle, script hash) runs. A
    //! snapshot is the world; losing this list would leave restored scripts without their
    //! event handlers, [on_change]/[on_pair] callbacks and [on_detach] teardown.
    script_eids   : array<uint64>
    script_hashes : array<uint64>
}

struct public EcsStats {
    //! Cheap counters for the debug overlay and tests.
    alive      : int
    slots      : int
    archetypes : int
    components : int
    pairs      : int
    pending    : int
    queries    : int
    bytes      : int    //! live row bytes across every column
}

def public ecs_snapshot() : EcsSnapshot {
    var snap : EcsSnapshot
    for (a in g_ecs.archetypes) {
        if (a == null) continue
        unsafe {
            var arch & = *a
            snap.keys |> push(arch.key)
            snap.types |> push_clone(arch.types)
            var strides : array<int>
            for (c in arch.columns) {
                strides |> push(c.stride)
            }
            snap.strides |> emplace(strides)
            snap.sizes |> push(arch.size)
            snap.entities |> push_clone(arch.entities)
            var cols : array<array<uint8>>
            for (c in arch.columns) {
                cols |> push_clone(c.data)
            }
            snap.data |> emplace(cols)
        }
    }
    snap.generations := g_ecs.generations
    snap.free_indices := g_ecs.free_indices
    snap.high_water = g_ecs.high_water
    snap.alive = g_ecs.alive
    snap.version = g_ecs.version
    for (id, info in keys(g_pairs), values(g_pairs)) {
        snap.pair_ids |> push(id)
        snap.pair_rels |> push(info.rel)
        snap.pair_targets |> push(uint64(*info.target))
        snap.pair_strides |> push(info.stride)
    }
    for (raw, scripts in keys(g_scripts_on), values(g_scripts_on)) {
        for (script in scripts) {
            snap.script_eids |> push(raw)
            snap.script_hashes |> push(script)
        }
    }
    return <- snap
}

def public ecs_restore(var snap : EcsSnapshot) {
    //! Rebuilds the whole world from a snapshot: archetypes are created from the stored
    //! component hashes, so a fresh world (after a reload or `ecs_reset`) restores as well as
    //! one that happens to have the same archetypes. Rebuilds the slot map, the pair registry
    //! and the pair indexes from the restored bytes.
    g_ecs.archetypes |> clear()
    g_ecs.archetype_lookup |> clear()
    g_ecs.queries |> clear()
    g_ecs.query_lookup |> clear()
    g_ecs.pending |> clear()
    g_ecs.pending_data |> clear()
    g_ecs.scratch_h |> clear()
    g_ecs.scratch_s |> clear()
    g_ecs.empty_idx = -1

    // The pair registry travels with the snapshot; the archetype index is rebuilt from it.
    clear(g_pairs)
    clear(g_pair_archs)
    clear(g_rel_archs)
    clear(g_target_pairs)
    clear(g_pair_changes)
    clear(g_dirty_components)
    clear(g_dirty_seen)
    // Script starts belong to the old world; the attach order itself is part of the world and
    // is restored below.
    clear(g_script_attach_queue)
    clear(g_script_attach_seen)
    clear(g_scripts_on)
    for (i in range(length(snap.script_eids))) {
        let eid = Entity(snap.script_eids[i])
        unsafe {
            g_scripts_on[uint64(*eid)] |> push(snap.script_hashes[i])
        }
    }
    for (i in range(length(snap.pair_ids))) {
        g_pairs[snap.pair_ids[i]] := PairInfo(rel = snap.pair_rels[i],
            target = Entity(snap.pair_targets[i]), stride = snap.pair_strides[i])
    }
    g_has_pairs = !empty(g_pairs)

    for (ai in range(length(snap.keys))) {
        var arch <- new EcsArchetype(key = snap.keys[ai])
        arch.types := snap.types[ai]
        arch.columns |> resize(length(arch.types))
        for (ci in range(length(arch.types))) {
            arch.columns[ci].hash = arch.types[ci]
            arch.columns[ci].stride = snap.strides[ai][ci]
            arch.columns[ci].data := snap.data[ai][ci]
        }
        arch.size = snap.sizes[ai]
        arch.entities := snap.entities[ai]
        g_ecs.archetypes |> push(arch)
        g_ecs.archetype_lookup[arch.key] = ai + 1
        IndexArchetype(ai)
        if (empty(arch.types)) {
            g_ecs.empty_idx = ai
        }
    }
    g_ecs.generations := snap.generations
    g_ecs.free_indices := snap.free_indices
    g_ecs.high_water = snap.high_water
    g_ecs.alive = snap.alive
    g_ecs.version = snap.version + 1ul

    g_ecs.entity_lookup |> resize(length(g_ecs.generations))
    for (i in range(length(g_ecs.generations))) {
        g_ecs.entity_lookup[i] = EcsEntityInfo(generation = g_ecs.generations[i], archetype = -1, row = -1)
    }
    // Rows moved since the snapshot was taken, so the slot map is rebuilt, not restored.
    for (ai in range(length(g_ecs.archetypes))) {
        var arch & = ecs_archetype(ai)
        for (row in range(arch.size)) {
            let slot = arch.entities[row]
            if (slot < uint(length(g_ecs.generations))) {
                g_ecs.entity_lookup[slot] = EcsEntityInfo(
                    generation = g_ecs.generations[slot], archetype = ai, row = row)
            }
        }
    }
}

def public ecs_stats() : EcsStats {
    var st = EcsStats(alive = g_ecs.alive, slots = g_ecs.high_water,
        archetypes = length(g_ecs.archetypes), queries = length(g_ecs.queries),
        pairs = length(g_pairs), pending = length(g_ecs.pending))
    var seen : array<uint64>
    var bytes = 0
    for (a in g_ecs.archetypes) {
        if (a == null) continue
        unsafe {
            var arch & = *a
            for (ci in range(length(arch.columns))) {
                bytes += length(arch.columns[ci].data)
            }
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
    st.components = length(seen)
    st.bytes = bytes
    return <- st
}

// ---------------------------------------------------------------- diagnostics

def public ecs_dump() : string {
    return build_string() $(var w) {
        w |> write("ecs: {g_ecs.alive} alive, {g_ecs.high_water} slots, {length(g_ecs.archetypes)} archetypes\n")
        for (qi in range(length(g_ecs.queries))) {
            var q & = unsafe(*(g_ecs.queries[qi]))
            w |> write("  query {qi}: {length(q.req)} types -> {length(q.archetypes)} archetypes\n")
        }
        for (ai in range(length(g_ecs.archetypes))) {
            var arch & = ecs_archetype(ai)
            w |> write("  archetype {ai}: {length(arch.types)} types, {arch.size} entities\n")
        }
    }
}

// ---------------------------------------------------------------- script layer
//
// The script layer: typed Ref handles, script registry, events, and relationship
// pairs. It lives in the same module as the storage so `ecs` is one import.

[template_structure(T), safe_when_uninitialized]
struct template Ref {
    //! Typed entity handle: an ecs entity handle plus a phantom script/component type.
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
    //! One script type: its type hash, marker, attach (marker + default fields + uses),
    //! full detach, fast cleanup, a copy of its non-POD field tables and the block payload
    //! the text layer stores (`<Script>__Data`: the original fields, not the components).
    script    : uint64
    marker    : uint64
    attach    : lambda<(eid : Entity) : void>
    detach    : lambda<(eid : Entity) : void>
    cleanup   : lambda<(eid : Entity) : void>
    copy      : lambda<(from : Entity; to : Entity) : void>
    capture_node : lambda<(var t : EcsTemplate; idx : int; eid : Entity) : void>
    data_name : string
    data_hash : uint64
}

struct HandlerRecord {
    //! One [on(Event)] handler: event type hash, owning script type hash, dispatch lambda.
    event  : uint64
    script : uint64
    fn     : lambda<(eid : Entity; evp : void?) : void>
}

struct NonPodRecord {
    //! A shared non-POD component: type hash, presence, erase and a deep copy for prefabs.
    hash  : uint64
    has   : lambda<(eid : Entity) : bool>
    erase : lambda<(eid : Entity) : void>
    copy  : lambda<(from : Entity; to : Entity) : bool>
}

var g_scripts : array<ScriptRecord>
var g_script_markers : table<uint64; uint64>
var g_script_uses : table<uint64; lambda<(eid : Entity) : void>>
//! [on_attach]/[on_detach] callbacks per script, in registration order.
var g_script_attach : table<uint64; array<lambda<(eid : Entity) : void>>>
var g_script_detach : table<uint64; array<lambda<(eid : Entity) : void>>>
var g_scripts_on : table<uint64; array<uint64>>   //! entity -> script hashes in attach order
var g_nonpod : array<NonPodRecord>
var g_handlers : array<HandlerRecord>
var g_handlers_by_event : table<uint64; array<HandlerRecord>>

//! One script attached since the last barrier. Its [on_attach] runs after the barrier applied
//! the queued field additions, so the handler sees the fields whether Attach ran inside a
//! pass or not.
struct ScriptAttachRecord {
    eid    : Entity
    script : uint64
}

var g_script_attach_queue : array<ScriptAttachRecord>
var g_script_attach_seen : table<uint64; bool>

struct EventRecord {
    //! One queued event: type hash, target entity and the event bytes.
    event : uint64
    eid   : Entity
    data  : array<uint8>
}

var g_events : array<EventRecord>

def RegisterScript(script : uint64; marker : uint64; attach : lambda<(eid : Entity) : void>;
                   detach : lambda<(eid : Entity) : void>; cleanup : lambda<(eid : Entity) : void>;
                   copy : lambda<(from : Entity; to : Entity) : void>;
                   capture_node : lambda<(var t : EcsTemplate; idx : int; eid : Entity) : void>; data_name : string;
                   data_hash : uint64) {
    //! Called from a generated [init] of every [Script].
    g_scripts |> push(ScriptRecord(script = script, marker = marker, attach = attach,
        detach = detach, cleanup = cleanup, copy = copy, capture_node = capture_node,
        data_name = data_name, data_hash = data_hash))
    g_script_markers[script] = marker
}

def public ScriptName(script : uint64) : string {
    for (r in g_scripts) {
        if (r.script == script) return r.data_name
    }
    return ""
}

def public ScriptDataHash(script : uint64) : uint64 {
    for (r in g_scripts) {
        if (r.script == script) return r.data_hash
    }
    return 0ul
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

def public RegisterScriptAttach(script : uint64; fn : lambda<(eid : Entity) : void>) {
    //! Called from the generated [init] of every [on_attach] method.
    unsafe {
        var list & = g_script_attach[script]
        list |> push(fn)
    }
}

def public RegisterScriptDetach(script : uint64; fn : lambda<(eid : Entity) : void>) {
    //! Called from the generated [init] of every [on_detach] method.
    unsafe {
        var list & = g_script_detach[script]
        list |> push(fn)
    }
}

def public RunScriptDetach(eid : Entity; script : uint64) {
    //! Runs the script's [on_detach] methods before its fields are removed. Called by the
    //! generated Detach<S> and by Destroy, so teardown is the same on both paths.
    if (!key_exists(g_script_detach, script)) return
    for (fn in g_script_detach[script]) {
        fn |> invoke(eid)
    }
}

def private ScriptAttachKey(eid : Entity; script : uint64) : uint64 {
    var h = 0xcbf2_9ce4_8422_2325ul
    h = (h ^ uint64(*eid)) * 0x0000_0100_0000_01b3ul
    h = (h ^ script) * 0x0000_0100_0000_01b3ul
    return h
}

def public QueueScriptAttached(eid : Entity; script : uint64) {
    //! Called by the generated Attach<S> when the script marker was absent. Coalesced per
    //! (entity, script): an attach queued twice before the barrier starts the script once.
    let key = ScriptAttachKey(eid, script)
    if (g_script_attach_seen?[key] ?? false) return
    g_script_attach_seen[key] = true
    g_script_attach_queue |> push(ScriptAttachRecord(eid = eid, script = script))
}

def private DispatchScriptAttached() {
    //! Runs [on_attach] for the scripts that are attached at the barrier. A script detached
    //! before the barrier is skipped; a handler may attach another script, which waits for
    //! the next barrier (the queue was snapshotted).
    if (empty(g_script_attach_queue)) return
    var queue <- g_script_attach_queue
    clear(g_script_attach_seen)
    for (q in queue) {
        if (!ecs_is_alive(q.eid) || !HasScript(q.eid, q.script)) continue
        if (!key_exists(g_script_attach, q.script)) continue
        for (fn in g_script_attach[q.script]) {
            fn |> invoke(q.eid)
        }
    }
}

[init]
def ecs_register_script_attach_barrier() {
    //! Registered before the event hook, so all scripts of a spawned batch have started
    //! before the first event is delivered in that barrier.
    RegisterBarrierHook(@() {
        DispatchScriptAttached()
    })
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

def UnregisterAttached(eid : Entity; script : uint64) : bool {
    //! Removes a script from the entity's attach order. True when it was there, so the
    //! generated Detach<S> runs [on_detach] exactly once.
    let key = uint64(*eid)
    if (!key_exists(g_scripts_on, key)) return false
    unsafe {
        var list & = g_scripts_on[key]
        for (i in range(length(list))) {
            if (list[i] == script) {
                list |> erase(i)
                return true
            }
        }
    }
    return false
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

def public DetachScriptByHash(e : Entity; script : uint64) {
    for (r in g_scripts) {
        if (r.script == script) {
            r.detach |> invoke(e)
            return
        }
    }
}

def private ClearScriptsOn(eid : Entity) {
    g_scripts_on |> erase(uint64(*eid))
}

def RegisterNonPod(hash : uint64; has : lambda<(eid : Entity) : bool>;
                   erase : lambda<(eid : Entity) : void>;
                   copy : lambda<(from : Entity; to : Entity) : bool>) {
    g_nonpod |> push(NonPodRecord(hash = hash, has = has, erase = erase, copy = copy))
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
    let nested = g_ecs.in_pass != 0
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
def ecs_register_event_barrier() {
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

var g_system_depth : int

def public BeginSystem() {
    g_system_depth += 1
}

def public EndSystem() {
    g_system_depth -= 1
    if (g_system_depth < 0) {
        g_system_depth = 0
        panic("ecs: EndSystem without BeginSystem")
    }
}

//! Scope guard of one system call. The structural queue is applied at the end of the system,
//! not at each query inside it, so one system sees one consistent structure. Publishing to
//! scripts is a separate, explicit `DispatchScripts`.
struct public SystemScope {
    live : bool = true
    def finalize {
        if (!live) return
        EndSystem()
        ecs_commit()
    }
}

def public BeginSystemScope() : SystemScope {
    //! Opens a system: `[system]` generates this in the zero-argument overload it adds.
    BeginSystem()
    return <- SystemScope()
}

def public HasHash(eid : Entity; hash : uint64) : bool {
    //! True when the entity has the component type with this hash.
    if (!ecs_is_alive(eid)) return false
    let slot = ecs_entity_index(eid)
    let info = g_ecs.entity_lookup[slot]
    var arch & = ecs_archetype(info.archetype)
    return ecs_column_index(arch, hash) >= 0
}

def public HasScript(eid : Entity; script : uint64) : bool {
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
//     PairHash(rel, target) = mix(rel, target) | ECS_SYNTHETIC_BIT
//
// The target is part of the id, so a reused slot with a new generation never matches an old
// pair. The archetype is shared by every source that has the same `(rel, target)` pair; pair
// data, if any, is a POD value stored in the pair's column (migration copies it like any
// component).

let public ECS_ON_DELETE_REMOVE : uint8 = 0
let public ECS_ON_DELETE_DELETE : uint8 = 1
let public ECS_ON_DELETE_PANIC : uint8 = 2

struct RelationshipInfo {
    //! Static behavior of one relationship type.
    name             : string
    exclusive        : bool
    transitive       : bool
    symmetric        : bool
    reflexive        : bool
    acyclic          : bool
    oneof            : bool   //! target must be a `TypeEntity` (a component/tag id)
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
//! Default-value add per relationship type, registered by [Relationship]. Tools that know only
//! the hash (the editor's relation picker) add a pair through this table.
var g_rel_add : table<uint64; lambda<(eid : Entity; target : Entity) : void>>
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
    return h | ECS_SYNTHETIC_BIT
}

def public IsPairHash(id : uint64) : bool {
    return (id & ECS_SYNTHETIC_BIT) != 0ul
}

def public RelationshipOf(rel : uint64) : RelationshipInfo {
    //! Traits of a relationship; an unregistered relationship behaves like a plain tag.
    if (key_exists(g_relationships, rel)) {
        return g_relationships[rel]
    }
    return RelationshipInfo(name = "?", oneof = false, on_delete_target = ECS_ON_DELETE_REMOVE)
}

def public RegisterRelationship(rel : uint64; name : string; exclusive : bool; transitive : bool;
                                symmetric : bool; reflexive : bool; acyclic : bool; oneof : bool;
                                on_delete_target : uint8) {
    //! Called from the generated `[init]` of every `[Relationship]`.
    g_relationships[rel] = RelationshipInfo(name = name, exclusive = exclusive, transitive = transitive,
        symmetric = symmetric, reflexive = reflexive, acyclic = acyclic, oneof = oneof,
        on_delete_target = on_delete_target)
}

def public RegisterRelationshipAdd(rel : uint64; add : lambda<(eid : Entity; target : Entity) : void>) {
    //! Called from the generated `[init]` of every `[Relationship]`: adds the pair with the
    //! relationship's default value, so a hash-only caller does not need the type.
    g_rel_add[rel] = add
}

def public AddRelationshipByHash(eid : Entity; rel : uint64; target : Entity) : bool {
    //! Adds a pair with the relationship's default value. False when `rel` is not a
    //! registered relationship. The caller owns the aliveness checks (AddPair panics).
    if (!key_exists(g_rel_add, rel)) return false
    g_rel_add[rel] |> invoke(eid, target)
    return true
}

def public FindRelationship(name : string) : uint64 {
    //! Hash of a relationship by its declared name; 0 when there is no such type.
    for (rel, info in keys(g_relationships), values(g_relationships)) {
        if (info.name == name) {
            return rel
        }
    }
    return 0ul
}

def public RelationshipHashes() : array<uint64> {
    //! Every registered relationship type, sorted by name. A stable order is what a UI needs:
    //! registration order depends on module requires.
    var res : array<uint64>
    var names : array<string>
    for (rel, info in keys(g_relationships), values(g_relationships)) {
        res |> push(rel)
        names |> push(info.name)
    }
    for (i in range(1, length(res))) {
        var j = i
        while (j > 0 && names[j - 1] > names[j]) {
            let tmp = res[j - 1]
            res[j - 1] = res[j]
            res[j] = tmp
            let tmpName = names[j - 1]
            names[j - 1] = names[j]
            names[j] = tmpName
            j -= 1
        }
    }
    return <- res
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
    //! Teaches the pair indexes about a newly created archetype. Registered as an ecs
    //! observer, so a pair survives migration into a new component set automatically.
    if (!g_has_pairs || ai < 0) return
    var arch & = ecs_archetype(ai)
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
def ecs_register_notification_barrier() {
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

def public RemoveAllPairsTo(rel : uint64; target : Entity) : int {
    //! Drops every `(rel, target)` pair: `(rel, target)` wildcard in the source direction.
    var sources <- SourcesOfPair(PairHash(rel, target))
    for (s in sources) {
        RemovePairValue(s, rel, target)
    }
    return length(sources)
}

def public RemoveAllOn(e : Entity; rel : uint64) : int {
    //! Drops every target of `rel` on one entity: `(rel, *)` wildcard.
    var targets <- TargetsOfHash(e, rel)
    for (t in targets) {
        RemovePairValue(e, rel, t)
    }
    return length(targets)
}

def public RemoveAllPairs(rel : uint64) : int {
    //! Drops every pair of the relationship across the whole world: `(rel, *)` for all sources.
    var eids : array<Entity>
    var targets : array<Entity>
    for (ai in RelArchetypes(rel)) {
        var arch & = ecs_archetype(ai)
        for (id in arch.types) {
            if (!IsPairHash(id)) continue
            if (!key_exists(g_pairs, id)) continue
            if (g_pairs[id].rel != rel) continue
            let tgt = g_pairs[id].target
            for (row in range(arch.size)) {
                eids |> push(ecs_entity_of_slot(arch.entities[row]))
                targets |> push(tgt)
            }
        }
    }
    for (i in range(length(eids))) {
        RemovePairValue(eids[i], rel, targets[i])
    }
    return length(eids)
}

def public DeleteWithHash(hash : uint64) : int {
    //! Destroys every entity that has the component (or pair) id.
    var eids : array<Entity>
    for (ai in range(length(g_ecs.archetypes))) {
        var arch & = ecs_archetype(ai)
        if (ecs_column_index(arch, hash) < 0) continue
        for (row in range(arch.size)) {
            eids |> push(ecs_entity_of_slot(arch.entities[row]))
        }
    }
    for (e in eids) {
        if (ecs_is_alive(e)) Destroy(e)
    }
    return length(eids)
}

def public DeleteWith(comp : type<auto(T)>) : int {
    return DeleteWithHash(ecs_hash(type<T>))
}

def public DeleteWithScript(script : uint64) : int {
    if (!key_exists(g_script_markers, script)) return 0
    return DeleteWithHash(g_script_markers[script])
}

def private DetachAllScripts(e : Entity) {
    let scripts <- ScriptsOn(e)
    for (s in scripts) {
        for (r in g_scripts) {
            if (r.script == s) {
                r.detach |> invoke(e)
                break
            }
        }
    }
}

def public RemoveAll(e : Entity) : int {
    //! Removes every component and pair from a live entity, keeping the entity and its
    //! scripts' side-table cleanup consistent (scripts are detached first).
    if (!ecs_is_alive(e)) return 0
    DetachAllScripts(e)
    var hashes : array<uint64>
    let ai = ecs_entity_archetype(e)
    var arch & = ecs_archetype(ai)
    for (id in arch.types) {
        hashes |> push(id)
    }
    for (h in hashes) {
        if (IsPairHash(h) && key_exists(g_pairs, h)) {
            let info = g_pairs[h]
            RemovePairValue(e, info.rel, info.target)
        } else {
            remove_impl(e, h)
        }
    }
    return length(hashes)
}

def public SourcesOfPair(pair : uint64) : array<Entity> {
    //! Entities that have this exact pair. One entity lives in one archetype, so no duplicates.
    var res : array<Entity>
    for (ai in PairArchetypes(pair)) {
        var arch & = ecs_archetype(ai)
        let ci = ecs_column_index(arch, pair)
        if (ci < 0) continue
        for (row in range(arch.size)) {
            res |> push(ecs_entity_of_slot(arch.entities[row]))
        }
    }
    return <- res
}

def public PairsOn(eid : Entity) : array<uint64> {
    //! Pair ids carried by the entity, in archetype column order; empty when it has none.
    //! `PairRelationship`/`PairTarget` decode one; the editor's relation view walks this.
    var res : array<uint64>
    let ai = ecs_entity_archetype(eid)
    if (ai < 0) return <- res
    var arch & = ecs_archetype(ai)
    for (id in arch.types) {
        if (IsPairHash(id) && key_exists(g_pairs, id)) {
            res |> push(id)
        }
    }
    return <- res
}

def public TargetsOfHash(eid : Entity; rel : uint64) : array<Entity> {
    //! Stored targets of `rel` on one entity, in archetype type order.
    var res : array<Entity>
    let ai = ecs_entity_archetype(eid)
    if (ai < 0) return <- res
    var arch & = ecs_archetype(ai)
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
    let ai = ecs_entity_archetype(eid)
    if (ai < 0) return ECS_NULL_ENTITY
    var arch & = ecs_archetype(ai)
    for (id in arch.types) {
        if (!IsPairHash(id)) continue
        if (!key_exists(g_pairs, id)) continue
        if (g_pairs[id].rel == rel) return g_pairs[id].target
    }
    return ECS_NULL_ENTITY
}

def public HasPairAny(eid : Entity; rel : uint64) : bool {
    let ai = ecs_entity_archetype(eid)
    if (ai < 0) return false
    var arch & = ecs_archetype(ai)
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
    return ecs_has_raw(eid, PairHash(rel, target))
}

def public GetPairValue(eid : Entity; rel : uint64; target : Entity; out : void?) : bool {
    //! Copies the pair's POD value into `out`; false when the pair is absent.
    if (!ecs_is_alive(eid)) return false
    return unsafe(ecs_get_raw_into(eid, PairHash(rel, target), out))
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
        panic("ecs: AddPair on a dead entity")
    }
    if (target == ECS_NULL_ENTITY || !ecs_is_alive(target)) {
        panic("ecs: AddPair with a dead target")
    }
    if (g_ecs.in_pass != 0) {
        QueuePairAdd(eid, rel, target, stride, value)
        return
    }
    let info = RelationshipOf(rel)
    if (info.oneof && !IsStaticEntity(target)) {
        panic("ecs: relationship '{info.name}' is oneof; target must be a type entity")
    }
    if (info.exclusive) {
        let old <- TargetsOfHash(eid, rel)
        for (other in old) {
            if (other != target) {
                RemovePairValue(eid, rel, other)
            }
        }
    }
    if (info.acyclic && WouldCycle(rel, eid, target)) {
        panic("ecs: relationship '{info.name}' is acyclic; adding ({eid} -> {target}) would close a cycle")
    }
    let pair = PairHash(rel, target)
    let existed = ecs_has_raw(eid, pair)
    RegisterPair(pair, rel, target, stride)
    unsafe {
        ecs_add_raw(eid, pair, stride, value)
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
            ecs_add_raw(target, rev, stride, value)
        }
    }
}

def public RemovePairValue(eid : Entity; rel : uint64; target : Entity) {
    //! Removes one `(rel, target)` pair; a symmetric relationship also drops the reverse.
    if (g_ecs.in_pass != 0) {
        QueuePairRemove(eid, rel, target)
        return
    }
    let info = RelationshipOf(rel)
    let pair = PairHash(rel, target)
    let existed = ecs_has_raw(eid, pair)
    ecs_remove_raw(eid, pair)
    if (info.symmetric && ecs_is_alive(target) && target != eid) {
        ecs_remove_raw(target, PairHash(rel, eid))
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
    let h = ecs_hash(type<RR>)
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
        if (info.on_delete_target == ECS_ON_DELETE_DELETE) {
            for (src in sources) {
                if (src == target) continue
                Destroy(src)
            }
        } elif (info.on_delete_target == ECS_ON_DELETE_PANIC) {
            var liveSources = 0
            for (src in sources) {
                if (src != target) {
                    liveSources += 1
                }
            }
            if (liveSources != 0) {
                panic("ecs: entity {target} is the target of relationship '{info.name}' with on_delete_target = panic")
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
def ecs_relationship_index_init() {
    ecs_on_archetype(@(ai : int) {
        IndexArchetype(ai)
    })
    ecs_on_reset(@() {
        ClearPairIndexes()
    })
}

def Destroy(eid : Entity) {
    //! Detaches every registered script (including side tables), applies relationship cleanup
    //! and destroys the row in one archetype removal. During a pass it is queued.
    if (!ecs_is_alive(eid)) return
    if (IsStaticEntity(eid)) {
        panic("ecs: Destroy on a type entity; type ids live as long as the world")
    }
    if (g_ecs.in_pass != 0) {
        QueueDestroy(eid)
        return
    }
    let key = uint64(*eid)
    if (g_destroying?[key] ?? false) return
    g_destroying[key] = true
    // Teardown runs in reverse attach order, like nested destructors, and before the fields
    // are gone. Each script is unregistered just before its hook, so a handler still sees the
    // scripts that have not torn down yet, and a nested Detach<S> on itself is a no-op.
    let attached <- ScriptsOn(eid)
    var ai = length(attached) - 1
    while (ai >= 0) {
        let script = attached[ai]
        if (UnregisterAttached(eid, script)) {
            RunScriptDetach(eid, script)
        }
        ai -= 1
    }
    // Cleanup follows the snapshot, not the live markers: a detach handler may have detached
    // another script, but its non-POD side tables still belong to this entity.
    for (script in attached) {
        for (r in g_scripts) {
            if (r.script == script) {
                r.cleanup |> invoke(eid)
                break
            }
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

// ---------------------------------------------------------------- type entities
//
// In flecs a pair target is an entity, and component/tag ids are entities too, so `(LockedBy,
// Door)` works. ecs has no entity per component type, so `TypeEntity` materializes one on
// demand: a static entity with no components, one per component hash. It lives in the empty
// archetype, is skipped by `DeleteWith`, and cannot be destroyed while the world is alive.

var g_type_entities : table<uint64; Entity>
var g_static_entities : table<uint64; bool>

def public TypeEntityHash(hash : uint64) : Entity {
    let found = g_type_entities?[hash] ?? ECS_NULL_ENTITY
    if (found != ECS_NULL_ENTITY && ecs_is_alive(found)) return found
    if (g_ecs.in_pass != 0) {
        panic("ecs: TypeEntity cannot be created inside a pass; resolve type ids before it")
    }
    let e = ecs_create()
    g_type_entities[hash] = e
    g_static_entities[uint64(*e)] = true
    return e
}

def public TypeEntity(comp : type<auto(T)>) : Entity {
    //! Stable entity id of a component/tag type, usable as a pair target: `(Rel, TypeEntity)`.
    return TypeEntityHash(ecs_hash(type<T>))
}

def public IsStaticEntity(e : Entity) : bool {
    return g_static_entities?[uint64(*e)] ?? false
}

// ---------------------------------------------------------------- hierarchy
//
// `ChildOf` is a built-in exclusive, acyclic relationship with `on_delete_target = "delete"`:
// destroying a parent destroys its subtree. The pair value is the sibling index, so ordered
// children migrate, snapshot and restore with the pair column instead of a side table.

struct public ChildOf {
    index : uint
}

struct public ChildOf__Pair {
    target : Entity
    value  : ChildOf = default<ChildOf>
}

struct public IsA {
    pad : uint8
}

struct public IsA__Pair {
    target : Entity
    value  : IsA = default<IsA>
}

struct public Prefab {
    pad : uint8
}

struct public Final {
    pad : uint8
}

var g_childof : uint64
var g_isa : uint64
var g_prefab_hash : uint64
var g_final_hash : uint64

def public ChildOfRel() : uint64 {
    return g_childof
}

def public IsARel() : uint64 {
    return g_isa
}

def private NextChildIndex(parent : Entity) : int {
    var maxIndex = -1
    for (c in ChildrenOf(parent)) {
        let idx = ChildIndexIn(parent, c)
        if (idx > maxIndex) {
            maxIndex = idx
        }
    }
    return maxIndex + 1
}

def public ChildIndexIn(parent : Entity; child : Entity) : int {
    //! Sibling index of `child` under `parent`, -1 when it is not a child.
    var v : ChildOf
    var ok = false
    unsafe {
        ok = GetPairValue(child, g_childof, parent, addr(v))
    }
    if (!ok) return -1
    return int(v.index)
}

def private WriteChildIndex(parent : Entity; child : Entity; index : uint) {
    let ai = ecs_entity_archetype(child)
    if (ai < 0) return
    var arch & = ecs_archetype(ai)
    let pair = PairHash(g_childof, parent)
    let ci = ecs_column_index(arch, pair)
    if (ci < 0) return
    let row = g_ecs.entity_lookup[ecs_entity_index(child)].row
    var v = index
    unsafe {
        memcpy(addr(arch.columns[ci].data[row * arch.columns[ci].stride]), addr(v),
            int(typeinfo sizeof(type<uint>)))
    }
}

def public AddChild(parent : Entity; child : Entity) : void {
    //! Appends `child` to `parent` at the end of the sibling order. Exclusive: the child is
    //! detached from its previous parent. A cycle panics.
    if (!ecs_is_alive(parent) || !ecs_is_alive(child)) {
        panic("ecs: AddChild on a dead entity")
    }
    if (parent == child) {
        panic("ecs: AddChild with itself")
    }
    if (HasPair(child, g_childof, parent)) return
    var v = ChildOf(index = uint(NextChildIndex(parent)))
    unsafe {
        AddPairValue(child, g_childof, parent, int(typeinfo sizeof(type<ChildOf>)), addr(v))
    }
}

def public RemoveChild(parent : Entity; child : Entity) {
    RemovePairValue(child, g_childof, parent)
}

def public ParentOf(e : Entity) : Entity {
    return TargetOfHash(e, g_childof)
}

def public ChildrenOf(parent : Entity) : array<Entity> {
    //! Direct children in sibling order. Sorted by the pair's `index` value.
    var res : array<Entity>
    if (!ecs_is_alive(parent)) return <- res
    let pair = PairHash(g_childof, parent)
    for (e in SourcesOfPair(pair)) {
        res |> push(e)
    }
    for (i in range(1, length(res))) {
        let item = res[i]
        let key = ChildIndexIn(parent, item)
        var j = i
        while (j > 0 && ChildIndexIn(parent, res[j - 1]) > key) {
            res[j] = res[j - 1]
            j -= 1
        }
        res[j] = item
    }
    return <- res
}

def public ArchetypeParent(var arch : EcsArchetype) : Entity {
    //! The parent shared by every entity of a child archetype, `ECS_NULL_ENTITY` otherwise.
    //! `ChildOf` is exclusive and the pair carries the target, so the parent is a property of
    //! the archetype and not of the row: one scan answers a whole batch of children.
    for (t in arch.types) {
        if (!IsPairHash(t)) continue
        if (!key_exists(g_pairs, t)) continue
        if (g_pairs[t].rel == g_childof) return g_pairs[t].target
    }
    return ECS_NULL_ENTITY
}

def public ChildrenInto(parent : Entity; var out : array<Entity>) {
    //! Direct children into a caller-owned buffer, without allocation and without sibling
    //! order. A pass that needs the set and not the order (world transform composition, for
    //! one) reuses one buffer for the whole walk instead of paying for a fresh sorted array
    //! per node: the sort costs a pair lookup per comparison and the array costs an
    //! allocation per node.
    out.clear()
    if (!ecs_is_alive(parent)) return
    let pair = PairHash(g_childof, parent)
    if (!key_exists(g_pair_archs, pair)) return
    for (ai in g_pair_archs[pair]) {
        var arch & = ecs_archetype(ai)
        let ci = ecs_column_index(arch, pair)
        if (ci < 0) continue
        for (row in range(arch.size)) {
            out |> push(ecs_entity_of_slot(arch.entities[row]))
        }
    }
}

def public HasChildren(parent : Entity) : bool {
    //! True when at least one entity names `parent` as its `ChildOf`. This is the cheap
    //! question a tree row asks before deciding whether it is a leaf: it reads the pair
    //! index and does not build and sort the child array the way `ChildrenOf` does.
    if (!ecs_is_alive(parent)) return false
    let pair = PairHash(g_childof, parent)
    if (!key_exists(g_pair_archs, pair)) return false
    for (ai in g_pair_archs[pair]) {
        var arch & = ecs_archetype(ai)
        if (ecs_column_index(arch, pair) >= 0 && arch.size > 0) return true
    }
    return false
}

def public ChildCount(parent : Entity) : int {
    return length(ChildrenOf(parent))
}

def public MoveChild(parent : Entity; child : Entity; at : int) : void {
    //! Reorders one child and renumbers its siblings from 0.
    var kids <- ChildrenOf(parent)
    var pos = -1
    for (i in range(length(kids))) {
        if (kids[i] == child) {
            pos = i
            break
        }
    }
    if (pos < 0) return
    kids |> erase(pos)
    var target = at
    if (target < 0) {
        target = 0
    }
    if (target > length(kids)) {
        target = length(kids)
    }
    var item = child
    kids |> emplace(item, target)
    for (i in range(length(kids))) {
        WriteChildIndex(parent, kids[i], uint(i))
    }
}

def public RootOf(e : Entity) : Entity {
    //! Walks `ChildOf` to the topmost ancestor (the entity itself when it has no parent).
    if (!ecs_is_alive(e)) return ECS_NULL_ENTITY
    var cur = e
    var guard = 0
    while (guard < 65536) {
        let p = ParentOf(cur)
        if (p == ECS_NULL_ENTITY) break
        cur = p
        guard += 1
    }
    return cur
}

def public DepthOf(e : Entity) : int {
    var depth = 0
    var cur = e
    var guard = 0
    while (guard < 65536) {
        let p = ParentOf(cur)
        if (p == ECS_NULL_ENTITY) break
        cur = p
        depth += 1
        guard += 1
    }
    return depth
}

def public IsDescendantOf(e : Entity; ancestor : Entity) : bool {
    //! True when `ancestor` is a strict ancestor of `e`.
    var cur = e
    var guard = 0
    while (guard < 65536) {
        let p = ParentOf(cur)
        if (p == ECS_NULL_ENTITY) return false
        if (p == ancestor) return true
        cur = p
        guard += 1
    }
    return false
}

def public AncestorsOf(e : Entity) : array<Entity> {
    var res : array<Entity>
    var cur = e
    var guard = 0
    while (guard < 65536) {
        let p = ParentOf(cur)
        if (p == ECS_NULL_ENTITY) break
        res |> push(p)
        cur = p
        guard += 1
    }
    return <- res
}

def public ForEachChild(parent : Entity; blk : block<(child : Entity) : void>) {
    let kids <- ChildrenOf(parent)
    for (k in kids) {
        blk(k)
    }
}

def public ForEachAncestor(e : Entity; blk : block<(ancestor : Entity; depth : int) : void>) {
    var cur = e
    var depth = 0
    var guard = 0
    while (guard < 65536) {
        let p = ParentOf(cur)
        if (p == ECS_NULL_ENTITY) break
        depth += 1
        blk(p, depth)
        cur = p
        guard += 1
    }
}

def public ForEachDescendant(root : Entity; blk : block<(child : Entity; depth : int) : void>) {
    //! Breadth-first over the subtree, excluding the root, children in sibling order.
    var queue : array<Entity>
    var depths : array<int>
    queue |> push(root)
    depths |> push(0)
    var head = 0
    while (head < length(queue)) {
        let cur = queue[head]
        let depth = depths[head]
        head += 1
        for (k in ChildrenOf(cur)) {
            blk(k, depth + 1)
            queue |> push(k)
            depths |> push(depth + 1)
        }
    }
}

def public DescendantsOf(root : Entity) : array<Entity> {
    var res : array<Entity>
    ForEachDescendant(root) $(child, depth) {
        res |> push(child)
    }
    return <- res
}

// ---------------------------------------------------------------- traversal queries

def public GetTargetForHash(e : Entity; rel : uint64; hash : uint64) : Entity {
    //! First entity in the `rel` traversal (starting at `e`) that owns `hash`.
    //! For `ChildOf` this is "the nearest parent with that component"; the start entity is
    //! included, so an entity that owns the component returns itself.
    var queue : array<Entity>
    var seen : table<uint64; bool>
    queue |> push(e)
    seen[uint64(*e)] = true
    var head = 0
    while (head < length(queue)) {
        let cur = queue[head]
        head += 1
        if (ecs_has_raw(cur, hash)) return cur
        for (t in TargetsOfHash(cur, rel)) {
            let key = uint64(*t)
            if (!(seen?[key] ?? false)) {
                seen[key] = true
                queue |> push(t)
            }
        }
    }
    return ECS_NULL_ENTITY
}

def public GetTargetFor(e : Entity; rel : uint64; comp : type<auto(T)>) : Entity {
    return GetTargetForHash(e, rel, ecs_hash(type<T>))
}

def public TryGetComponent(e : Entity; comp : type<auto(T)>; var out : T) : bool {
    //! Copies the component into `out`; false when absent (non-POD components are not in the
    //! archetype and always report false here).
    unsafe {
        return ecs_get_raw_into(e, ecs_hash(type<T>), addr(out))
    }
}

def public TryGetInherited(e : Entity; comp : type<auto(T)>; var out : T) : bool {
    //! Reads the component from the entity or from its `IsA` bases (flecs `ecs_get`).
    if (TryGetComponent(e, type<T>, out)) return true
    let src = GetTargetFor(e, g_isa, type<T>)
    if (src == ECS_NULL_ENTITY) return false
    return TryGetComponent(src, type<T>, out)
}

// ---------------------------------------------------------------- prefab / IsA

let public ECS_ON_INSTANTIATE_COPY : uint8 = 0
let public ECS_ON_INSTANTIATE_INHERIT : uint8 = 1
let public ECS_ON_INSTANTIATE_DONT_INHERIT : uint8 = 2

var g_on_instantiate : table<uint64; uint8>

def public RegisterOnInstantiate(hash : uint64; policy : uint8) {
    //! Called from the generated [init] of a `[Component(on_instantiate = ...)]`.
    g_on_instantiate[hash] = policy
}

def public OnInstantiatePolicy(hash : uint64) : uint8 {
    return g_on_instantiate?[hash] ?? ECS_ON_INSTANTIATE_COPY
}

def public MarkPrefab(e : Entity) {
    //! Tags the entity as a prefab template. Prefabs are ordinary entities.
    if (!ecs_is_alive(e)) return
    unsafe {
        var p = Prefab(pad = 0)
        ecs_add_any(e, type<Prefab>, addr(p))
    }
}

def public IsPrefab(e : Entity) : bool {
    return HasHash(e, g_prefab_hash)
}

def public MarkFinal(e : Entity) {
    //! A Final entity cannot be instantiated or used as an `IsA` base.
    if (!ecs_is_alive(e)) return
    unsafe {
        var p = Final(pad = 0)
        ecs_add_any(e, type<Final>, addr(p))
    }
}

def public IsFinal(e : Entity) : bool {
    return HasHash(e, g_final_hash)
}

def private CopyComponents(from : Entity; to : Entity; var protected : table<uint64; bool>) {
    let ai = ecs_entity_archetype(from)
    if (ai < 0) return
    var arch & = ecs_archetype(ai)
    let row = g_ecs.entity_lookup[ecs_entity_index(from)].row
    for (ci in range(length(arch.columns))) {
        var c & = unsafe(arch.columns[ci])
        let hash = c.hash
        if (hash == g_prefab_hash || hash == g_final_hash) continue
        if (protected?[hash] ?? false) continue
        if (IsPairHash(hash)) {
            if (!key_exists(g_pairs, hash)) continue
            let rel = g_pairs[hash].rel
            // IsA is rebuilt for the instance, ChildOf is rebuilt from the prefab tree.
            if (rel == g_childof || rel == g_isa) continue
        }
        // Inherit means "not copied": read it through GetTargetFor(e, IsA, type<T>).
        if (OnInstantiatePolicy(hash) != ECS_ON_INSTANTIATE_COPY) continue
        unsafe {
            ecs_add_raw(to, hash, c.stride, addr(c.data[row * c.stride]))
        }
    }
    // Non-POD components live in side tables, not in archetype columns.
    for (r in g_nonpod) {
        if (protected?[r.hash] ?? false) continue
        if (OnInstantiatePolicy(r.hash) != ECS_ON_INSTANTIATE_COPY) continue
        if (!(r.has |> invoke(from))) continue
        unsafe {
            r.copy |> invoke(from, to)
        }
    }
}

def private CopyScriptFields(from : Entity; to : Entity) {
    //! Non-POD script fields live in their own tables; copy them before attach so the default
    //! initializers do not overwrite the prefab's values.
    for (s in ScriptsOn(from)) {
        for (r in g_scripts) {
            if (r.script == s) {
                r.copy |> invoke(from, to)
                break
            }
        }
    }
}

def private CopyInheritance(from : Entity; to : Entity; depth : int; var protected : table<uint64; bool>) {
    if (depth > 64) panic("ecs: IsA chain is too deep")
    for (base in TargetsOfHash(from, g_isa)) {
        CopyInheritance(base, to, depth + 1, protected)
    }
    CopyComponents(from, to, protected)
}

def public AttachScriptByHash(e : Entity; script : uint64) {
    for (r in g_scripts) {
        if (r.script == script) {
            r.attach |> invoke(e)
            return
        }
    }
}

def private InstantiateInto(e : Entity; prefab : Entity; depth : int) {
    var prot : table<uint64; bool>
    CopyInheritance(prefab, e, depth, prot)
    CopyScriptFields(prefab, e)
    for (s in ScriptsOn(prefab)) {
        AttachScriptByHash(e, s)
    }
    var v = IsA(pad = 0)
    unsafe {
        AddPairValue(e, g_isa, prefab, int(typeinfo sizeof(type<IsA>)), addr(v))
    }
    for (c in ChildrenOf(prefab)) {
        let child = ecs_create()
        InstantiateInto(child, c, depth + 1)
        AddChild(e, child)
    }
}

def public Instantiate(prefab : Entity) : Entity {
    //! Creates an instance: copies the prefab's component chain, attaches its scripts and
    //! rebuilds the child subtree. Pair callbacks are suppressed; use a query afterwards.
    if (g_ecs.in_pass != 0) {
        panic("ecs: Instantiate inside a pass; spawn before or after the query")
    }
    if (!ecs_is_alive(prefab)) panic("ecs: Instantiate of a dead entity")
    if (!IsPrefab(prefab)) panic("ecs: Instantiate expects an entity tagged Prefab")
    if (IsFinal(prefab)) panic("ecs: prefab is Final and cannot be instantiated")
    let e = ecs_create()
    let saved = g_suppress_pair_changes
    g_suppress_pair_changes += 1
    InstantiateInto(e, prefab, 0)
    g_suppress_pair_changes = saved
    return e
}

def public InstantiateMany(prefab : Entity; count : int) : array<Entity> {
    var res : array<Entity>
    for (i in range(count)) {
        res |> push(Instantiate(prefab))
    }
    return <- res
}

def public InheritFrom(e : Entity; base : Entity) {
    //! Adds `(IsA, base)` to an existing entity and fills in the components it lacks.
    if (g_ecs.in_pass != 0) {
        panic("ecs: InheritFrom inside a pass")
    }
    if (!ecs_is_alive(e) || !ecs_is_alive(base)) panic("ecs: InheritFrom on a dead entity")
    if (e == base) panic("ecs: InheritFrom with itself")
    if (IsFinal(base)) panic("ecs: IsA base is Final")
    var prot : table<uint64; bool>
    let ai = ecs_entity_archetype(e)
    var arch & = ecs_archetype(ai)
    for (t in arch.types) {
        prot[t] = true
    }
    // Non-POD components are not in the archetype type list; protect them explicitly.
    for (r in g_nonpod) {
        if (r.has |> invoke(e)) {
            prot[r.hash] = true
        }
    }
    let saved = g_suppress_pair_changes
    g_suppress_pair_changes += 1
    CopyInheritance(base, e, 0, prot)
    CopyScriptFields(base, e)
    for (s in ScriptsOn(base)) {
        AttachScriptByHash(e, s)
    }
    var v = IsA(pad = 0)
    unsafe {
        AddPairValue(e, g_isa, base, int(typeinfo sizeof(type<IsA>)), addr(v))
    }
    g_suppress_pair_changes = saved
}

// ---------------------------------------------------------------- templates
//
// A template is a spawn plan: every component and every script block is a
// closure that writes one entity. `[Component]` and `[Script]` generate the helpers, so the
// template itself has no annotation of its own. Nodes are heap objects because a node owns
// arrays of closures and is not copyable.

struct public EcsTemplateEntry {
    //! Registered component/script type name.
    name : string
    //! Canonical text of the value, the same form the writer stores.
    text : string
    //! False for a transient component captured from a live entity: it stays in the spawn
    //! lambdas but never reaches text.
    serialized : bool = true
}

struct public EcsTemplateNode {
    parent     : int = -1
    //! Prefab document this node instantiates (0 = a plain node). The spawn expands the
    //! prefab and applies this node's own components on its root; capture writes the
    //! reference and does not descend into the prefab's entities.
    prefab     : uint64 = 0ul
    eid        : Entity = ECS_NULL_ENTITY
    components : array<lambda<(eid : Entity) : void>>
    scripts    : array<lambda<(eid : Entity) : void>>
    //! Text form of `components`/`scripts`, parallel to those arrays. The prefab baseline
    //! keeps the values a prefab document wrote; capture uses them to decide which values
    //! of a live prefab descendant are real overrides.
    component_entries : array<EcsTemplateEntry>
    script_entries    : array<EcsTemplateEntry>
    //! Components/scripts the node removes from its prefab baseline. Root overrides use these
    //! on the instance node; descendant overrides use them on an override record.
    removed_components : array<string>
    removed_scripts    : array<string>
    //! Descendant overrides of a prefab instance. Each entry is an `EcsTemplateNode` whose
    //! `path` addresses a prefab node and whose component/script/removal lists are the patch.
    overrides : array<EcsTemplateNode?>
    //! Node-index path from the prefab root; empty for ordinary nodes, non-empty for an
    //! override record.
    path : array<int>
}

struct public EcsTemplateRelation {
    //! One pair in a spawn plan: source/target are node indices; `data` is the POD pair value.
    source : int
    target : int
    rel    : uint64
    stride : int
    data   : array<uint8>
}

struct public EcsTemplate {
    nodes     : array<EcsTemplateNode?>
    relations : array<EcsTemplateRelation?>
}

var g_component_capture : table<uint64; lambda<(var t : EcsTemplate; idx : int; eid : Entity) : void>>

//! Runtime identity of an entity expanded from a prefab document: which prefab owns it and
//! where it sits in that document's node tree. Prefab does not define the storage; it
//! registers the mark and lookup callbacks, keeping Ecs below Prefab.
struct public PrefabNodeInfo {
    prefab : uint64 = 0ul
    path   : array<int>
}

typedef public PrefabNodeMarker = lambda<(eid : Entity; prefab : uint64; path : array<int>) : void>
typedef public PrefabNodeLookup = lambda<(eid : Entity; var out : PrefabNodeInfo) : bool>

var g_prefab_node_mark : PrefabNodeMarker = @(eid : Entity; prefab : uint64; path : array<int>) : void {
}
var g_prefab_node_lookup : PrefabNodeLookup = @(eid : Entity; var out : PrefabNodeInfo) : bool {
    return false
}

def public RegisterPrefabNodeSupport(mark : PrefabNodeMarker; lookup : PrefabNodeLookup) {
    //! Called from the `[init]` of `tryengine/world/Prefab`. Without it a prefab child has no
    //! path identity, so capture treats the instance as an opaque black box.
    g_prefab_node_mark = mark
    g_prefab_node_lookup = lookup
}

//! Names a text scene uses for removal lists. Ecs does not own the name-to-hash registry;
//! EcsIO registers these callbacks and spawn replays a removal through them.
typedef public TemplateRemoveByName = lambda<(eid : Entity; name : string) : void>

var g_remove_component_by_name : TemplateRemoveByName = @(eid : Entity; name : string) : void {
}
var g_remove_script_by_name : TemplateRemoveByName = @(eid : Entity; name : string) : void {
}

def public RegisterTemplateRemoveSupport(removeComponent : TemplateRemoveByName;
                                         removeScript : TemplateRemoveByName) {
    g_remove_component_by_name = removeComponent
    g_remove_script_by_name = removeScript
}

// ---------------------------------------------------------------- prefab instances
//
// A node may be an instance of another prefab document (`prefab: u64` in the text). This
// module knows nothing about content paths or caches: `tryengine/world/Prefab` registers how to
// read and write the instance marker on an entity and how to find a template by document id.
// The registration keeps Ecs below Prefab in the module graph (Prefab requires Ecs, not the
// other way around).

//! `depth` is the instance nesting level, so a cycle is reported by the provider instead of
//! recursing forever.
typedef public PrefabTemplateProvider = lambda<(id : uint64; depth : int) : EcsTemplate?>

//! Before `tryengine/world/Prefab` registers, a plan has no instances to expand and no entity
//! carries an instance id; the no-ops keep Ecs usable on its own (tests, tools).
var g_instance_id : lambda<(eid : Entity) : uint64> = @(eid : Entity) : uint64 {
    return 0ul
}
var g_instance_mark : lambda<(eid : Entity; id : uint64) : void> = @(eid : Entity; id : uint64) : void {
}
var g_prefab_provider : PrefabTemplateProvider = @(id : uint64; depth : int) : EcsTemplate? {
    return null
}

def public RegisterPrefabInstanceSupport(instanceId : lambda<(eid : Entity) : uint64>;
                                         mark : lambda<(eid : Entity; id : uint64) : void>;
                                         provide : PrefabTemplateProvider) {
    //! Called from the `[init]` of `tryengine/world/Prefab`.
    g_instance_id = instanceId
    g_instance_mark = mark
    g_prefab_provider = provide
}

def public RegisterComponentCapture(hash : uint64;
                                    fn : lambda<(var t : EcsTemplate; idx : int; eid : Entity) : void>) {
    //! Called from the generated [init] of every [Component].
    g_component_capture[hash] = fn
}

def public AddTemplateNode(var t : EcsTemplate; parent : int = -1) : int {
    var node <- new EcsTemplateNode(parent = parent)
    t.nodes |> push(node)
    return length(t.nodes) - 1
}

def public AddTemplateRelation(var t : EcsTemplate; source : int; target : int; rel : uint64;
                               stride : int; value : void?) {
    var data : array<uint8>
    if (stride > 0 && value != null) {
        data |> resize(stride)
        unsafe {
            memcpy(addr(data[0]), value, stride)
        }
    }
    var rec <- new EcsTemplateRelation()
    rec.source = source
    rec.target = target
    rec.rel = rel
    rec.stride = stride
    rec.data <- data
    t.relations |> push(rec)
}

def public SetTemplateParent(var t : EcsTemplate; idx : int; parent : int) {
    unsafe {
        (*t.nodes[idx]).parent = parent
    }
}

def public SpawnTemplate(t : EcsTemplate) : array<Entity> {
    //! Creates every entity first, then writes components/scripts and finally links
    //! `ChildOf`, so a parent may come after its child in the plan. Pair callbacks are
    //! suppressed, like prefab instantiation. The plan is read, never changed.
    var spawned <- SpawnTemplateDepth(t, 0)
    var ids <- spawned.ids
    return <- ids
}

//! Result of one template spawn: the entities in the order callers have always seen, plus
//! their paths relative to this template's root. A prefab expansion marks its entities with
//! these paths, so capture can tell a prefab descendant from an entity added by the scene.
struct private SpawnedTemplate {
    ids   : array<Entity>
    paths : array<array<int>>
}

//! Node-index path from the template root to one node. The root itself has the empty path;
//! the path of a child is the parent's path followed by the child's index.
def private PrefabNodePath(t : EcsTemplate; idx : int) : array<int> {
    var path : array<int>
    var chain : array<int>
    var cur = idx
    var depth = 0
    while (cur >= 0 && cur < length(t.nodes) && depth < 512) {
        let parent = unsafe((*t.nodes[cur]).parent)
        if (parent < 0) {
            break
        }
        chain |> push(cur)
        cur = parent
        depth++
    }
    var i = length(chain) - 1
    while (i >= 0) {
        path |> push(chain[i])
        i--
    }
    return <- path
}

def private PathEquals(a : array<int>; b : array<int>) : bool {
    if (length(a) != length(b)) return false
    for (i in range(length(a))) {
        if (a[i] != b[i]) return false
    }
    return true
}

def private ApplyTemplateRemovals(eid : Entity; node : EcsTemplateNode) {
    for (name in node.removed_components) {
        g_remove_component_by_name(eid, name)
    }
    for (name in node.removed_scripts) {
        g_remove_script_by_name(eid, name)
    }
}

def private ApplyOverrideRecord(eid : Entity; record : EcsTemplateNode) {
    ApplyTemplateRemovals(eid, record)
    for (c in record.components) {
        c(eid)
    }
    for (sc in record.scripts) {
        sc(eid)
    }
}

//! Applies the descendant overrides of one instance node to the entities the prefab
//! expansion produced. The paths in the override records are relative to the prefab root,
//! exactly the paths the expansion returned.
def private ApplyInstanceOverrides(node : EcsTemplateNode; sub : SpawnedTemplate) {
    for (ov in node.overrides) {
        if (ov == null) continue
        let rec & = unsafe(*ov)
        for (i in range(length(sub.ids))) {
            if (PathEquals(sub.paths[i], rec.path)) {
                ApplyOverrideRecord(sub.ids[i], rec)
                break
            }
        }
    }
}

def private SpawnTemplateDepth(t : EcsTemplate; depth : int) : SpawnedTemplate {
    //! One instance node becomes the prefab's root: its components are written after the
    //! prefab's, so they act as overrides. The prefab's other entities are appended to the
    //! result after the plan's own nodes. Every expanded entity carries its prefab document
    //! id and path so a later capture can reconstruct which prefab node it is.
    if (g_ecs.in_pass != 0) panic("ecs: SpawnTemplate inside a pass")
    var ids : array<Entity>
    var paths : array<array<int>>
    var expanded : array<Entity>
    var expanded_paths : array<array<int>>
    for (i in range(length(t.nodes))) {
        let n & = unsafe(*(t.nodes[i]))
        var node_path <- PrefabNodePath(t, i)
        if (n.prefab == 0ul) {
            ids |> push(ecs_create())
            paths |> push_clone(node_path)
            continue
        }
        var sub = g_prefab_provider(n.prefab, depth)
        if (sub == null) {
            // The provider already reported why (unknown or not loaded). The node keeps an
            // empty root, so the instance reference is still captured and saved.
            let eid = ecs_create()
            ids |> push(eid)
            paths |> push_clone(node_path)
            g_instance_mark(eid, n.prefab)
            g_prefab_node_mark(eid, n.prefab, node_path)
            continue
        }
        var sub_ids <- SpawnTemplateDepth(unsafe(*sub), depth + 1)
        if (empty(sub_ids.ids)) {
            let eid = ecs_create()
            ids |> push(eid)
            paths |> push_clone(node_path)
            g_instance_mark(eid, n.prefab)
            g_prefab_node_mark(eid, n.prefab, node_path)
            continue
        }
        // The whole expansion belongs to this prefab document. The marker path is relative
        // to that document's root, without the parent template's path: a prefab inside a
        // scene must still address its own nodes, and a prefab inside another prefab is
        // overwritten by the outer expansion's mark below.
        for (k in range(length(sub_ids.ids))) {
            g_prefab_node_mark(sub_ids.ids[k], n.prefab, sub_ids.paths[k])
        }
        ApplyInstanceOverrides(n, sub_ids)
        ids |> push(sub_ids.ids[0])
        paths |> push_clone(node_path)
        g_instance_mark(ids[length(ids) - 1], n.prefab)
        for (k in range(1, length(sub_ids.ids))) {
            expanded |> push(sub_ids.ids[k])
            var p <- clone(node_path)
            for (piece in sub_ids.paths[k]) {
                p |> push(piece)
            }
            expanded_paths |> push_clone(p)
        }
    }
    for (i in range(length(t.nodes))) {
        let n & = unsafe(*(t.nodes[i]))
        ApplyTemplateRemovals(ids[i], n)
        for (c in n.components) {
            c(ids[i])
        }
        for (sc in n.scripts) {
            sc(ids[i])
        }
    }
    let saved = g_suppress_pair_changes
    g_suppress_pair_changes += 1
    for (i in range(length(t.nodes))) {
        let p = unsafe((*t.nodes[i]).parent)
        if (p >= 0 && p < length(ids)) {
            AddChild(ids[p], ids[i])
        }
    }
    g_suppress_pair_changes = saved
    // Other relationships are a flat tail: all node entities exist, so an index is enough.
    for (rp in t.relations) {
        let r & = unsafe(*rp)
        if (r.source < 0 || r.source >= length(ids)) continue
        if (r.target < 0 || r.target >= length(ids)) continue
        if (r.stride > 0) {
            unsafe {
                AddPairValue(ids[r.source], r.rel, ids[r.target], r.stride, addr(r.data[0]))
            }
        } else {
            var dummy : uint8
            unsafe {
                AddPairValue(ids[r.source], r.rel, ids[r.target], 0, addr(dummy))
            }
        }
    }
    for (eid in expanded) {
        ids |> push(eid)
    }
    for (p in expanded_paths) {
        paths |> push_clone(p)
    }
    var result <- SpawnedTemplate()
    result.ids <- ids
    result.paths <- paths
    return <- result
}

// ---------------------------------------------------------------- prefab child capture
//
// A prefab instance owns its expanded subtree: the scene stores the document reference and
// the changes made on top of it. The root override list has always been the node's own
// components; descendant changes are keyed by the node path the spawn marked on every
// expanded entity and are diffed against the prefab document's authored values.

struct private BaselineValues {
    components : array<EcsTemplateEntry>
    scripts    : array<EcsTemplateEntry>
}

def private EntryIndex(entries : array<EcsTemplateEntry>; name : string) : int {
    for (i in range(length(entries))) {
        if (entries[i].name == name) return i
    }
    return -1
}

def private MergeEntry(var entries : array<EcsTemplateEntry>; entry : EcsTemplateEntry) {
    let at = EntryIndex(entries, entry.name)
    if (at >= 0) {
        entries[at] = entry
    } else {
        entries |> push(entry)
    }
}

//! Baseline values of one prefab node: the nested prefab root first, then the node's own
//! authored entries on top, the same order the spawn applies them.
def private EffectiveBaseline(tpl : EcsTemplate; idx : int; depth : int; var out : BaselineValues) {
    if (depth > 16 || idx < 0 || idx >= length(tpl.nodes)) return
    let node & = unsafe(*(tpl.nodes[idx]))
    if (node.prefab != 0ul) {
        var sub = g_prefab_provider(node.prefab, depth + 1)
        if (sub != null) {
            let subTpl & = unsafe(*sub)
            if (!empty(subTpl.nodes)) {
                EffectiveBaseline(subTpl, 0, depth + 1, out)
            }
        }
    }
    for (e in node.component_entries) {
        if (e.serialized) {
            MergeEntry(out.components, e)
        }
    }
    for (e in node.script_entries) {
        if (e.serialized) {
            MergeEntry(out.scripts, e)
        }
    }
}

//! Resolves an instance-relative node path against the prefab document. Each path step
//! descends into a nested prefab document when the current node is an instance.
def private ResolveBaselineAt(tpl : EcsTemplate; idx : int; path : array<int>; at : int;
                              depth : int; var out : BaselineValues) : bool {
    if (at >= length(path)) {
        if (idx < 0 || idx >= length(tpl.nodes)) return false
        EffectiveBaseline(tpl, idx, depth, out)
        return true
    }
    if (idx < 0 || idx >= length(tpl.nodes)) return false
    let node & = unsafe(*(tpl.nodes[idx]))
    if (node.prefab != 0ul) {
        var sub = g_prefab_provider(node.prefab, depth + 1)
        if (sub == null) return false
        return ResolveBaselineAt(unsafe(*sub), path[at], path, at + 1, depth + 1, out)
    }
    return ResolveBaselineAt(tpl, path[at], path, at + 1, depth, out)
}

def private ResolveBaseline(tpl : EcsTemplate; path : array<int>; var out : BaselineValues) : bool {
    return ResolveBaselineAt(tpl, 0, path, 0, 0, out)
}

def private CaptureEntityFields(var t : EcsTemplate; idx : int; eid : Entity) {
    let ai = ecs_entity_archetype(eid)
    if (ai >= 0) {
        var arch & = ecs_archetype(ai)
        for (h in arch.types) {
            if (IsPairHash(h)) continue
            if (key_exists(g_component_capture, h)) {
                g_component_capture[h] |> invoke(t, idx, eid)
            }
        }
    }
    // Non-POD components live in side tables, so they are not archetype columns.
    for (r in g_nonpod) {
        if (key_exists(g_component_capture, r.hash) && (r.has |> invoke(eid))) {
            g_component_capture[r.hash] |> invoke(t, idx, eid)
        }
    }
    for (s in ScriptsOn(eid)) {
        for (r in g_scripts) {
            if (r.script == s) {
                r.capture_node |> invoke(t, idx, eid)
                break
            }
        }
    }
}

//! Adds one override record when the child's serializable values differ from the prefab
//! baseline. Unchanged prefab nodes produce no record, so a saved scene stays small.
def private CaptureChildOverride(var t : EcsTemplate; ownerIdx : int; eid : Entity;
                                 path : array<int>; baseline : BaselineValues) {
    var scratch <- EcsTemplate()
    let sIdx = AddTemplateNode(scratch)
    CaptureEntityFields(scratch, sIdx, eid)
    var src & = unsafe(*(scratch.nodes[sIdx]))

    var ov <- new EcsTemplateNode()
    ov.path <- clone(path)

    for (i in range(length(src.component_entries))) {
        let e = src.component_entries[i]
        if (!e.serialized) continue
        let at = EntryIndex(baseline.components, e.name)
        if (at < 0 || baseline.components[at].text != e.text) {
            ov.component_entries |> push(e)
            ov.components |> push(src.components[i])
        }
    }
    for (i in range(length(src.script_entries))) {
        let e = src.script_entries[i]
        if (!e.serialized) continue
        let at = EntryIndex(baseline.scripts, e.name)
        if (at < 0 || baseline.scripts[at].text != e.text) {
            ov.script_entries |> push(e)
            ov.scripts |> push(src.scripts[i])
        }
    }
    // A component or script the prefab node had and the live node no longer has.
    for (b in baseline.components) {
        if (EntryIndex(src.component_entries, b.name) < 0) {
            ov.removed_components |> push(b.name)
        }
    }
    for (b in baseline.scripts) {
        if (EntryIndex(src.script_entries, b.name) < 0) {
            ov.removed_scripts |> push(b.name)
        }
    }

    if (empty(ov.components) && empty(ov.scripts) && empty(ov.removed_components) &&
        empty(ov.removed_scripts)) {
        return
    }
    var owner & = unsafe(*(t.nodes[ownerIdx]))
    owner.overrides |> push(ov)
}

def private CapturePrefabDescendants(var t : EcsTemplate; ownerIdx : int; parent : Entity;
                                     prefabId : uint64; rootTpl : EcsTemplate) {
    for (child in ChildrenOf(parent)) {
        var info <- PrefabNodeInfo()
        let marked = g_prefab_node_lookup(child, info)
        if (marked && info.prefab == prefabId && !empty(info.path)) {
            var baseline : BaselineValues
            if (ResolveBaseline(rootTpl, info.path, baseline)) {
                CaptureChildOverride(t, ownerIdx, child, info.path, baseline)
            }
        }
        CapturePrefabDescendants(t, ownerIdx, child, prefabId, rootTpl)
    }
}

def private CaptureInstanceOverrides(var t : EcsTemplate; idx : int; eid : Entity;
                                     prefabId : uint64; rootTpl : EcsTemplate) {
    var baseline : BaselineValues
    EffectiveBaseline(rootTpl, 0, 0, baseline)
    var node & = unsafe(*(t.nodes[idx]))
    // The root captures all its live components; anything the prefab root had and the live
    // root no longer has needs an explicit removal, otherwise the spawn re-adds it.
    for (b in baseline.components) {
        if (EntryIndex(node.component_entries, b.name) < 0) {
            node.removed_components |> push(b.name)
        }
    }
    for (b in baseline.scripts) {
        if (EntryIndex(node.script_entries, b.name) < 0) {
            node.removed_scripts |> push(b.name)
        }
    }
    CapturePrefabDescendants(t, idx, eid, prefabId, rootTpl)
}

def private CaptureNode(var t : EcsTemplate; eid : Entity; parent : int) : int {
    let idx = AddTemplateNode(t, parent)
    unsafe {
        (*t.nodes[idx]).eid = eid
    }
    let instance = g_instance_id(eid)
    if (instance != 0ul) {
        unsafe {
            (*t.nodes[idx]).prefab = instance
        }
    }
    CaptureEntityFields(t, idx, eid)
    // The subtree of an instance belongs to the prefab document: the scene stores the
    // document reference, the root's overrides and only the descendant values that differ
    // from the document. The expanded entities themselves are never written.
    if (instance != 0ul) {
        var rootTpl = g_prefab_provider(instance, 0)
        if (rootTpl != null) {
            CaptureInstanceOverrides(t, idx, eid, instance, unsafe(*rootTpl))
        }
        return idx
    }
    for (c in ChildrenOf(eid)) {
        CaptureNode(t, c, idx)
    }
    return idx
}

def public CaptureTemplateRoots(roots : array<Entity>) : EcsTemplate {
    //! Snapshot of a forest: every root's subtree appended in the given order. A scene has
    //! several roots, so the writer captures the whole list rather than one tree.
    var t : EcsTemplate
    for (root in roots) {
        if (!ecs_is_alive(root)) continue
        var sub <- CaptureTemplate(root)
        let base = length(t.nodes)
        for (i in range(length(sub.nodes))) {
            var src & = unsafe(*(sub.nodes[i]))
            let idx = AddTemplateNode(t, src.parent >= 0 ? src.parent + base : -1)
            unsafe {
                (*t.nodes[idx]).eid = src.eid
                (*t.nodes[idx]).prefab = src.prefab
                for (c in src.components) {
                    (*t.nodes[idx]).components |> push(c)
                }
                for (sc in src.scripts) {
                    (*t.nodes[idx]).scripts |> push(sc)
                }
                for (e in src.component_entries) {
                    (*t.nodes[idx]).component_entries |> push(e)
                }
                for (e in src.script_entries) {
                    (*t.nodes[idx]).script_entries |> push(e)
                }
                for (r in src.removed_components) {
                    (*t.nodes[idx]).removed_components |> push(r)
                }
                for (r in src.removed_scripts) {
                    (*t.nodes[idx]).removed_scripts |> push(r)
                }
                for (ov in src.overrides) {
                    (*t.nodes[idx]).overrides |> push(ov)
                }
                for (p in src.path) {
                    (*t.nodes[idx]).path |> push(p)
                }
            }
        }
        for (ri in range(length(sub.relations))) {
            var rr & = unsafe(*(sub.relations[ri]))
            AddTemplateRelation(t, rr.source + base, rr.target + base, rr.rel, rr.stride,
                                rr.stride > 0 ? unsafe(addr(rr.data[0])) : null)
        }
    }
    return <- t
}

def public CaptureNodeOnly(root : Entity) : EcsTemplate {
    //! One node of a plan: its own components and scripts, no children and no pairs. The
    //! editor snapshots one entity with it.
    var t : EcsTemplate
    if (ecs_is_alive(root)) {
        CaptureNode(t, root, -1)
    }
    return <- t
}

def public CaptureTemplate(root : Entity) : EcsTemplate {
    //! Snapshot of a subtree as a spawn plan: components in archetype order, scripts in
    //! attach order, children in sibling order. Pairs other than `ChildOf` are skipped.
    var t : EcsTemplate
    if (ecs_is_alive(root)) {
        CaptureNode(t, root, -1)
    }
    var id_of : table<uint64; int>
    for (i in range(length(t.nodes))) {
        let eid = unsafe((*t.nodes[i]).eid)
        id_of[uint64(*eid)] = i
    }
    for (i in range(length(t.nodes))) {
        let eid = unsafe((*t.nodes[i]).eid)
        let ai = ecs_entity_archetype(eid)
        if (ai < 0) continue
        var arch & = ecs_archetype(ai)
        let row = g_ecs.entity_lookup[ecs_entity_index(eid)].row
        for (ci in range(length(arch.columns))) {
            let h = arch.types[ci]
            if (!IsPairHash(h) || !key_exists(g_pairs, h)) continue
            let info = g_pairs[h]
            if (info.rel == g_childof) continue
            if (!key_exists(id_of, uint64(*info.target))) continue
            var data : array<uint8>
            if (info.stride > 0) {
                data |> resize(info.stride)
                unsafe {
                    memcpy(addr(data[0]), addr(arch.columns[ci].data[row * info.stride]), info.stride)
                }
            }
            var rec <- new EcsTemplateRelation()
            rec.source = i
            rec.target = id_of[uint64(*info.target)]
            rec.rel = info.rel
            rec.stride = info.stride
            rec.data <- data
            t.relations |> push(rec)
        }
    }
    return <- t
}

[init]
def ecs_hierarchy_init() {
    g_childof = ecs_hash(type<ChildOf>)
    g_isa = ecs_hash(type<IsA>)
    g_prefab_hash = ecs_hash(type<Prefab>)
    g_final_hash = ecs_hash(type<Final>)
    RegisterRelationship(g_childof, "ChildOf", true, false, false, false, true, false, ECS_ON_DELETE_DELETE)
    RegisterRelationship(g_isa, "IsA", false, false, false, false, true, false, ECS_ON_DELETE_DELETE)
    ecs_on_reset(@() {
        clear(g_type_entities)
        clear(g_static_entities)
    })
}

