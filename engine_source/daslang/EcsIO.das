options gen2
options no_aot
options relaxed_assign = false

module EcsIO shared public

//! Text I/O for scenes and prefabs. ConfigFormat is only transport:
//!
//!     text --ReadTemplate--> EcsTemplate --SpawnTemplate--> world
//!     world --WriteTemplate--> text
//!
//! `EcsTemplate` is the only object; text is produced and consumed here.
//! `[Component]`, `[Script]` and `[Relationship]` register both directions in their
//! `[init]`, so this module is the only one that requires ConfigFormat.
//!
//! Format (pre-order nodes, relations in a flat tail):
//!
//!     version: u32 = 1
//!     kind: string = "scene"
//!     nodes: Node[] = [
//!         {
//!             parent: i32 = -1
//!             components: Component[] = [
//!                 { type: string = "Transform", value: Transform = { ... } }
//!             ]
//!             scripts: Script[] = [
//!                 { type: string = "Door", value: Door = { ... } }
//!             ]
//!         }
//!     ]
//!     relations: Relation[] = [
//!         { source: i32 = 0, rel: string = "Owns", target: NodeRef = { node: i32 = 1 },
//!           value: Owns = { count: i32 = 3 } }
//!     ]
//!
//! `Node`, `Component`, `Script`, `Relation` and `NodeRef` are the known format types;
//! a component, script or pair value carries its real struct name (`Transform`, `Door`,
//! `Owns`). `parent` is the special hierarchy field (`ChildOf` stays out of `relations`).

require tryengine/Ecs public
require math
require daslib/strings_boost
require tryengine/ConfigFormat public
require tryengine/ConfigFormatBoost public

struct public IoText {
    //! Result of encoding a live value: `present` distinguishes "absent" from a tag value
    //! (present with empty text), so no nullable string is needed.
    present : bool
    text    : string
}

enum public EcsTemplateKind {
    Scene
    Prefab
}

// ---------------------------------------------------------------- registries

struct ValueIO {
    //! One component or script type: decode a value into a template node / encode a live
    //! entity. `write` returns null when the value is absent.
    name  : string
    read  : lambda<(var cfg : ConfigFormat::StructField?; var t : Ecs::EcsTemplate; idx : int) : void>
    write : lambda<(eid : Ecs::Entity) : IoText>
}

struct RelationIO {
    //! One relationship type: decode a pair value into the template tail / encode a live
    //! pair. `write` returns null when the pair is absent and "" for a tag relationship.
    name  : string
    read  : lambda<(var cfg : ConfigFormat::StructField?; var t : Ecs::EcsTemplate;
                    source : int; target : int) : void>
    write : lambda<(eid : Ecs::Entity; target : Ecs::Entity) : IoText>
}

//! Resource ids one template needs before it can be spawned. Filled while the text is read,
//! so the loader knows what to request without spawning anything.
struct public EcsTemplateDeps {
    meshes    : array<uint64>
    materials : array<uint64>
    textures  : array<uint64>
    fonts     : array<uint64>
}

//! One component type that names resources: its reader fills the dependency set. `Model` uses
//! this for the mesh and material of `ModelRender`; the text layer itself knows no resource ids.
struct DepsReader {
    read : lambda<(var cfg : ConfigFormat::StructField?; var deps : EcsTemplateDeps) : void>
}

var g_io_deps : table<uint64; DepsReader>

def public RegisterComponentDeps(hash : uint64;
                                 read : lambda<(var cfg : ConfigFormat::StructField?;
                                   var deps : EcsTemplateDeps) : void>) {
    //! Called from `[init]` of the module that owns the resources a component names.
    g_io_deps[hash] = DepsReader(read = read)
}

var g_io_components : table<uint64; ValueIO>
var g_io_component_names : table<string; uint64>
var g_io_scripts : table<uint64; ValueIO>
var g_io_script_names : table<string; uint64>
var g_io_relations : table<uint64; RelationIO>

def public RegisterComponentIO(hash : uint64; name : string;
                               read : lambda<(var cfg : ConfigFormat::StructField?;
                                 var t : Ecs::EcsTemplate; idx : int) : void>;
                               write : lambda<(eid : Ecs::Entity) : IoText>) {
    //! Called from the generated `[init]` of every `[Component]`.
    g_io_components[hash] = ValueIO(name = name, read = read, write = write)
    g_io_component_names[name] = hash
}

def public RegisterScriptIO(hash : uint64; name : string;
                            read : lambda<(var cfg : ConfigFormat::StructField?;
                              var t : Ecs::EcsTemplate; idx : int) : void>;
                            write : lambda<(eid : Ecs::Entity) : IoText>) {
    //! Called from the generated `[init]` of every `[Script]`.
    g_io_scripts[hash] = ValueIO(name = name, read = read, write = write)
    g_io_script_names[name] = hash
}

def public RegisterRelationshipIO(rel : uint64; name : string;
                                  read : lambda<(var cfg : ConfigFormat::StructField?;
                                    var t : Ecs::EcsTemplate;
                                    source : int; target : int) : void>;
                                  write : lambda<(eid : Ecs::Entity;
                                    target : Ecs::Entity) : IoText>) {
    //! Called from the generated `[init]` of every `[Relationship]`.
    g_io_relations[rel] = RelationIO(name = name, read = read, write = write)
}

// ---------------------------------------------------------------- typed values

def public ReadInto(var cfg : ConfigFormat::StructField?; var out : auto(T)) {
    //! Decodes a config value into a typed variable. Generated readers call this, so the
    //! ConfigFormat dependency stays here and does not leak into user modules.
    move_to_ref(out, _::from_CF(cfg, type<T>))
}

def public WriteValue(value : auto(T)) : string {
    //! Encodes a typed value as text; the caller writes the field name and struct type.
    var node = _::CF(value)
    return WriteCfgText(node)
}

// ---------------------------------------------------------------- config writer
//
// The engine writer iterates object keys in hash order, so two saves of the same scene
// differ. This writer sorts keys and escapes strings; a scene under version control stays
// stable. Struct fields keep the types that reflection gives them.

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
            var field = obj[k]
            w |> write(field.typeName)
            w |> write(" = ")
            WriteCfgValue(w, field, depth + 1)
            w |> write("\n")
        }
        write_chars(w, '\t', depth)
        w |> write("\}")
    }
}

def private WriteCfgText(var f : ConfigFormat::StructField?) : string {
    //! Value text for one block; an absent value is the empty string, not `null`.
    if (f == null) return ""
    var field = f
    return build_string() $(var w) {
        WriteCfgValue(w, field, 0)
    }
}

// ---------------------------------------------------------------- writer

struct EntryText {
    name : string
    text : string
}

def private SortEntries(var entries : array<EntryText>) {
    for (i in range(1, length(entries))) {
        var j = i
        while (j > 0 && entries[j].name < entries[j - 1].name) {
            var tmp = entries[j]
            entries[j] = entries[j - 1]
            entries[j - 1] = tmp
            j -= 1
        }
    }
}

def private WriteFragment(var w : StringBuilderWriter; text : string; depth : int) {
    //! Embeds a value text produced at depth 0 into a file at `depth`.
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

def private WriteEntry(var w : StringBuilderWriter; name : string; text : string; depth : int) {
    write_chars(w, '\t', depth)
    w |> write("\{\n")
    write_chars(w, '\t', depth + 1)
    w |> write("type: string = ")
    WriteQuoted(w, name)
    if (!empty(text)) {
        w |> write("\n")
        write_chars(w, '\t', depth + 1)
        w |> write("value: {name} = ")
        WriteFragment(w, text, depth + 1)
    }
    w |> write("\n")
    write_chars(w, '\t', depth)
    w |> write("\}")
}

def public WriteTemplate(root : Ecs::Entity; kind : EcsTemplateKind = EcsTemplateKind.Scene;
                         name : string = "") : string {
    //! Serializes a live subtree.
    var roots : array<Ecs::Entity>
    roots |> push(root)
    return WriteTemplateRoots(roots, kind, name)
}

def public WriteNode(eid : Ecs::Entity) : string {
    //! Serializes one node without its children: the editor's per-entity undo snapshot.
    var tpl <- Ecs::CaptureNodeOnly(eid)
    return WriteTemplateOf(tpl, EcsTemplateKind.Prefab, "")
}

def public WriteTemplateOf(var tpl : Ecs::EcsTemplate; kind : EcsTemplateKind = EcsTemplateKind.Scene;
                           name : string = "") : string {
    //! Serializes a ready spawn plan. Components are sorted by type name, scripts keep attach
    //! order, object fields are sorted by key: the same world always gives the same text.
    var componentHashes : array<uint64>
    for (h in keys(g_io_components)) {
        componentHashes |> push(h)
    }
    return build_string() $(var w) {
        w |> write("version: u32 = 1\n")
        w |> write("kind: string = ")
        WriteQuoted(w, kind == EcsTemplateKind.Prefab ? "prefab" : "scene")
        w |> write("\n")
        if (!empty(name)) {
            w |> write("name: string = ")
            WriteQuoted(w, name)
            w |> write("\n")
        }
        w |> write("nodes: Node[] = ")
        if (length(tpl.nodes) == 0) {
            w |> write("[]\n")
        } else {
            w |> write("[\n")
            for (i in range(length(tpl.nodes))) {
                var n & = unsafe(*(tpl.nodes[i]))
                write_chars(w, '\t', 1)
                w |> write("\{\n")
                write_chars(w, '\t', 2)
                w |> write("parent: i32 = {n.parent}\n")
                var entries : array<EntryText>
                for (h in componentHashes) {
                    let r = g_io_components[h].write(n.eid)
                    if (r.present) {
                        entries |> push(EntryText(name = g_io_components[h].name, text = r.text))
                    }
                }
                SortEntries(entries)
                write_chars(w, '\t', 2)
                w |> write("components: Component[] = ")
                if (length(entries) == 0) {
                    w |> write("[]\n")
                } else {
                    w |> write("[\n")
                    for (ci in range(length(entries))) {
                        WriteEntry(w, entries[ci].name, entries[ci].text, 3)
                        if (ci + 1 < length(entries)) {
                            w |> write(",")
                        }
                        w |> write("\n")
                    }
                    write_chars(w, '\t', 2)
                    w |> write("]\n")
                }
                var scriptEntries : array<EntryText>
                for (s in Ecs::ScriptsOn(n.eid)) {
                    if (!key_exists(g_io_scripts, s)) continue
                    let r = g_io_scripts[s].write(n.eid)
                    if (r.present) {
                        scriptEntries |> push(EntryText(name = g_io_scripts[s].name, text = r.text))
                    }
                }
                write_chars(w, '\t', 2)
                w |> write("scripts: Script[] = ")
                if (length(scriptEntries) == 0) {
                    w |> write("[]\n")
                } else {
                    w |> write("[\n")
                    for (si in range(length(scriptEntries))) {
                        WriteEntry(w, scriptEntries[si].name, scriptEntries[si].text, 3)
                        if (si + 1 < length(scriptEntries)) {
                            w |> write(",")
                        }
                        w |> write("\n")
                    }
                    write_chars(w, '\t', 2)
                    w |> write("]\n")
                }
                write_chars(w, '\t', 1)
                w |> write("\}")
                if (i + 1 < length(tpl.nodes)) {
                    w |> write(",")
                }
                w |> write("\n")
            }
            w |> write("]\n")
        }
        w |> write("relations: Relation[] = ")
        if (length(tpl.relations) == 0) {
            w |> write("[]\n")
        } else {
            w |> write("[\n")
            for (ri in range(length(tpl.relations))) {
                var r & = unsafe(*(tpl.relations[ri]))
                if (!key_exists(g_io_relations, r.rel)) continue
                var src & = unsafe(*(tpl.nodes[r.source]))
                var dst & = unsafe(*(tpl.nodes[r.target]))
                let wres = g_io_relations[r.rel].write(src.eid, dst.eid)
                if (!wres.present) continue
                write_chars(w, '\t', 1)
                w |> write("\{\n")
                write_chars(w, '\t', 2)
                w |> write("source: i32 = {r.source}\n")
                write_chars(w, '\t', 2)
                w |> write("rel: string = ")
                WriteQuoted(w, g_io_relations[r.rel].name)
                w |> write("\n")
                write_chars(w, '\t', 2)
                w |> write("target: NodeRef = \{\n")
                write_chars(w, '\t', 3)
                w |> write("node: i32 = {r.target}\n")
                write_chars(w, '\t', 2)
                w |> write("\}\n")
                if (!empty(wres.text)) {
                    write_chars(w, '\t', 2)
                    w |> write("value: {g_io_relations[r.rel].name} = ")
                    WriteFragment(w, wres.text, 2)
                    w |> write("\n")
                }
                write_chars(w, '\t', 1)
                w |> write("\}")
                if (ri + 1 < length(tpl.relations)) {
                    w |> write(",")
                }
                w |> write("\n")
            }
            w |> write("]\n")
        }
    }
}

def public WriteTemplateRoots(roots : array<Ecs::Entity>; kind : EcsTemplateKind = EcsTemplateKind.Scene;
                              name : string = "") : string {
    //! Serializes a live forest: a scene has several roots, and each is captured with its
    //! subtree before the plan is written.
    var tpl <- Ecs::CaptureTemplateRoots(roots)
    return WriteTemplateOf(tpl, kind, name)
}

// ---------------------------------------------------------------- reader
//
// A malformed file must not kill the editor: the reader never panics, it records the first
// error in `g_read_error` and unwinds. The caller takes the error and decides what a broken
// scene or prefab means; nothing is spawned when the read failed.

var g_read_error : string

def private Fail(message : string) {
    if (empty(g_read_error)) {
        g_read_error = message
    }
}

//! First error of the last read, without clearing it.
def public LastReadError() : string {
    return g_read_error
}

//! First error of the last read; clears it, so the next read starts clean.
def public TakeReadError() : string {
    var message := g_read_error
    g_read_error = ""
    return <- message
}

def private CfgString(var obj : table<string; ConfigFormat::StructField?>; name : string;
                      defaultValue : string = "") : string {
    if (!key_exists(obj, name)) return defaultValue
    var cf = obj[name]
    if (cf == null || !(cf.value is _string)) return defaultValue
    return from_CF(cf, type<string>)
}

def private CfgInt(var obj : table<string; ConfigFormat::StructField?>; name : string;
                   defaultValue : int) : int {
    if (!key_exists(obj, name)) return defaultValue
    var cf = obj[name]
    if (cf == null) return defaultValue
    assume v = cf.value
    if (v is _int) return v as _int
    if (v is _uint) return int(v as _uint)
    if (v is _int64) return int(v as _int64)
    if (v is _uint64) return int(v as _uint64)
    Fail("field '{name}' is not an integer")
    return defaultValue
}

def private ParseValues(cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate; idx : int;
                        scripts : bool; var deps : EcsTemplateDeps) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("a node value list is not an array")
        return false
    }
    var arr := cf.value as _array
    for (i in range(length(arr))) {
        var e = arr[i]
        if (e == null || !(e.value is _object)) {
            Fail("a component/script entry is not an object")
            return false
        }
        var obj := e.value as _object
        let typeName = CfgString(obj, "type")
        var valueCfg : ConfigFormat::StructField?
        if (key_exists(obj, "value")) {
            valueCfg = obj["value"]
        }
        if (scripts) {
            if (!key_exists(g_io_script_names, typeName)) {
                Fail("unknown script '{typeName}'")
                return false
            }
            g_io_scripts[g_io_script_names[typeName]].read(valueCfg, t, idx)
        } else {
            if (!key_exists(g_io_component_names, typeName)) {
                Fail("unknown component '{typeName}'")
                return false
            }
            let hash = g_io_component_names[typeName]
            g_io_components[hash].read(valueCfg, t, idx)
            if (key_exists(g_io_deps, hash)) {
                g_io_deps[hash].read(valueCfg, deps)
            }
        }
    }
    return true
}

def private ParseNodes(cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate;
                       var deps : EcsTemplateDeps) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("'nodes' is not an array")
        return false
    }
    var arr := cf.value as _array
    for (ni in range(length(arr))) {
        var n = arr[ni]
        if (n == null || !(n.value is _object)) {
            Fail("a node is not an object")
            return false
        }
        var nodeObj := n.value as _object
        let idx = Ecs::AddTemplateNode(t, CfgInt(nodeObj, "parent", -1))
        if (key_exists(nodeObj, "components")) {
            var comps = nodeObj["components"]
            if (!ParseValues(comps, t, idx, false, deps)) return false
        }
        if (key_exists(nodeObj, "scripts")) {
            var scripts = nodeObj["scripts"]
            if (!ParseValues(scripts, t, idx, true, deps)) return false
        }
    }
    return true
}

def private ParseRelations(cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("'relations' is not an array")
        return false
    }
    var arr := cf.value as _array
    for (ri in range(length(arr))) {
        var r = arr[ri]
        if (r == null || !(r.value is _object)) {
            Fail("a relation is not an object")
            return false
        }
        var relObj := r.value as _object
        let relName = CfgString(relObj, "rel")
        let rel = Ecs::FindRelationship(relName)
        if (rel == 0ul) {
            Fail("unknown relationship '{relName}'")
            return false
        }
        if (rel == Ecs::ChildOfRel()) {
            Fail("ChildOf is stored as 'parent', not in 'relations'")
            return false
        }
        let source = CfgInt(relObj, "source", 0)
        if (!key_exists(relObj, "target")) {
            Fail("relation has no 'target'")
            return false
        }
        var targetCf = relObj["target"]
        if (targetCf == null || !(targetCf.value is _object)) {
            Fail("relation target is not an object")
            return false
        }
        var targetObj := targetCf.value as _object
        let target = CfgInt(targetObj, "node", 0)
        var valueCfg : ConfigFormat::StructField?
        if (key_exists(relObj, "value")) {
            valueCfg = relObj["value"]
        }
        if (!key_exists(g_io_relations, rel)) {
            Fail("relationship '{relName}' has no text reader")
            return false
        }
        g_io_relations[rel].read(valueCfg, t, source, target)
    }
    for (i in range(length(t.relations))) {
        var r & = unsafe(*(t.relations[i]))
        if (r.source < 0 || r.source >= length(t.nodes)) {
            Fail("relation source index is out of range")
            return false
        }
        if (r.target < 0 || r.target >= length(t.nodes)) {
            Fail("relation target index is out of range")
            return false
        }
    }
    return true
}

def public ReadTemplate(text : string) : Ecs::EcsTemplate {
    //! Text -> spawn plan. The only entry point that parses text; the runtime holds the
    //! template and never touches ConfigFormat again.
    var deps : EcsTemplateDeps
    return <- ReadTemplateDeps(text, deps)
}

def public ReadTemplateDeps(text : string; var deps : EcsTemplateDeps) : Ecs::EcsTemplate {
    //! Same, and reports the resources the template names. A failed read returns an empty
    //! plan; `TakeReadError` says why.
    g_read_error = ""
    var t <- default<Ecs::EcsTemplate>
    var error : string
    var root <- read_config(text, error)
    if (root == null) {
        Fail(empty(error) ? "the document is not config format" : error)
        return <- t
    }
    if (!(root.value is _object)) {
        Fail("template root is not an object")
        return <- t
    }
    var rootObj := root.value as _object
    if (!key_exists(rootObj, "nodes")) {
        Fail("template has no 'nodes'")
        return <- t
    }
    var nodesCf = rootObj["nodes"]
    if (!ParseNodes(nodesCf, t, deps)) {
        return <- t
    }
    for (i in range(length(t.nodes))) {
        var n & = unsafe(*(t.nodes[i]))
        if (n.parent < -1 || n.parent >= length(t.nodes) || n.parent == i) {
            Fail("node {i} has an invalid parent index")
            return <- t
        }
    }
    if (key_exists(rootObj, "relations")) {
        var relsCf = rootObj["relations"]
        if (!ParseRelations(relsCf, t)) {
            return <- t
        }
    }
    return <- t
}
