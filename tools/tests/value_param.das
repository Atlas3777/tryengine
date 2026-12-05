options gen2
options relaxed_assign = false

//! `var name : string` is a VALUE parameter in daslang, exactly like `var field : auto(T)`: the
//! callee writes into a copy and the caller keeps its old string. Only `string&` writes back.
//! Structs and arrays are the opposite — a plain `var s : Struct` is already a reference — which
//! is why the trap hides so well: the same signature shape works for one type and not the other.
//!
//! `AssetCache::TakeText` returned the document text through `var text : string`, so every
//! scene and prefab load lost the text and reported "the storage returned an empty text".
//! This test pins the language rule the document cache depends on.

var g_failures = 0

def private Check(condition : bool; what : string) {
    if (!condition) {
        print("FAIL: {what}\n")
        g_failures++
    }
}

struct private Box {
    text : string
}

//! A copy: the caller keeps its empty string.
def private FillByValue(var text : string) {
    text = "written into a copy"
}

//! A reference: this is what an output parameter needs.
def private FillByRef(var text : string&) {
    text = "written through the reference"
}

//! Same shape, struct type: `var` alone already writes back.
def private FillStruct(var box : Box) {
    box.text = "struct fields write back"
}

//! The shape a kind's compile function has: the text is input, so a copy is correct here.
def private ReadOnly(id : uint64; var text : string; var length_out : int&) {
    length_out = length(text)
}

[export]
def main() : int {
    var by_value : string
    FillByValue(by_value)
    Check(empty(by_value), "a plain `var text : string` parameter must not write back")

    var by_ref : string
    FillByRef(by_ref)
    Check(by_ref == "written through the reference", "`var text : string&` must write back")

    var box : Box
    FillStruct(box)
    Check(box.text == "struct fields write back", "`var box : Box` writes back through the reference")

    // An output parameter is usable as an output even when the input is a copy: this is the
    // pair AssetCache::AdvanceText needs (text in, nothing out; the take fills the caller).
    var seen = -1
    ReadOnly(0ul, "twelve bytes", seen)
    Check(seen == 12, "an `int&` output parameter must write back")

    if (g_failures == 0) {
        print("OK: var parameter semantics\n")
    }
    return g_failures == 0 ? 0 : 1
}
