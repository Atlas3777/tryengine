options gen2
options relaxed_assign = false

module ecs2 shared public

//! Chunked, type-keyed ECS for tryengine (experiment, not wired into the engine yet).
//!
//! Model
//! -----
//! An entity is a 64-bit handle: low 32 bits are the slot index, high 32 bits the
//! generation. There is no archetype: every component *type* owns one dense column of
//! entities `0..highWater`, and presence is a bit per entity in a mask word per chunk of 64.
//!
//!     column:  data : array<uint8>   chunk * 64 * stride bytes, index = entity slot
//!              mask : array<uint64>  one presence word per 64 slots
//!
//! Consequences, all of them load-bearing for the StateScript layer:
//!  * adding or removing a component is one bit flip plus a memcpy of the value; it never
//!    moves the entity, never changes another component's address and never rehashes;
//!  * iteration order is the entity slot order, which is stable across add/remove;
//!  * a query is a mask AND per 64 entities, then one bit scan; there is no archetype list,
//!    no per-entity component lookup and no string name anywhere on the hot path;
//!  * component size is free (`stride = sizeof(T)`), the 64-byte staging buffer of DECS is
//!    gone because there is no `ComponentValue` carrier;
//!  * components must be POD, which is what makes a snapshot a plain byte copy and keeps
//!    the garbage collector out of component memory entirely.
//!
//! Type safety
//! -----------
//! The type-erased runtime below is reachable only through the per-type wrappers that
//! `[ecs_component]` generates (`ecs_col`, `ecs_add`, `ecs_get`, `ecs_has`, `ecs_remove`)
//! and through the `ecs_query` macro. A type that is not a declared component has no such
//! overload, so asking for it is a compile error.

require daslib/rtti public
require daslib/algorithm
require strings

// ---------------------------------------------------------------- entity handle

typedef distinct Entity = uint64
//! Entity handle: slot index in the low 32 bits, generation in the high 32 bits.

let public ECS_NULL_ENTITY : Entity = Entity(0ul)
//! Handle that never refers to an entity.

let public ECS_CHUNK_SIZE = 64
//! Entities per presence-mask word.

let public ECS_CHUNK_SHIFT = 6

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
    //! One component type, type erased: bytes plus a presence mask.
    name    : string        //! diagnostic name, never used for lookup
    hash    : uint64        //! type hash (lookup key)
    stride  : int           //! sizeof(component)
    chunks  : int           //! allocated chunks; slots = chunks * 64
    data    : array<uint8>  //! dense component bytes, index = entity slot
    mask    : array<uint64> //! presence bits, one word per chunk
    version : uint64        //! bumped by every add/remove of this component
}

struct public EcsWorld {
    generations  : array<uint>          //! slot -> live generation
    free_indices : array<uint>          //! recycled slots
    high_water   : int                  //! slots ever allocated
    alive        : int                  //! live entities
    columns      : array<EcsColumn?>    //! heap owned so references stay valid
    column_index : table<uint64; int>   //! type hash -> 1-based index in columns
    generation   : uint64               //! bumped by reset; invalidates hoisted columns
    version      : uint64               //! bumped by every structural change
}

var public g_ecs_world : EcsWorld

// ---------------------------------------------------------------- world lifetime

def public ecs_reset() {
    //! Frees every column and every entity. Hoisted column references become invalid.
    for (c in g_ecs_world.columns) {
        if (c != null) {
            unsafe { delete c }
        }
    }
    clear(g_ecs_world.columns)
    clear(g_ecs_world.column_index)
    clear(g_ecs_world.generations)
    clear(g_ecs_world.free_indices)
    g_ecs_world.high_water = 0
    g_ecs_world.alive = 0
    g_ecs_world.generation += 1ul
    g_ecs_world.version += 1ul
}

def public ecs_alive_count() : int {
    //! Number of live entities.
    return g_ecs_world.alive
}

def public ecs_component_count() : int {
    //! Number of component types registered so far.
    return length(g_ecs_world.columns)
}

// ---------------------------------------------------------------- entities

def public ecs_create() : Entity {
    //! Allocates an entity slot immediately; the entity is alive before any component is added.
    var index : uint
    if (!empty(g_ecs_world.free_indices)) {
        index = g_ecs_world.free_indices[length(g_ecs_world.free_indices) - 1]
        g_ecs_world.free_indices |> pop
        g_ecs_world.alive += 1
        return make_entity(index, g_ecs_world.generations[index])
    }
    index = uint(g_ecs_world.high_water)
    g_ecs_world.high_water += 1
    g_ecs_world.generations |> push(1u)
    g_ecs_world.alive += 1
    g_ecs_world.version += 1ul
    return make_entity(index, 1u)
}

def public ecs_is_alive(e : Entity) : bool {
    //! True when the handle still names a live entity (slot in range and generation match).
    if (e == ECS_NULL_ENTITY) return false
    let index = ecs_entity_index(e)
    if (index >= uint(g_ecs_world.high_water)) return false
    return g_ecs_world.generations[index] == ecs_entity_generation(e) && ecs_entity_generation(e) != 0u
}

def public ecs_destroy(e : Entity) {
    //! Removes every component and recycles the slot. Stale handles stop being alive.
    if (!ecs_is_alive(e)) return
    let index = ecs_entity_index(e)
    let chunk = index >> 6u
    let bit = 1ul << uint64(index & 63u)
    for (c in g_ecs_world.columns) {
        if (c == null) continue
        unsafe {
            var col & = *c
            if (int(chunk) < col.chunks) {
                col.mask[int(chunk)] &= ~bit
            }
        }
    }
    g_ecs_world.generations[index] += 1u
    g_ecs_world.free_indices |> push(index)
    g_ecs_world.alive -= 1
    g_ecs_world.version += 1ul
}

// ---------------------------------------------------------------- columns

def public ecs_find_column(hash : uint64) : EcsColumn? {
    //! Column for a type hash, or null when the type was never used.
    let idx = g_ecs_world.column_index?[hash] ?? 0
    if (idx == 0) return null
    return g_ecs_world.columns[idx - 1]
}

[unsafe_operation]
def public ecs2_column_of(t : type<auto(TT)>) : EcsColumn& {
    //! Column for a component type, created on first use. Internal: the typed wrappers that
    //! `[ecs_component]` generates are the supported entry point.
    let ti = typeinfo rtti_typeinfo(type<TT -const>)
    let h = uint64(ti.hash)
    var idx & = unsafe(g_ecs_world.column_index[h])
    if (idx != 0) {
        unsafe { return <- *(g_ecs_world.columns[idx - 1]) }
    }
    var col <- new EcsColumn(name = string(typeinfo fulltypename(type<TT -const>)), hash = h, stride = int(ti.size))
    g_ecs_world.columns |> push(col)
    idx = length(g_ecs_world.columns)
    g_ecs_world.version += 1ul
    unsafe { return <- *(g_ecs_world.columns[idx - 1]) }
}

def private ecs2_ensure_chunk(var col : EcsColumn; index : uint) {
    let need = int(index >> 6u) + 1
    if (need <= col.chunks) return
    var chunks = col.chunks == 0 ? 8 : col.chunks
    while (chunks < need) {
        chunks *= 2
    }
    col.data |> resize(chunks * ECS_CHUNK_SIZE * col.stride)
    col.mask |> resize(chunks)
    col.chunks = chunks
}

// ---------------------------------------------------------------- component access

[unsafe_operation]
def public ecs2_add(e : Entity; var value : auto(TT)) {
    //! Writes a component value into the entity's slot and sets its presence bit.
    if (!ecs_is_alive(e)) return
    var col & = unsafe(ecs2_column_of(type<TT>))
    let index = ecs_entity_index(e)
    ecs2_ensure_chunk(col, index)
    unsafe {
        memcpy(addr(col.data[int(index) * col.stride]), addr(value), col.stride)
    }
    col.mask[int(index >> 6u)] |= 1ul << uint64(index & 63u)
    col.version += 1ul
    g_ecs_world.version += 1ul
}

[unsafe_operation]
def public ecs2_has(t : type<auto(TT)>; e : Entity) : bool {
    //! Presence test.
    if (!ecs_is_alive(e)) return false
    var col & = unsafe(ecs2_column_of(type<TT>))
    let index = ecs_entity_index(e)
    let chunk = int(index >> 6u)
    if (chunk >= col.chunks) return false
    return (col.mask[chunk] & (1ul << uint64(index & 63u))) != 0ul
}

[unsafe_operation]
def public ecs2_get_into(t : type<auto(TT)>; e : Entity; var out : TT) {
    //! Copies the component value into `out`; leaves `out` untouched when the entity lacks it.
    var col & = unsafe(ecs2_column_of(type<TT>))
    let index = ecs_entity_index(e)
    let chunk = int(index >> 6u)
    if (chunk >= col.chunks) return
    if ((col.mask[chunk] & (1ul << uint64(index & 63u))) == 0ul) return
    unsafe {
        memcpy(addr(out), addr(col.data[int(index) * col.stride]), typeinfo sizeof(type<TT -const>))
    }
}

def public ecs_has_col(var col : EcsColumn; e : Entity) : bool {
    //! Presence test against a hoisted column (no type-hash lookup).
    if (!ecs_is_alive(e)) return false
    let index = ecs_entity_index(e)
    let chunk = int(index >> 6u)
    if (chunk >= col.chunks) return false
    return (col.mask[chunk] & (1ul << uint64(index & 63u))) != 0ul
}

[unsafe_operation]
def public ecs2_get_col(t : type<auto(TT)>; var col : EcsColumn; e : Entity; var out : TT) {
    //! Read through a hoisted column. Panics when the column is not this component type.
    if (col.hash != uint64(typeinfo rtti_typeinfo(type<TT -const>).hash)) {
        panic("ecs2: hoisted column '{col.name}' used as '{typeinfo fulltypename(type<TT -const>)}'")
    }
    if (!ecs_has_col(col, e)) return
    unsafe {
        memcpy(addr(out), addr(col.data[int(ecs_entity_index(e)) * col.stride]), typeinfo sizeof(type<TT -const>))
    }
}

[unsafe_operation]
def public ecs2_set_col(var col : EcsColumn; var value : auto(TT); e : Entity) {
    //! Write through a hoisted column, one memcpy and one bit.
    if (!ecs_is_alive(e)) return
    if (col.stride != typeinfo sizeof(type<TT -const>)) {
        panic("ecs2: hoisted column '{col.name}' written with a value of a different size")
    }
    let index = ecs_entity_index(e)
    ecs2_ensure_chunk(col, index)
    unsafe {
        memcpy(addr(col.data[int(index) * col.stride]), addr(value), col.stride)
    }
    col.mask[int(index >> 6u)] |= 1ul << uint64(index & 63u)
    col.version += 1ul
    g_ecs_world.version += 1ul
}

[unsafe_operation]
def public ecs2_remove(t : type<auto(TT)>; e : Entity) {
    //! Clears the presence bit; the bytes stay but are never read again.
    if (!ecs_is_alive(e)) return
    var col & = unsafe(ecs2_column_of(type<TT>))
    let index = ecs_entity_index(e)
    let chunk = int(index >> 6u)
    if (chunk >= col.chunks) return
    col.mask[chunk] &= ~(1ul << uint64(index & 63u))
    col.version += 1ul
    g_ecs_world.version += 1ul
}

// ---------------------------------------------------------------- query support

[unsafe_operation]
def public ecs2_view(t : type<auto(TT)>; var col : EcsColumn) : array<TT -const -& -#> {
    //! Non-owning typed view over the whole column, index = entity slot. Valid until the
    //! column grows; a query holds it for its own duration.
    var v : array<TT -const -& -#>
    if (col.chunks == 0) return <- v
    unsafe {
        _builtin_make_temp_array_i64(v, addr(col.data[0]), int64(col.chunks * ECS_CHUNK_SIZE))
    }
    return <- v
}

def public ecs2_min(a, b : int) : int {
    //! int min; the query macros fold the chunk count through it.
    return a < b ? a : b
}

def public ecs2_ctz(v : uint64) : int {
    //! Index of the lowest set bit; the language builtin, wrapped for the macros.
    return int(ctz(v))
}

// ---------------------------------------------------------------- snapshot

struct public EcsSnapshot {
    //! Whole-world copy. Components are POD, so this is bytes, not object graph.
    hashes       : array<uint64>
    strides      : array<int>
    chunks       : array<int>
    data         : array<array<uint8>>
    mask         : array<array<uint64>>
    generations  : array<uint>
    free_indices : array<uint>
    high_water   : int
    alive        : int
    version      : uint64
}

def public ecs_snapshot() : EcsSnapshot {
    //! Copies every column's bytes and mask plus the entity tables.
    var snap : EcsSnapshot
    for (c in g_ecs_world.columns) {
        if (c == null) continue
        unsafe {
            var col & = *c
            snap.hashes |> push(col.hash)
            snap.strides |> push(col.stride)
            snap.chunks |> push(col.chunks)
            snap.data |> push_clone(col.data)
            snap.mask |> push_clone(col.mask)
        }
    }
    snap.generations := g_ecs_world.generations
    snap.free_indices := g_ecs_world.free_indices
    snap.high_water = g_ecs_world.high_water
    snap.alive = g_ecs_world.alive
    snap.version = g_ecs_world.version
    return <- snap
}

def public ecs_restore(var snap : EcsSnapshot) {
    //! Restores a snapshot taken on a world with the same set of component types.
    if (length(snap.hashes) != length(g_ecs_world.columns)) {
        panic("ecs2: snapshot has {length(snap.hashes)} columns, the world has {length(g_ecs_world.columns)}")
    }
    for (i in range(length(snap.hashes))) {
        var c & = unsafe(g_ecs_world.columns[i])
        if (c == null || c.hash != snap.hashes[i]) {
            panic("ecs2: snapshot column {i} does not match the world column set")
        }
        c.chunks = snap.chunks[i]
        c.data := snap.data[i]
        c.mask := snap.mask[i]
        c.version += 1ul
    }
    g_ecs_world.generations := snap.generations
    g_ecs_world.free_indices := snap.free_indices
    g_ecs_world.high_water = snap.high_water
    g_ecs_world.alive = snap.alive
    g_ecs_world.version += 1ul
}

// ---------------------------------------------------------------- diagnostics

def public ecs_dump() : string {
    //! One line per component column: name, stride, chunks, live count.
    return build_string() $(var w) {
        w |> write("ecs2: {g_ecs_world.alive} alive, {g_ecs_world.high_water} slots, {length(g_ecs_world.columns)} component types\n")
        for (c in g_ecs_world.columns) {
            if (c == null) continue
            unsafe {
                var col & = *c
                var present = 0
                for (m in col.mask) {
                    present += count_bits(m)
                }
                w |> write("  {col.name} stride={col.stride} chunks={col.chunks} present={present}\n")
            }
        }
    }
}

def private count_bits(v : uint64) : int {
    var x = v
    var n = 0
    while (x != 0ul) {
        x &= x - 1ul
        n += 1
    }
    return n
}
