options gen2
options relaxed_assign = false

module LiveEcs shared public

//! The ECS world survives a script reload without any game code.
//!
//! The world is two things: the archetype bytes (typed components, markers, pairs) and the
//! typed side tables a GC-owning component or a non-POD script field lives in. Neither is a
//! global this repository can mark `@live` — the world is `Ecs::g_ecs`, and the side tables
//! belong to the modules that declare them — so this pair of reload hooks serializes both
//! into the same live-host store `@live` uses:
//!
//!  * `ecs_snapshot` / `ecs_restore` rebuild the archetypes and the slot and pair maps;
//!  * every declaring macro registers an `EcsStateChunk` for its side table, and the chunk
//!    is archived under a name, so a new generation finds its own table by name.
//!
//! Raw `MeshRef`/`MaterialRef` pointers are bytes in a component: they come back as stale
//! numbers, so they are cleared and resolved again from the authored `ModelRender`.
//!
//! `Engine.das` requires this module once, so the editor gets the hooks and the game (which
//! never reloads) pays nothing but a compiled-and-never-called pair of functions.

require daslib/archive
require tryengine/Ecs
require live_host
require tryengine/Model

let private kEcsKey : string = "__tryengine_live_ecs"

struct EcsLiveState {
    snapshot    : Ecs::EcsSnapshot
    chunk_names : array<string>
    chunk_data  : array<array<uint8>>
}

[before_reload]
def private SaveEcsWorld() {
    var state : EcsLiveState
    state.snapshot <- Ecs::ecs_snapshot()
    for (i in range(length(Ecs::g_ecs_state_chunks))) {
        let chunk & = unsafe(Ecs::g_ecs_state_chunks[i])
        var bytes : array<uint8>
        chunk.save(bytes)
        state.chunk_names |> push(chunk.name)
        state.chunk_data |> push_clone(bytes)
    }
    var data <- mem_archive_save(state)
    live_store_bytes(kEcsKey, data)
}

[after_reload]
def private RestoreEcsWorld() {
    var data : array<uint8>
    if (!live_load_bytes(kEcsKey, data) || length(data) == 0) {
        return
    }

    var state : EcsLiveState
    if (!mem_archive_load(data, state, canfail = true)) {
        print("[RELOAD] the ECS world could not be restored; the empty scene stays\n")
        return
    }
    Ecs::ecs_restore(state.snapshot)
    for (i in range(length(state.chunk_names))) {
        let idx = Ecs::FindStateChunk(state.chunk_names[i])
        if (idx < 0) {
            continue
        }
        Ecs::g_ecs_state_chunks[idx].load(state.chunk_data[i])
    }
    // The archive carries pointer numbers, not resources: drop them and resolve again.
    Model::ClearRefs()
    Model::ReapplyPointers()
}
