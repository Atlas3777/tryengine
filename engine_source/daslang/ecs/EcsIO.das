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
//!     version: u32 = 2
//!     kind: string = "scene"
//!     nodes: Node[] = [
//!         {
//!             parent: i32 = -1
//!             prefab: u64 = 123                 // instance of another prefab document
//!             components: Component[] = [
//!                 Transform = { ... }           // overrides of the prefab root
//!             ]
//!             scripts: Script[] = [
//!                 Door = { ... }
//!             ]
//!         }
//!     ]
//!     relations: Relation[] = [
//!         { source: i32 = 0, target: i32 = 1, Owns = { count: i32 = 3 } }
//!     ]
//!
//! `Node`, `Component[]`, `Script[]` and `Relation[]` are the containers; a component,
//! script or pair value names its type once, as the field name. The reader looks that name up
//! in the registries, and the registered reader already knows the C++ struct type, so the text
//! never repeats it (`type: string = "X"` + `value: X` is gone).
//! `parent` is the special hierarchy field (`ChildOf` stays out of `relations`); an absent
//! `parent` is a root. `prefab` is the uid of a prefab document: the node becomes that
//! prefab's root with this node's components as overrides, and capture writes the reference
//! rather than the expanded subtree.

require tryengine/ecs/Ecs public
require math
require daslib/linq
require daslib/strings_boost
require tryengine/content/ConfigFormat public
require tryengine/content/ConfigFormatBoost public
require tryResources
require daslib/rtti
require daslib/defer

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

//! Template text version. Bumping it rejects every older document instead of guessing.
let public TEMPLATE_VERSION = 2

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
    //! Prefab documents this template instantiates. The loader must bring them before the
    //! plan is spawned; the spawn itself resolves them from the prefab cache.
    prefabs    : array<uint64>
    meshes     : array<uint64>
    materials  : array<uint64>
    heightmaps : array<uint64>
    clips      : array<uint64>
}

//! One resource field of a component, as the document spells it. The component module declares
//! the field and its channel once; the text reader and the C++ build both use that one row.
struct public ComponentDepsField {
    field : string
    kind  : ContentDependencyKind
}

var g_io_deps : table<uint64; array<ComponentDepsField>>

def public RegisterComponentDeps(t : type<auto(TT)>; fields : array<ComponentDepsField>) {
    //! Called from `[init]` of the module that owns the resources a component names. The type
    //! name is the key the C++ walker sees, so the same row drives both the reader and the pak.
    let hash = Ecs::ecs_hash(type<TT>)
    g_io_deps[hash] <- clone(fields)
    let name = typeinfo rtti_typeinfo(type<TT>).structType.name
    for (field in fields) {
        RegisterContentDependencyField(name, field.field, field.kind)
    }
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
    return ConfigFormat::write_config_value(node)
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
    //! One component, script or relationship value: the name is the type, written once.
    write_chars(w, '\t', depth)
    w |> write(name)
    w |> write(" = ")
    if (empty(text)) {
        w |> write("\{\}")
    } else {
        WriteFragment(w, text, depth)
    }
}

def private WriteEntries(var w : StringBuilderWriter; header : string; entries : array<EntryText>;
                         depth : int) {
    //! A named list (`components`/`scripts`); an empty list writes nothing at all.
    if (length(entries) == 0) {
        return
    }
    write_chars(w, '\t', depth)
    w |> write(header)
    w |> write(" = [\n")
    for (e in entries) {
        WriteEntry(w, e.name, e.text, depth + 1)
        w |> write("\n")
    }
    write_chars(w, '\t', depth)
    w |> write("]\n")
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

def private WriteStringList(var w : StringBuilderWriter; header : string; values : array<string>;
                            depth : int) {
    if (empty(values)) return
    write_chars(w, '\t', depth)
    w |> write(header)
    w |> write(" = [\n")
    for (value in values) {
        write_chars(w, '\t', depth + 1)
        w |> write(ConfigFormat::write_config_string(value))
        w |> write("\n")
    }
    write_chars(w, '\t', depth)
    w |> write("]\n")
}

def private WriteOverrides(var w : StringBuilderWriter; overrides : array<Ecs::EcsTemplateNode?>;
                           depth : int) {
    if (empty(overrides)) return
    write_chars(w, '\t', depth)
    w |> write("overrides: Override[] = [\n")
    for (ov in overrides) {
        if (ov == null) continue
        let o & = unsafe(*ov)
        write_chars(w, '\t', depth + 1)
        w |> write("\{\n")
        write_chars(w, '\t', depth + 2)
        w |> write("path: i32[] = [")
        for (i in range(length(o.path))) {
            if (i > 0) {
                w |> write(" ")
            }
            w |> write("{o.path[i]}")
        }
        w |> write("]\n")

        var entries : array<EntryText>
        for (e in o.component_entries) {
            if (e.serialized) {
                entries |> push(EntryText(name = e.name, text = e.text))
            }
        }
        SortEntries(entries)
        WriteEntries(w, "components: Component[]", entries, depth + 2)

        var scriptEntries : array<EntryText>
        for (e in o.script_entries) {
            if (e.serialized) {
                scriptEntries |> push(EntryText(name = e.name, text = e.text))
            }
        }
        WriteEntries(w, "scripts: Script[]", scriptEntries, depth + 2)
        WriteStringList(w, "removed_components: string[]", o.removed_components, depth + 2)
        WriteStringList(w, "removed_scripts: string[]", o.removed_scripts, depth + 2)
        write_chars(w, '\t', depth + 1)
        w |> write("}\n")
    }
    write_chars(w, '\t', depth)
    w |> write("]\n")
}

def public WriteTemplateOf(var tpl : Ecs::EcsTemplate; kind : EcsTemplateKind = EcsTemplateKind.Scene;
                           name : string = "") : string {
    //! Serializes a ready spawn plan. Components are sorted by type name, scripts keep attach
    //! order, object fields are sorted by key: the same world always gives the same text.
    return build_string() $(var w) {
        w |> write("version: u32 = {TEMPLATE_VERSION}\n")
        w |> write("kind: string = ")
        w |> write(ConfigFormat::write_config_string(kind == EcsTemplateKind.Prefab ? "prefab" : "scene"))
        w |> write("\n")
        if (!empty(name)) {
            w |> write("name: string = ")
            w |> write(ConfigFormat::write_config_string(name))
            w |> write("\n")
        }
        w |> write("nodes: Node[] = ")
        if (length(tpl.nodes) == 0) {
            w |> write("[]\n")
        } else {
            w |> write("[\n")
            for (i in range(length(tpl.nodes))) {
                var n & = unsafe(*(tpl.nodes[i]))
                var entries : array<EntryText>
                for (e in n.component_entries) {
                    if (e.serialized) {
                        entries |> push(EntryText(name = e.name, text = e.text))
                    }
                }
                SortEntries(entries)
                var scriptEntries : array<EntryText>
                for (e in n.script_entries) {
                    if (e.serialized) {
                        scriptEntries |> push(EntryText(name = e.name, text = e.text))
                    }
                }

                write_chars(w, '\t', 1)
                if (n.parent < 0 && n.prefab == 0ul && length(entries) == 0 &&
                    length(scriptEntries) == 0 && length(n.removed_components) == 0 &&
                    length(n.removed_scripts) == 0 && length(n.overrides) == 0) {
                    // An empty root is one token; nothing to indent.
                    w |> write("\{\}\n")
                    continue
                }
                w |> write("\{\n")
                if (n.parent >= 0) {
                    write_chars(w, '\t', 2)
                    w |> write("parent: i32 = {n.parent}\n")
                }
                if (n.prefab != 0ul) {
                    write_chars(w, '\t', 2)
                    w |> write("prefab: u64 = {n.prefab:d}\n")
                }
                WriteEntries(w, "components: Component[]", entries, 2)
                WriteEntries(w, "scripts: Script[]", scriptEntries, 2)
                WriteStringList(w, "removed_components: string[]", n.removed_components, 2)
                WriteStringList(w, "removed_scripts: string[]", n.removed_scripts, 2)
                WriteOverrides(w, n.overrides, 2)
                write_chars(w, '\t', 1)
                w |> write("}\n")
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
                w |> write("target: i32 = {r.target}\n")
                WriteEntry(w, g_io_relations[r.rel].name, wres.text, 2)
                w |> write("\n")
                write_chars(w, '\t', 1)
                w |> write("}\n")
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

//! Removal overrides travel as type names; the registry that maps a name to its type hash
//! lives here, so spawn asks these callbacks instead of duplicating the map.
[init]
def ecs_io_remove_support() {
    Ecs::RegisterTemplateRemoveSupport(
        @(eid : EntityId; name : string) : void {
            if (key_exists(g_io_component_names, name)) {
                Ecs::EcsRemoveHash(eid, g_io_component_names[name])
            }
        },
        @(eid : EntityId; name : string) : void {
            if (key_exists(g_io_script_names, name)) {
                Ecs::DetachScriptByHash(eid, g_io_script_names[name])
            }
        })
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

def private CfgU64(var obj : table<string; ConfigFormat::StructField?>; name : string;
                   defaultValue : uint64) : uint64 {
    if (!key_exists(obj, name)) return defaultValue
    var cf = obj[name]
    if (cf == null) return defaultValue
    assume v = cf.value
    if (v is _uint64) return v as _uint64
    if (v is _uint) return uint64(v as _uint)
    if (v is _int64) return uint64(v as _int64)
    if (v is _int) return uint64(v as _int)
    Fail("field '{name}' is not an unsigned integer")
    return defaultValue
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

def private ParseStringArray(var cf : ConfigFormat::StructField?; var out : array<string>) : bool {
    if (cf == null || !(cf.value is _array)) return false
    var arr & = unsafe(cf.value as _array)
    for (e in arr) {
        if (e == null || !(e.value is _string)) return false
        out |> push(e.value as _string)
    }
    return true
}

def private ParseIntArray(var cf : ConfigFormat::StructField?; var out : array<int>) : bool {
    if (cf == null || !(cf.value is _array)) return false
    var arr & = unsafe(cf.value as _array)
    for (e in arr) {
        if (e == null || !(e.value is _int)) return false
        out |> push(e.value as _int)
    }
    return true
}

def private AddDependency(var deps : EcsTemplateDeps; kind : ContentDependencyKind; id : uint64) {
    if (id == 0ul) {
        return
    }
    if (kind == ContentDependencyKind.Mesh) {
        if (!deps.meshes.contains(id)) {
            deps.meshes |> push(id)
        }
    } elif (kind == ContentDependencyKind.Material) {
        if (!deps.materials.contains(id)) {
            deps.materials |> push(id)
        }
    } elif (kind == ContentDependencyKind.Heightmap) {
        if (!deps.heightmaps.contains(id)) {
            deps.heightmaps |> push(id)
        }
    } elif (kind == ContentDependencyKind.Clip) {
        if (!deps.clips.contains(id)) {
            deps.clips |> push(id)
        }
    }
}

def private ApplyComponentDeps(var cfg : ConfigFormat::StructField?; fields : array<ComponentDepsField>;
                               var deps : EcsTemplateDeps) {
    if (cfg == null || !(cfg.value is _object)) {
        return
    }
    var values & = unsafe(cfg.value as _object)
    for (field in fields) {
        AddDependency(deps, field.kind, CfgU64(values, field.field, 0ul))
    }
}

def private ParseValues(var cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate; idx : int;
                        scripts : bool; var deps : EcsTemplateDeps) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("a node value list is not an array")
        return false
    }
    var arr & = unsafe(cf.value as _array)
    var inscope seen : table<string; bool>
    for (i in range(length(arr))) {
        // An entry is a field whose name is the type: `Name = { ... }`. The registered reader
        // knows the struct type, so the value does not repeat it.
        var e = arr[i]
        if (e == null || empty(e.name)) {
            Fail("a component/script entry has no type")
            return false
        }
        if (!(e.value is _object)) {
            Fail("entry '{e.name}' is not an object")
            return false
        }
        let typeName = e.name
        if (key_exists(seen, typeName)) {
            Fail("duplicate entry '{typeName}'")
            return false
        }
        seen[clone_string(typeName)] = true
        if (scripts) {
            if (!key_exists(g_io_script_names, typeName)) {
                Fail("unknown script '{typeName}'")
                return false
            }
            g_io_scripts[g_io_script_names[typeName]].read(e, t, idx)
        } else {
            if (!key_exists(g_io_component_names, typeName)) {
                Fail("unknown component '{typeName}'")
                return false
            }
            let hash = g_io_component_names[typeName]
            g_io_components[hash].read(e, t, idx)
            if (key_exists(g_io_deps, hash)) {
                ApplyComponentDeps(e, g_io_deps[hash], deps)
            }
        }
    }
    return true
}

def private ParseRemovedLists(var obj : table<string; ConfigFormat::StructField?>;
                              var t : Ecs::EcsTemplate; idx : int) : bool {
    if (key_exists(obj, "removed_components")) {
        var cf = obj["removed_components"]
        var names : array<string>
        if (!ParseStringArray(cf, names)) {
            Fail("'removed_components' is not a string array")
            return false
        }
        for (name in names) {
            unsafe {
                (*t.nodes[idx]).removed_components |> push(name)
            }
        }
    }
    if (key_exists(obj, "removed_scripts")) {
        var cf = obj["removed_scripts"]
        var names : array<string>
        if (!ParseStringArray(cf, names)) {
            Fail("'removed_scripts' is not a string array")
            return false
        }
        for (name in names) {
            unsafe {
                (*t.nodes[idx]).removed_scripts |> push(name)
            }
        }
    }
    return true
}

def private ParseOverrides(var cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate;
                           owner : int; var deps : EcsTemplateDeps) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("'overrides' is not an array")
        return false
    }
    var arr & = unsafe(cf.value as _array)
    for (oi in range(length(arr))) {
        var entry = arr[oi]
        if (entry == null || !(entry.value is _object)) {
            Fail("an override is not an object")
            return false
        }
        var obj & = unsafe(entry.value as _object)
        if (!key_exists(obj, "path")) {
            Fail("an override has no 'path'")
            return false
        }
        var pathField = obj["path"]
        var path : array<int>
        if (!ParseIntArray(pathField, path)) {
            Fail("an override path is not an int array")
            return false
        }
        if (empty(path)) {
            Fail("an override path is empty")
            return false
        }
        for (part in path) {
            if (part < 0) {
                Fail("an override path has a negative index")
                return false
            }
        }
        var scratch <- Ecs::EcsTemplate()
        let idx = Ecs::AddTemplateNode(scratch)
        unsafe {
            (*scratch.nodes[idx]).path <- clone(path)
        }
        if (key_exists(obj, "components")) {
            var comps = obj["components"]
            if (!ParseValues(comps, scratch, idx, false, deps)) return false
        }
        if (key_exists(obj, "scripts")) {
            var scripts = obj["scripts"]
            if (!ParseValues(scripts, scratch, idx, true, deps)) return false
        }
        if (!ParseRemovedLists(obj, scratch, idx)) {
            return false
        }
        var ownerNode & = unsafe(*(t.nodes[owner]))
        ownerNode.overrides |> push(scratch.nodes[idx])
    }
    return true
}

def private ParseNodes(var cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate;
                       var deps : EcsTemplateDeps) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("'nodes' is not an array")
        return false
    }
    var arr & = unsafe(cf.value as _array)
    for (ni in range(length(arr))) {
        var n = arr[ni]
        if (n == null || !(n.value is _object)) {
            Fail("a node is not an object")
            return false
        }
        var nodeObj & = unsafe(n.value as _object)
        let idx = Ecs::AddTemplateNode(t, CfgInt(nodeObj, "parent", -1))
        let prefab = CfgU64(nodeObj, "prefab", 0ul)
        if (prefab != 0ul) {
            unsafe {
                (*t.nodes[idx]).prefab = prefab
            }
            if (!deps.prefabs.contains(prefab)) {
                deps.prefabs |> push(prefab)
            }
        }
        if (key_exists(nodeObj, "components")) {
            var comps = nodeObj["components"]
            if (!ParseValues(comps, t, idx, false, deps)) return false
        }
        if (key_exists(nodeObj, "scripts")) {
            var scripts = nodeObj["scripts"]
            if (!ParseValues(scripts, t, idx, true, deps)) return false
        }
        if (!ParseRemovedLists(nodeObj, t, idx)) return false
        if (key_exists(nodeObj, "overrides")) {
            if (prefab == 0ul) {
                Fail("node {ni} has overrides but no 'prefab'")
                return false
            }
            var overrides = nodeObj["overrides"]
            if (!ParseOverrides(overrides, t, idx, deps)) return false
        }
    }
    return true
}

def private ParseRelations(var cf : ConfigFormat::StructField?; var t : Ecs::EcsTemplate) : bool {
    if (cf == null || !(cf.value is _array)) {
        Fail("'relations' is not an array")
        return false
    }
    var arr & = unsafe(cf.value as _array)
    for (ri in range(length(arr))) {
        var r = arr[ri]
        if (r == null || !(r.value is _object)) {
            Fail("a relation is not an object")
            return false
        }
        var relObj & = unsafe(r.value as _object)
        let source = CfgInt(relObj, "source", 0)
        if (!key_exists(relObj, "target")) {
            Fail("relation has no 'target'")
            return false
        }
        let target = CfgInt(relObj, "target", 0)
        // The value field is the relationship: its name is the type, the same rule the
        // component and script lists use. `source`/`target` are the only reserved names.
        var relName = ""
        var valueFields = 0
        for (key in keys(relObj)) {
            if (key == "source" || key == "target") {
                continue
            }
            valueFields++
            if (valueFields > 1) {
                Fail("relation has more than one value field ('{relName}', '{key}')")
                return false
            }
            relName = key
        }
        if (valueFields == 0) {
            Fail("relation has no value field")
            return false
        }
        var relField = relObj[relName]
        let rel = Ecs::FindRelationship(relName)
        if (rel == 0ul) {
            Fail("unknown relationship '{relName}'")
            return false
        }
        if (rel == Ecs::ChildOfRel()) {
            Fail("ChildOf is stored as 'parent', not in 'relations'")
            return false
        }
        if (!key_exists(g_io_relations, rel)) {
            Fail("relationship '{relName}' has no text reader")
            return false
        }
        g_io_relations[rel].read(relField, t, source, target)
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
    defer() {
        if (root != null) {
            unsafe {
                delete root
            }
        }
    }
    if (root == null) {
        Fail(empty(error) ? "the document is not config format" : error)
        return <- t
    }
    if (!(root.value is _object)) {
        Fail("template root is not an object")
        return <- t
    }
    var rootObj & = unsafe(root.value as _object)
    let version = CfgInt(rootObj, "version", 0)
    if (version != TEMPLATE_VERSION) {
        // The head of the document is part of the message: "version 0" alone cannot tell an
        // empty file from a wrong one, and both reach this check.
        let head = replace(slice(text, 0, min(32, length(text))), "\n", " ")
        let what = "unsupported template version {version}, expected {TEMPLATE_VERSION}"
        Fail("{what} ({length(text)} bytes, starts with '{head}')")
        return <- t
    }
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
