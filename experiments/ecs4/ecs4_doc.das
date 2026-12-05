options gen2
options no_aot
options relaxed_assign = false

module ecs4_doc public

//! Document layer: ConfigFormat is used only to move a scene or prefab to and from disk.
//!
//! `EcsDocument` is the object the runtime and the editor hold. A component, a script block
//! and a relationship each carry two things: the value already serialized as text (`saved`)
//! and a closure that writes the typed value into a spawn plan. Parsing turns text into
//! typed values *once*; spawning never reads config text. `EcsTemplate` stays a pure spawn
//! plan and does not know about documents.
//!
//! The macros `[Component]`, `[Script]` and `[Relationship]` register the two directions in
//! `RegisterComponentDoc`/`RegisterScriptDoc`/`RegisterRelationshipDoc`. Those generated
//! functions keep the type at the call site; this module is the only place that requires
//! ConfigFormat.
//!
//! Format (pre-order nodes, relations in a flat tail):
//!
//!     version: u32 = 1
//!     kind: string = "scene"
//!     nodes: OBJ[] = [
//!         {
//!             parent: i32 = -1
//!             components: OBJ[] = [ { type: string = "Transform", value: OBJ = {...} } ]
//!             scripts: OBJ[] = [ { type: string = "Door", value: OBJ = {...} } ]
//!         }
//!     ]
//!     relations: OBJ[] = [
//!         { source: i32 = 0, rel: string = "Owns", target: OBJ = { node: i32 = 1 },
//!           value: OBJ = { count: i32 = 3 } }
//!     ]
//!
//! `parent` is the special hierarchy field (`ChildOf` stays out of `relations` so nodes are
//! linked in one pass). Everything else is a relationship in the tail; `target` is an
//! object so type/asset/external kinds can be added without a format break.

require ecs4
require math
require daslib/strings_boost
require tryengine/ConfigFormat public
require tryengine/ConfigFormatBoost public

enum public EcsDocKind {
    Scene
    Prefab
}

struct public EcsDocValue {
    //! One component or script block of a document node. The typed value lives in `spawn`;
    //! `saved` is the value as text, so writing the document never re-serializes anything.
    hash  : uint64
    name  : string
    saved : string
    spawn : lambda<(var t : ecs4::EcsTemplate; idx : int) : void>
}

struct public EcsDocRelation {
    //! One relationship in the document tail. `saved` is empty for a tag relationship.
    source : int
    target : int
    rel    : uint64
    name   : string
    saved  : string
    spawn  : lambda<(var t : ecs4::EcsTemplate; source : int; target : int) : void>
}

struct public EcsDocNode {
    //! One entity of a document: hierarchy plus its component and script blocks.
    parent     : int = -1
    components : array<EcsDocValue?>
    scripts    : array<EcsDocValue?>
}

struct public EcsDocument {
    //! A scene or a prefab. The only difference today is `kind`: a prefab is marked
    //! `Prefab` by its producer, a scene is applied to the world.
    kind      : EcsDocKind = EcsDocKind.Scene
    name      : string
    nodes     : array<EcsDocNode?>
    relations : array<EcsDocRelation?>
}

// ---------------------------------------------------------------- registries

struct DocValueIO {
    name     : string
    read     : lambda<(var cfg : ConfigFormat::StructField?) : EcsDocValue?>
    snapshot : lambda<(eid : ecs4::Entity) : EcsDocValue?>
}

struct DocRelationIO {
    name     : string
    read     : lambda<(source : int; target : int; var cfg : ConfigFormat::StructField?) : EcsDocRelation?>
    snapshot : lambda<(source : int; target : int; eid : ecs4::Entity;
                       target_eid : ecs4::Entity) : EcsDocRelation?>
}

var g_doc_components : table<uint64; DocValueIO>
var g_doc_component_names : table<string; uint64>
var g_doc_scripts : table<uint64; DocValueIO>
var g_doc_script_names : table<string; uint64>
var g_doc_relations : table<uint64; DocRelationIO>

def public RegisterComponentDoc(hash : uint64; name : string;
                                read : lambda<(var cfg : ConfigFormat::StructField?) : EcsDocValue?>;
                                snapshot : lambda<(eid : ecs4::Entity) : EcsDocValue?>) {
    //! Called from the generated `[init]` of every `[Component]`.
    g_doc_components[hash] = DocValueIO(name = name, read = read, snapshot = snapshot)
    g_doc_component_names[name] = hash
}

def public RegisterScriptDoc(hash : uint64; name : string;
                             read : lambda<(var cfg : ConfigFormat::StructField?) : EcsDocValue?>;
                             snapshot : lambda<(eid : ecs4::Entity) : EcsDocValue?>) {
    //! Called from the generated `[init]` of every `[Script]`.
    g_doc_scripts[hash] = DocValueIO(name = name, read = read, snapshot = snapshot)
    g_doc_script_names[name] = hash
}

def public RegisterRelationshipDoc(rel : uint64; name : string;
                                   read : lambda<(source : int; target : int;
                                     var cfg : ConfigFormat::StructField?) : EcsDocRelation?>;
                                   snapshot : lambda<(source : int; target : int; eid : ecs4::Entity;
                                     target_eid : ecs4::Entity) : EcsDocRelation?>) {
    //! Called from the generated `[init]` of every `[Relationship]`.
    g_doc_relations[rel] = DocRelationIO(name = name, read = read, snapshot = snapshot)
}

// ---------------------------------------------------------------- typed values

def public ReadInto(var cfg : ConfigFormat::StructField?; var out : auto(T)) {
    //! Decodes a config value into a typed variable. Generated document readers call this,
    //! so the ConfigFormat dependency stays here and does not leak into user modules.
    move_to_ref(out, _::from_CF(cfg, type<T>))
}

def public WriteValue(value : auto(T)) : string {
    //! Encodes a typed value as text. Used when a live entity is captured.
    var node = _::CF(value)
    return WriteCfgText(node)
}

// ---------------------------------------------------------------- config writer
//
// The engine writer iterates object keys in hash order, so two saves of the same scene
// differ. Documents are text under version control, so this writer sorts keys, escapes
// strings and normalizes the `OBJ_DEPRECATED` type name that `CF` still produces.

def private NormTypeName(name : string) : string {
    if (name == "OBJ_DEPRECATED") {
        return "OBJ"
    }
    if (ends_with(name, "[]")) {
        return "{NormTypeName(slice(name, 0, length(name) - 2))}[]"
    }
    return name
}

def private SortedKeys(var obj : table<string; ConfigFormat::StructField?>) : array<string> {
    var names : array<string>
    for (k in keys(obj)) {
        names |> push(k)
    }
    sort(names)
    return <- names
}

def private WriteQuoted(var w : StringBuilderWriter; s : string) {
    var out : array<uint8>
    for (ch in s) {
        if (ch == '"') {
            out |> push(uint8('\\'))
            out |> push(uint8('"'))
        } elif (ch == '\\') {
            out |> push(uint8('\\'))
            out |> push(uint8('\\'))
        } elif (ch == '\n') {
            out |> push(uint8('\\'))
            out |> push(uint8('n'))
        } elif (ch == '\r') {
            out |> push(uint8('\\'))
            out |> push(uint8('r'))
        } elif (ch == '\t') {
            out |> push(uint8('\\'))
            out |> push(uint8('t'))
        } else {
            out |> push(uint8(ch))
        }
    }
    w |> write("\"")
    w |> write(string(out))
    w |> write("\"")
}

def private WriteCfgValue(var w : StringBuilderWriter; var f : ConfigFormat::StructField?; depth : int) {
    //! Writes the value of a config node (without its field name and type).
    if (f == null) {
        w |> write("null")
        return
    }
    assume val = f.value
    if (val is _string) {
        WriteQuoted(w, val as _string)
    } elif (val is _double) {
        w |> write(val as _double)
    } elif (val is _float) {
        w |> write(val as _float)
    } elif (val is _int) {
        w |> write(val as _int)
    } elif (val is _int64) {
        w |> write(val as _int64)
    } elif (val is _int16) {
        w |> write(val as _int16)
    } elif (val is _int8) {
        w |> write(int(val as _int8))
    } elif (val is _uint) {
        w |> write("{val as _uint:d}")
    } elif (val is _uint64) {
        w |> write("{val as _uint64:d}")
    } elif (val is _uint16) {
        w |> write("{val as _uint16:d}")
    } elif (val is _uint8) {
        w |> write("{val as _uint8:d}")
    } elif (val is _bool) {
        w |> write((val as _bool) ? "true" : "false")
    } elif (val is _float2) {
        let v = val as _float2
        w |> write("[{v.x} {v.y}]")
    } elif (val is _float3) {
        let v = val as _float3
        w |> write("[{v.x} {v.y} {v.z}]")
    } elif (val is _float4) {
        let v = val as _float4
        w |> write("[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _int2) {
        let v = val as _int2
        w |> write("[{v.x} {v.y}]")
    } elif (val is _int3) {
        let v = val as _int3
        w |> write("[{v.x} {v.y} {v.z}]")
    } elif (val is _int4) {
        let v = val as _int4
        w |> write("[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _uint2) {
        let v = val as _uint2
        w |> write("[{v.x} {v.y}]")
    } elif (val is _uint3) {
        let v = val as _uint3
        w |> write("[{v.x} {v.y} {v.z}]")
    } elif (val is _uint4) {
        let v = val as _uint4
        w |> write("[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _array) {
        var arr := val as _array
        if (length(arr) == 0) {
            w |> write("[]")
        } else {
            w |> write("[\n")
            for (i in range(length(arr))) {
                write_chars(w, '\t', depth + 1)
                WriteCfgValue(w, arr[i], depth + 1)
                w |> write("\n")
            }
            write_chars(w, '\t', depth)
            w |> write("]")
        }
    } elif (val is _object) {
        var obj := val as _object
        w |> write("\{\n")
        for (k in SortedKeys(obj)) {
            write_chars(w, '\t', depth + 1)
            w |> write(k)
            w |> write(": ")
            w |> write(NormTypeName(obj[k].typeName))
            w |> write(" = ")
            var field = obj[k]
            WriteCfgValue(w, field, depth + 1)
            w |> write("\n")
        }
        write_chars(w, '\t', depth)
        w |> write("\}")
    }
}

def public WriteCfgText(var f : ConfigFormat::StructField?) : string {
    //! Value text for a document block; an absent value is the empty string, not `null`.
    if (f == null) return ""
    var field = f
    return build_string() $(var w) {
        WriteCfgValue(w, field, 0)
    }
}

// ---------------------------------------------------------------- document writer

def private WriteFragment(var w : StringBuilderWriter; text : string; depth : int) {
    //! Embeds a value text produced at depth 0 into a document at `depth`.
    var first = true
    for (line in split(text, "\n")) {
        if (!first) {
            w |> write("\n")
            write_chars(w, '\t', depth)
        }
        w |> write(line)
        first = false
    }
}

def private WriteEntry(var w : StringBuilderWriter; var v : EcsDocValue?; depth : int) {
    write_chars(w, '\t', depth)
    w |> write("\{\n")
    write_chars(w, '\t', depth + 1)
    w |> write("type: string = ")
    WriteQuoted(w, unsafe((*v).name))
    w |> write("\n")
    if (!empty(unsafe((*v).saved))) {
        write_chars(w, '\t', depth + 1)
        w |> write("value: OBJ = ")
        WriteFragment(w, unsafe((*v).saved), depth + 1)
        w |> write("\n")
    }
    write_chars(w, '\t', depth)
    w |> write("\}")
}

def public WriteDocument(var doc : EcsDocument) : string {
    //! Serializes a document. Nodes keep their order, components are sorted by type name,
    //! scripts keep attach order, object fields are sorted by key.
    return build_string() $(var w) {
        w |> write("version: u32 = 1\n")
        w |> write("kind: string = ")
        WriteQuoted(w, doc.kind == EcsDocKind.Prefab ? "prefab" : "scene")
        w |> write("\n")
        if (!empty(doc.name)) {
            w |> write("name: string = ")
            WriteQuoted(w, doc.name)
            w |> write("\n")
        }
        if (length(doc.nodes) == 0) {
            w |> write("nodes: OBJ[] = []\n")
        } else {
        w |> write("nodes: OBJ[] = [\n")
        for (ni in range(length(doc.nodes))) {
            var n = doc.nodes[ni]
            write_chars(w, '\t', 1)
            w |> write("\{\n")
            write_chars(w, '\t', 2)
            w |> write("parent: i32 = {unsafe((*n).parent)}\n")
            write_chars(w, '\t', 2)
            w |> write("components: OBJ[] = ")
            if (length(unsafe((*n).components)) == 0) {
                w |> write("[]\n")
            } else {
                w |> write("[\n")
                for (ci in range(length(unsafe((*n).components)))) {
                    WriteEntry(w, unsafe((*n).components[ci]), 3)
                    if (ci + 1 < length(unsafe((*n).components))) {
                        w |> write(",")
                    }
                    w |> write("\n")
                }
                write_chars(w, '\t', 2)
                w |> write("]\n")
            }
            write_chars(w, '\t', 2)
            w |> write("scripts: OBJ[] = ")
            if (length(unsafe((*n).scripts)) == 0) {
                w |> write("[]\n")
            } else {
                w |> write("[\n")
                for (si in range(length(unsafe((*n).scripts)))) {
                    WriteEntry(w, unsafe((*n).scripts[si]), 3)
                    if (si + 1 < length(unsafe((*n).scripts))) {
                        w |> write(",")
                    }
                    w |> write("\n")
                }
                write_chars(w, '\t', 2)
                w |> write("]\n")
            }
            write_chars(w, '\t', 1)
            w |> write("\}")
            if (ni + 1 < length(doc.nodes)) {
                w |> write(",")
            }
            w |> write("\n")
        }
        w |> write("]\n")
        }
        if (length(doc.relations) == 0) {
            w |> write("relations: OBJ[] = []\n")
            return
        }
        w |> write("relations: OBJ[] = [\n")
        for (ri in range(length(doc.relations))) {
            var r = doc.relations[ri]
            write_chars(w, '\t', 1)
            w |> write("\{\n")
            write_chars(w, '\t', 2)
            w |> write("source: i32 = {unsafe((*r).source)}\n")
            write_chars(w, '\t', 2)
            w |> write("rel: string = ")
            WriteQuoted(w, unsafe((*r).name))
            w |> write("\n")
            write_chars(w, '\t', 2)
            w |> write("target: OBJ = \{\n")
            write_chars(w, '\t', 3)
            w |> write("node: i32 = {unsafe((*r).target)}\n")
            write_chars(w, '\t', 2)
            w |> write("\}\n")
            if (!empty(unsafe((*r).saved))) {
                write_chars(w, '\t', 2)
                w |> write("value: OBJ = ")
                WriteFragment(w, unsafe((*r).saved), 2)
                w |> write("\n")
            }
            write_chars(w, '\t', 1)
            w |> write("\}")
            if (ri + 1 < length(doc.relations)) {
                w |> write(",")
            }
            w |> write("\n")
        }
        w |> write("]\n")
    }
}

// ---------------------------------------------------------------- document reader

def private CfgString(var obj : table<string; ConfigFormat::StructField?>; name : string) : string {
    var result = ""
    if (key_exists(obj, name)) {
        var cf = obj[name]
        result = from_CF(cf, type<string>)
    }
    return result
}

def private CfgInt(var obj : table<string; ConfigFormat::StructField?>; name : string; defaultValue : int) : int {
    var result = defaultValue
    if (key_exists(obj, name)) {
        var cf = obj[name]
        result = from_CF(cf, type<int>)
    }
    return result
}

def private ReadValueArray(cf : ConfigFormat::StructField?; var out : array<EcsDocValue?>; scripts : bool) {
    if (cf == null || !(cf.value is _array)) {
        panic("ecs4_doc: a node value list is not an array")
    }
    var arr := cf.value as _array
    for (i in range(length(arr))) {
        var e = arr[i]
        if (e == null || !(e.value is _object)) {
            panic("ecs4_doc: a component/script entry is not an object")
        }
        var obj := e.value as _object
        let typeName = CfgString(obj, "type")
        var valueCfg : ConfigFormat::StructField?
        if (key_exists(obj, "value")) {
            valueCfg = obj["value"]
        }
        var v : EcsDocValue?
        if (scripts) {
            if (!key_exists(g_doc_script_names, typeName)) {
                panic("ecs4_doc: unknown script '{typeName}'")
            }
            v = g_doc_scripts[g_doc_script_names[typeName]].read(valueCfg)
        } else {
            if (!key_exists(g_doc_component_names, typeName)) {
                panic("ecs4_doc: unknown component '{typeName}'")
            }
            v = g_doc_components[g_doc_component_names[typeName]].read(valueCfg)
        }
        if (v == null) {
            panic("ecs4_doc: '{typeName}' was not decoded")
        }
        out |> push(v)
    }
}

def private ParseNodes(cf : ConfigFormat::StructField?; var doc : EcsDocument) {
    if (cf == null || !(cf.value is _array)) {
        panic("ecs4_doc: 'nodes' is not an array")
    }
    var arr := cf.value as _array
    for (ni in range(length(arr))) {
        var n = arr[ni]
        if (n == null || !(n.value is _object)) {
            panic("ecs4_doc: a node is not an object")
        }
        var nodeObj := n.value as _object
        var node <- new EcsDocNode()
        node.parent = CfgInt(nodeObj, "parent", -1)
        if (key_exists(nodeObj, "components")) {
            var comps = nodeObj["components"]
            ReadValueArray(comps, unsafe((*node).components), false)
        }
        if (key_exists(nodeObj, "scripts")) {
            var scripts = nodeObj["scripts"]
            ReadValueArray(scripts, unsafe((*node).scripts), true)
        }
        doc.nodes |> push(node)
    }
}

def private ParseRelations(cf : ConfigFormat::StructField?; var doc : EcsDocument) {
    if (cf == null || !(cf.value is _array)) {
        panic("ecs4_doc: 'relations' is not an array")
    }
    var arr := cf.value as _array
    for (ri in range(length(arr))) {
        var r = arr[ri]
        if (r == null || !(r.value is _object)) {
            panic("ecs4_doc: a relation is not an object")
        }
        var relObj := r.value as _object
        let relName = CfgString(relObj, "rel")
        let rel = ecs4::FindRelationship(relName)
        if (rel == 0ul) {
            panic("ecs4_doc: unknown relationship '{relName}'")
        }
        if (rel == ecs4::ChildOfRel()) {
            panic("ecs4_doc: ChildOf is stored as 'parent', not in 'relations'")
        }
        let source = CfgInt(relObj, "source", 0)
        if (!key_exists(relObj, "target")) {
            panic("ecs4_doc: relation has no 'target'")
        }
        var targetCf = relObj["target"]
        if (targetCf == null || !(targetCf.value is _object)) {
            panic("ecs4_doc: relation target is not an object")
        }
        var targetObj := targetCf.value as _object
        let target = CfgInt(targetObj, "node", 0)
        var valueCfg : ConfigFormat::StructField?
        if (key_exists(relObj, "value")) {
            valueCfg = relObj["value"]
        }
        if (!key_exists(g_doc_relations, rel)) {
            panic("ecs4_doc: relationship '{relName}' has no document reader")
        }
        var parsed <- g_doc_relations[rel].read(source, target, valueCfg)
        if (parsed == null) {
            panic("ecs4_doc: relationship '{relName}' was not decoded")
        }
        doc.relations |> push(parsed)
    }
    for (i in range(length(doc.relations))) {
        var r = doc.relations[i]
        unsafe {
            if ((*r).source < 0 || (*r).source >= length(doc.nodes)) {
                panic("ecs4_doc: relation source index is out of range")
            }
            if ((*r).target < 0 || (*r).target >= length(doc.nodes)) {
                panic("ecs4_doc: relation target index is out of range")
            }
        }
    }
}

def public ParseDocument(text : string) : EcsDocument {
    //! ConfigFormat -> document. The only entry point that parses text; scenes and prefabs
    //! hold the result and never touch the format again.
    var error : string
    var root <- read_config(text, error)
    if (root == null) {
        panic("ecs4_doc: {error}")
    }
    if (!(root.value is _object)) {
        panic("ecs4_doc: document root is not an object")
    }
    var rootObj := root.value as _object
    var doc <- default<EcsDocument>
    let kind = CfgString(rootObj, "kind")
    if (kind == "prefab") {
        doc.kind = EcsDocKind.Prefab
    } elif (!empty(kind) && kind != "scene") {
        panic("ecs4_doc: unknown document kind '{kind}'")
    }
    doc.name = CfgString(rootObj, "name")
    if (!key_exists(rootObj, "nodes")) {
        panic("ecs4_doc: document has no 'nodes'")
    }
    var nodesCf = rootObj["nodes"]
    ParseNodes(nodesCf, doc)
    if (key_exists(rootObj, "relations")) {
        var relsCf = rootObj["relations"]
        ParseRelations(relsCf, doc)
    }
    return <- doc
}

// ---------------------------------------------------------------- apply and capture

def public ToTemplate(var doc : EcsDocument) : ecs4::EcsTemplate {
    //! Document -> spawn plan. Parents and relation indices were resolved by the reader,
    //! so this is a single linear pass over nodes and a linear pass over the relation tail.
    var t <- default<ecs4::EcsTemplate>
    for (i in range(length(doc.nodes))) {
        var n = doc.nodes[i]
        unsafe {
            ecs4::AddTemplateNode(t, (*n).parent)
        }
    }
    for (i in range(length(doc.nodes))) {
        var n = doc.nodes[i]
        unsafe {
            for (ci in range(length((*n).components))) {
                (*((*n).components[ci])).spawn(t, i)
            }
            for (si in range(length((*n).scripts))) {
                (*((*n).scripts[si])).spawn(t, i)
            }
        }
    }
    for (ri in range(length(doc.relations))) {
        var r = doc.relations[ri]
        unsafe {
            (*r).spawn(t, (*r).source, (*r).target)
        }
    }
    return <- t
}

def public SpawnDocument(var doc : EcsDocument) : array<ecs4::Entity> {
    //! Spawns a document, returning the entity of every node in document order.
    var t <- ToTemplate(doc)
    return <- ecs4::SpawnTemplate(t)
}

def private SortValues(var values : array<EcsDocValue?>) {
    for (i in range(1, length(values))) {
        var j = i
        while (j > 0) {
            if (unsafe((*values[j]).name) >= unsafe((*values[j - 1]).name)) break
            var tmp = values[j]
            values[j] = values[j - 1]
            values[j - 1] = tmp
            j -= 1
        }
    }
}

def private SortRelations(var values : array<EcsDocRelation?>) {
    for (i in range(1, length(values))) {
        var j = i
        while (j > 0) {
            let a = unsafe(values[j])
            let b = unsafe(values[j - 1])
            if (a.source > b.source) break
            if (a.source == b.source && a.name > b.name) break
            if (a.source == b.source && a.name == b.name && a.target >= b.target) break
            var tmp = values[j]
            values[j] = values[j - 1]
            values[j - 1] = tmp
            j -= 1
        }
    }
}

def public CaptureDocument(root : ecs4::Entity; kind : EcsDocKind = EcsDocKind.Scene;
                           name : string = "") : EcsDocument {
    //! Live subtree -> document. Reuses `CaptureTemplate` for the hierarchy and the pair
    //! tail; components come from the registered capture functions and scripts keep their
    //! attach order.
    var doc <- default<EcsDocument>
    doc.kind = kind
    doc.name = name
    var tpl <- ecs4::CaptureTemplate(root)
    var componentHashes : array<uint64>
    for (h in keys(g_doc_components)) {
        componentHashes |> push(h)
    }
    for (i in range(length(tpl.nodes))) {
        var n & = unsafe(*(tpl.nodes[i]))
        var node <- new EcsDocNode(parent = n.parent)
        for (h in componentHashes) {
            var v <- g_doc_components[h].snapshot(n.eid)
            if (v != null) {
                node.components |> push(v)
            }
        }
        SortValues(node.components)
        for (s in ecs4::ScriptsOn(n.eid)) {
            if (!key_exists(g_doc_scripts, s)) continue
            var v <- g_doc_scripts[s].snapshot(n.eid)
            if (v != null) {
                node.scripts |> push(v)
            }
        }
        doc.nodes |> push(node)
    }
    for (ri in range(length(tpl.relations))) {
        var r & = unsafe(*(tpl.relations[ri]))
        if (!key_exists(g_doc_relations, r.rel)) continue
        var source & = unsafe(*(tpl.nodes[r.source]))
        var target & = unsafe(*(tpl.nodes[r.target]))
        var v <- g_doc_relations[r.rel].snapshot(r.source, r.target, source.eid, target.eid)
        if (v != null) {
            doc.relations |> push(v)
        }
    }
    SortRelations(doc.relations)
    return <- doc
}
