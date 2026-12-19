options gen2
options relaxed_assign = false

//! The document cache is a ledger keyed by uid: a record goes Loading -> Ready once, and every
//! later request for the same id is a cache hit. That hit is what makes a second Play
//! instantaneous, and it is also where a bug hid: `AdvanceText` used to take the compile
//! function even for a record that was already Ready, and that record has no text left (the
//! request was consumed when it first compiled). The kind then parsed an empty document, which
//! every format reports as "version 0", and overwrote a good entry with a failure.
//!
//! A kind's table is an ordinary `table<uint64; T?>`, so the check runs on a plain `int?` with
//! a fake compile function: no files, no scene.

require tryengine/content/AssetCache
require tryengine/content/Content
require tryengine/core/Log

struct private ProbeValue {
    value : int
}

var g_failures : int
var g_compile_calls : int
var g_last_text : string
var g_bytes_compile_calls : int

def private Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! Stands in for `Scene::CompileScene`: refuses an empty document, like every real compiler.
def private FakeCompile(id : uint64; var text : string; var deps : Content::Dependencies) : ProbeValue? {
    g_compile_calls++
    g_last_text = text
    if (empty(text)) {
        return null
    }
    return new ProbeValue(value = 1)
}

def private FakeCompileBytes(id : uint64; var bytes : array<uint8>;
                             var deps : Content::Dependencies) : ProbeValue? {
    g_bytes_compile_calls++
    if (length(bytes) == 0) {
        return null
    }
    return new ProbeValue(value = 2)
}

[export]
def main() : int {
    var values : table<uint64; ProbeValue?>
    var stored : ProbeValue? = new ProbeValue(value = 7)
    var deps : Content::Dependencies
    deps.clips |> push(99ul)
    AssetCache::Store(values, "probe", 42ul, stored, deps)
    Check(AssetCache::State(42ul) == AssetCache::AssetState.Ready, "a stored value is Ready")
    Check(AssetCache::Has(42ul), "a stored value has a record")
    var cached_deps <- AssetCache::Dependencies(42ul)
    Check(length(cached_deps.clips) == 1 && cached_deps.clips[0] == 99ul,
          "a stored dependency set keeps its clips")

    // The cache hit: no compile call, and the value that was stored is still there.
    g_compile_calls = 0
    let state = AssetCache::AdvanceText(values, 42ul, @@FakeCompile)
    Check(state == AssetCache::AssetState.Ready, "a Ready record advances as Ready")
    Check(g_compile_calls == 0, "a Ready record is not recompiled")
    if (values[42ul] == null) {
        Check(false, "the cached value survives the advance")
    } else {
        Check(values[42ul].value == 7, "the cached value survives the advance")
    }

    // Advancing twice must not change the answer either: the loader polls until every phase is
    // done, and an id can be asked about on more than one frame.
    Check(AssetCache::AdvanceText(values, 42ul, @@FakeCompile) == AssetCache::AssetState.Ready,
          "a second advance still reports Ready")
    Check(g_compile_calls == 0, "a second advance does not recompile")

    // Binary artifacts use the same ledger and cache hit: a Ready record is not decoded again.
    Check(AssetCache::AdvanceBytes(values, 42ul, @@FakeCompileBytes) == AssetCache::AssetState.Ready,
          "a Ready binary record advances as Ready")
    Check(g_bytes_compile_calls == 0, "a Ready binary record is not recompiled")

    // An invalidated record is gone: the next request reads again instead of trusting the cache.
    AssetCache::Invalidate(values, 42ul)
    Check(!AssetCache::Has(42ul), "an invalidated record is dropped")
    Check(values[42ul] == null, "an invalidated value is dropped")
    Check(AssetCache::AdvanceText(values, 42ul, @@FakeCompile) == AssetCache::AssetState.Failed,
          "an unknown record cannot advance")

    // A record that is not in the ledger is not a cache hit and does not compile anything.
    g_compile_calls = 0
    Check(AssetCache::AdvanceText(values, 43ul, @@FakeCompile) == AssetCache::AssetState.Failed,
          "a document that was never requested fails")
    Check(g_compile_calls == 0, "a missing record is not compiled")
    Check(AssetCache::AdvanceBytes(values, 43ul, @@FakeCompileBytes) == AssetCache::AssetState.Failed,
          "a binary record that was never requested fails")
    Check(g_bytes_compile_calls == 0, "a missing binary record is not compiled")

    if (g_failures > 0) {
        print("-- {g_failures} check(s) failed --\n")
        return 1
    }
    print("ASSET CACHE OK\n")
    return 0
}
