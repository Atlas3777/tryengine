options gen2
options relaxed_assign = false

module AssetCache shared public

//! Ready (or almost ready) content values: one shared ledger of document ids plus one typed
//! value table per asset kind.
//!
//! The key is the document uid, never a path: identity is `uint64`, and a path is only how
//! the editor finds that id. `g_meta` holds the state machine (read text once, parse,
//! compile), the dependencies and the text-request handle; the value itself lives in the
//! kind's own `table<uint64; T?>`, so nothing is erased or cast. The kind passes its table to
//! the generic `Advance`/`Store`/`Clear`.
//!
//! The kind owns its own public entry points (`Scene::Request`, `Prefab::Request` and the
//! matching `Advance`/`Cancel`); there is no registry of kinds and no string dispatch. A
//! caller that needs every kind names them, and a new kind is a compile error until it is
//! named.
//!
//! The value type is inferred from the table (`table<uint64; auto(TT)?>`), so no `type<...>`
//! expression is passed at runtime; that keeps the lint rule "a type tag may be passed but
//! not read" out of every call.

require daslib/async_boost
require strings
require tryengine/content/Assets
require tryengine/content/Content
require tryengine/core/Log

//! State of one cached asset. `Loading` means the text is being read or the value is being
//! compiled; `Ready` means the kind's table has the value; `Failed` is terminal until a new
//! `Request` (or `Refresh`) retries it.
enum public AssetState {
    Loading
    Ready
    Failed
}

//! One ledger row: kind for diagnostics and for `Clear`, the state machine and the
//! dependencies collected while parsing. Written only by this module; kind modules just own
//! the value tables.
struct public AssetMeta {
    kind   : string
    state  : AssetState
    deps   : Content::Dependencies
    handle : uint64
}

// One row per document uid.
var private g_meta : table<uint64; AssetMeta>

//! Starts loading `id` unless the ledger already knows it. Returns false when the id is not
//! registered; a failed record is retried, because a read error may be transient and nothing
//! was stored for it. `kind` is a label: it is what `Clear` filters by and what a diagnostic
//! prints.
def public Request(kind : string; id : uint64) : bool {
    if (id == 0ul) {
        return false
    }
    if (key_exists(g_meta, id)) {
        if (g_meta[id].state != AssetState.Failed) {
            return true
        }
        erase(g_meta, id)
    }

    var meta : AssetMeta
    meta.kind = kind
    let handle = Assets::RequestTextById(id)
    if (handle == 0ul) {
        meta.state = AssetState.Failed
        g_meta[id] <- meta
        return false
    }

    meta.state = AssetState.Loading
    meta.handle = handle
    g_meta[id] <- meta
    return true
}

//! Drops a cached record and starts a fresh read (editor save paths).
def public Refresh(var values : table<uint64; auto(TT)?>; kind : string; id : uint64) : bool {
    Invalidate(values, id)
    return Request(kind, id)
}

//! Takes the text of a record that finished reading. `Loading` means "not yet", `Failed`
//! means the read failed or the record is unknown; `Ready` fills `text`.
//!
//! `text` is an output, so it must be a reference (`string&`): a plain `var text : string`
//! parameter is a *copy* in daslang, and the assignment below would be silently dropped —
//! every document then reported "the storage returned an empty text".
def private TakeText(id : uint64; var text : string&) : AssetState {
    if (!key_exists(g_meta, id)) {
        return AssetState.Failed
    }
    if (g_meta[id].state != AssetState.Loading) {
        return g_meta[id].state
    }

    if (Assets::TextIsFailed(g_meta[id].handle)) {
        Assets::CancelText(g_meta[id].handle)
        g_meta[id].handle = 0ul
        g_meta[id].state = AssetState.Failed
        return AssetState.Failed
    }
    if (!Assets::TextIsReady(g_meta[id].handle)) {
        return AssetState.Loading
    }

    text = Assets::TakeText(g_meta[id].handle)
    g_meta[id].handle = 0ul
    return AssetState.Ready
}

//! One step for a typed template (a scene or a prefab): the compile function parses the text
//! into a spawn plan and reports the resources it names.
//!
//! A record that is already `Ready` is a cache hit: its value is in the kind's table and there
//! is no text to take (the request was consumed when it first compiled). Returning it as is is
//! what makes a second Play instantaneous — compiling the empty text again would replace a good
//! entry with a parse error.
def public AdvanceText(var values : table<uint64; auto(TT)?>; id : uint64;
                       compile : function<(id : uint64; var text : string; var deps : Content::Dependencies) : TT?>) : AssetState {
    if (key_exists(g_meta, id) && g_meta[id].state == AssetState.Ready) {
        return AssetState.Ready
    }

    var text : string
    let state = TakeText(id, text)
    if (state != AssetState.Ready) {
        return state
    }
    if (empty(text)) {
        // An empty document is a storage problem, not a format one: say so here, or the kind
        // reports "unsupported version 0" and the reason is lost. The storage layer logs
        // which request it was: the text request itself now refuses to become ready empty.
        LogError("asset {id:d}: the storage returned an empty text")
        g_meta[id].state = AssetState.Failed
        return AssetState.Failed
    }

    var deps : Content::Dependencies
    var value = invoke(compile, id, text, deps)
    if (value == null) {
        g_meta[id].state = AssetState.Failed
        return AssetState.Failed
    }

    clone(g_meta[id].deps.prefabs, deps.prefabs)
    clone(g_meta[id].deps.meshes, deps.meshes)
    clone(g_meta[id].deps.materials, deps.materials)
    clone(g_meta[id].deps.textures, deps.textures)
    clone(g_meta[id].deps.fonts, deps.fonts)
    clone(g_meta[id].deps.heightmaps, deps.heightmaps)

    values[id] <- value
    g_meta[id].state = AssetState.Ready
    return AssetState.Ready
}

//! Stores a value that was just produced synchronously (editor save paths), so a following
//! read sees it without a read. `value` is moved into the table.
def public Store(var values : table<uint64; auto(TT)?>; kind : string; id : uint64; var value : TT?;
                 deps : Content::Dependencies) {
    var meta : AssetMeta
    meta.kind = kind
    meta.state = value != null ? AssetState.Ready : AssetState.Failed
    clone(meta.deps.prefabs, deps.prefabs)
    clone(meta.deps.meshes, deps.meshes)
    clone(meta.deps.materials, deps.materials)
    clone(meta.deps.textures, deps.textures)
    clone(meta.deps.fonts, deps.fonts)
    clone(meta.deps.heightmaps, deps.heightmaps)
    g_meta[id] <- meta
    values[id] <- value
}

def public State(id : uint64) : AssetState {
    if (!key_exists(g_meta, id)) {
        return AssetState.Failed
    }
    return g_meta[id].state
}

def public Has(id : uint64) : bool {
    return key_exists(g_meta, id)
}

def public Dependencies(id : uint64) : Content::Dependencies {
    var deps : Content::Dependencies
    if (key_exists(g_meta, id)) {
        clone(deps.prefabs, g_meta[id].deps.prefabs)
        clone(deps.meshes, g_meta[id].deps.meshes)
        clone(deps.materials, g_meta[id].deps.materials)
        clone(deps.textures, g_meta[id].deps.textures)
        clone(deps.fonts, g_meta[id].deps.fonts)
        clone(deps.heightmaps, g_meta[id].deps.heightmaps)
    }
    return <- deps
}

//! Drops a record (loaded or not). A pending text request is cancelled.
def public Invalidate(var values : table<uint64; auto(TT)?>; id : uint64) {
    if (!key_exists(g_meta, id)) {
        return
    }

    if (g_meta[id].handle != 0ul) {
        Assets::CancelText(g_meta[id].handle)
        g_meta[id].handle = 0ul
    }
    erase(g_meta, id)
    erase(values, id)
}

//! Drops only an asset that is still loading: one that already became ready stays cached
//! when a request is aborted. This is what `Loader::Abort` needs.
def public Cancel(var values : table<uint64; auto(TT)?>; id : uint64) {
    if (!key_exists(g_meta, id)) {
        return
    }

    if (g_meta[id].state != AssetState.Loading) {
        return
    }
    if (g_meta[id].handle != 0ul) {
        Assets::CancelText(g_meta[id].handle)
        g_meta[id].handle = 0ul
    }
    erase(g_meta, id)
    erase(values, id)
}

//! Drops every record of one kind (ready or failed) from the ledger and its value table.
def public Clear(var values : table<uint64; auto(TT)?>; kind : string) {
    for (key in keys(g_meta)) {
        if (g_meta[key].kind == kind) {
            Invalidate(values, key)
        }
    }
}
