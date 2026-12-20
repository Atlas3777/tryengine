options gen2
options relaxed_assign = false

module BundleWindow shared public

//! Bundles window: the only writer of `game/bundles/*.bundle`.
//!
//! A bundle is build input, not content: it has no uid, it is addressed by its name, and the
//! build turns it into `<name>.pak`. The build parses the same file, so this module and
//! `editor/src/BuildSystem.cpp` are two readers of one format. The panel keeps the reader and
//! the writer it needs; the build keeps the validator (dependencies, hoisting, nested
//! prefabs). The format version is 1 on both sides: changing it means changing both.
//!
//! Rows are the drop target. An asset dropped from the Asset Browser becomes an entry with
//! the path as written by the tree (`game/assets/...`) and a key derived from that path
//! relative to its storage root (`ui/logo.png`), so the name in `Catalog::Texture` is what
//! the bundle says it is. Scenes and prefabs go to `documents`, everything else to `assets`;
//! the kind still comes from the extension, which is the one place it is defined.

require tryengine/content/ConfigFormat
require tryengine/content/ConfigFormatBoost
require tryengine/core/Profiling

require TryEditor
require tryeditor/panels/build/BuildManager
require tryeditor/core/EditorWidgets

require daslib/apply
require strings
require daslib/strings_boost

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_scope_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_v2
require tryeditor/core/EditorWindows

struct public BundleEntry {
    key  : string
    path : string
}

//! One `.bundle` file in memory. `file` is the file stem; it is not part of the document, it
//! only keeps the panel writing back to the file it read (the build requires the two to match,
//! because the file stem is the pak name).
struct public BundleDocument {
    file      : string
    version   : uint
    name      : string
    requires  : array<string>
    documents : array<BundleEntry>
    assets    : array<BundleEntry>
}

let private kErrorColor = float4(0.98f, 0.45f, 0.35f, 1.0f)

var private g_bundles : array<BundleDocument>
var private g_loaded : bool = false
var private g_selected : int = -1
var private g_dirty : bool = false
var private g_status : string = ""
var private g_issues : array<string>

// Widget state for repeated rows: one state per call site key, not per frame.
var private g_bundle_rows : table<string; ClickState>
var private g_require_rows : table<string; ClickState>
var private g_remove_rows : table<string; ClickState>
var private g_same_line_rows : table<string; EmptyMarkerState>
var private g_key_text : table<string; InputTextState>
var private g_path_text : table<string; NarrativeState>
var private g_issue_text : table<int; NarrativeState>
var private g_new_bundle_name <- InputTextState()

//! Kind from the source extension — the same rule the build uses.
def public BundleKindOfPath(path : string) : string {
    if (ends_with(path, ".scene")) {
        return "scene"
    }
    if (ends_with(path, ".prefab")) {
        return "prefab"
    }
    if (ends_with(path, ".png") || ends_with(path, ".jpg") || ends_with(path, ".jpeg")) {
        return "texture"
    }
    if (ends_with(path, ".ttf")) {
        return "font"
    }
    if (ends_with(path, ".mat")) {
        return "material"
    }
    if (ends_with(path, ".mesh")) {
        return "mesh"
    }
    if (ends_with(path, ".slang")) {
        return "shader"
    }
    return ""
}

def private StripRoot(path : string; root : string) : string {
    if (!starts_with(path, root)) {
        return ""
    }
    return slice(path, length(root))
}

//! Default key of a dropped asset: the path from its storage root, extension included, so a
//! key is a path and `bundle::key` stays readable. A path outside the roots is used as is.
def public BundleDefaultKey(path : string) : string {
    // A root is `<layer>/<domain>/`; the key is the path inside the domain, so the name an
    // editor asset tree shows is the name a bundle declares.
    if (starts_with(path, "engine_content/assets/")) {
        return StripRoot(path, "engine_content/assets/")
    }
    if (starts_with(path, "engine_content/shaders/")) {
        return StripRoot(path, "engine_content/shaders/")
    }
    if (starts_with(path, "game/assets/")) {
        return StripRoot(path, "game/assets/")
    }
    if (starts_with(path, "game/shaders/")) {
        return StripRoot(path, "game/shaders/")
    }
    if (starts_with(path, "game/content/")) {
        return StripRoot(path, "game/content/")
    }
    if (starts_with(path, "game/data/")) {
        return StripRoot(path, "game/data/")
    }
    return path
}

//! Reads one bundle document and moves it out: the result is a fresh document, never written
//! into a live one. `error` is empty on success and names the first problem otherwise — the
//! returned document is then empty and must not be used.
//!
//! Unknown fields are ignored, missing ones keep the defaults; the values a build would reject
//! (no name, entries without key or path) are rejected here too, so the panel never shows a
//! document that cannot be packed.
def public ParseBundleDocument(text : string; var error : string&) : BundleDocument {
    error = ""
    if (empty(text)) {
        error = "the document is empty"
        return <- default<BundleDocument>
    }

    var root <- read_config(text, error)
    if (!empty(error)) {
        return <- default<BundleDocument>
    }
    if (root == null || !(root.value is _object)) {
        error = "the root of a bundle is not an object"
        return <- default<BundleDocument>
    }

    // `from_CF` skips a field whose value has the wrong shape, so the arrays are checked here:
    // a stray `assets: string = ...` would otherwise empty the list on the next save.
    for (name in ["requires", "documents", "assets"]) {
        let field = root?[name]
        if (field != null && !(field.value is _array)) {
            error = "'{name}' must be an array"
            return <- default<BundleDocument>
        }
    }

    var parsed <- from_CF(root, default<BundleDocument>)
    if (parsed.version != 1u) {
        error = "unsupported version {parsed.version:d} (expected 1)"
        return <- default<BundleDocument>
    }
    if (empty(parsed.name)) {
        error = "a bundle needs a non-empty 'name'"
        return <- default<BundleDocument>
    }
    for (entry in parsed.documents) {
        if (empty(entry.key) || empty(entry.path)) {
            error = "every 'documents' entry needs 'key' and 'path'"
            return <- default<BundleDocument>
        }
    }
    for (entry in parsed.assets) {
        if (empty(entry.key) || empty(entry.path)) {
            error = "every 'assets' entry needs 'key' and 'path'"
            return <- default<BundleDocument>
        }
    }
    return <- parsed
}

def private WriteEntries(var writer : StringBuilderWriter; field : string; type_name : string;
                         entries : array<BundleEntry>) {
    if (empty(entries)) {
        return
    }
    write(writer, "{field}: {type_name}[] = [\n")
    for (entry in entries) {
        write(writer, "\t\{\n")
        write(writer, "\t\tkey: string = \"{entry.key}\"\n")
        write(writer, "\t\tpath: string = \"{entry.path}\"\n")
        write(writer, "\t}\n")
    }
    write(writer, "]\n")
}

//! Serializes a document in the layout the repository keeps by hand: one entry per block,
//! tabs, keys before paths.
def public WriteBundleDocument(doc : BundleDocument) : string {
    return build_string() $(var writer) {
        write(writer, "version: u32 = 1\n")
        write(writer, "name: string = \"{doc.name}\"\n")
        if (!empty(doc.requires)) {
            write(writer, "requires: string[] = [\n")
            for (required in doc.requires) {
                write(writer, "\t\"{required}\"\n")
            }
            write(writer, "]\n")
        }
        WriteEntries(writer, "documents", "DocumentRef", doc.documents)
        WriteEntries(writer, "assets", "AssetRef", doc.assets)
    }
}

//! What the build would reject anyway, checked before the file is written. Empty means ok.
def public BundleProblem(doc : BundleDocument) : string {
    if (empty(doc.name)) {
        return "a bundle needs a name"
    }
    if (doc.name != doc.file) {
        return "name '{doc.name}' does not match the file '{doc.file}.bundle'"
    }
    var keys : table<string; bool>
    for (entry in doc.documents) {
        if (empty(entry.key) || empty(entry.path)) {
            return "a document entry has an empty key or path"
        }
        if (contains(entry.key, "\"") || contains(entry.path, "\"")) {
            return "quotes are not allowed in 'key' or 'path'"
        }
        if (key_exists(keys, entry.key)) {
            return "key '{entry.key}' is declared twice"
        }
        keys[entry.key] = true
    }
    for (entry in doc.assets) {
        if (empty(entry.key) || empty(entry.path)) {
            return "an asset entry has an empty key or path"
        }
        if (contains(entry.key, "\"") || contains(entry.path, "\"")) {
            return "quotes are not allowed in 'key' or 'path'"
        }
        if (key_exists(keys, entry.key)) {
            return "key '{entry.key}' is declared twice"
        }
        keys[entry.key] = true
    }
    return ""
}

def private ClearRowStates() {
    clear(g_bundle_rows)
    clear(g_require_rows)
    clear(g_remove_rows)
    clear(g_same_line_rows)
    clear(g_key_text)
    clear(g_path_text)
    clear(g_issue_text)
}

def private LoadAll() {
    g_loaded = true
    g_selected = -1
    g_dirty = false
    g_status = ""
    clear(g_bundles)
    clear(g_issues)
    ClearRowStates()

    let conflicts = bundle_uid_conflicts()
    if (!empty(conflicts)) {
        for (line in split(conflicts, "\n")) {
            if (!empty(line)) {
                push(g_issues, "uid sidecar next to a bundle: {line}")
            }
        }
    }

    let listing = list_bundles()
    if (empty(listing)) {
        g_status = "no *.bundle under game/bundles"
        return
    }
    for (name in split(listing, "\n")) {
        if (empty(name)) {
            continue
        }
        let text = read_bundle_text(name)
        if (empty(text)) {
            push(g_issues, "'game/bundles/{name}.bundle' is unreadable")
            continue
        }
        var error = ""
        var doc <- ParseBundleDocument(text, error)
        if (!empty(error)) {
            push(g_issues, "'{name}.bundle': {error}")
            continue
        }
        doc.file = name
        if (doc.name != name) {
            push(g_issues, "'{name}.bundle' declares name '{doc.name}'; the file stem is the bundle name")
        }
        emplace(g_bundles, doc)
    }
    if (!empty(g_bundles)) {
        g_selected = 0
    }
    if (!empty(g_issues)) {
        g_status = "{length(g_issues)} problem(s) in game/bundles"
    }
}

def private SaveAll() {
    for (doc in g_bundles) {
        let problem = BundleProblem(doc)
        if (!empty(problem)) {
            g_status = "'{doc.file}.bundle': {problem}"
            return
        }
    }
    var saved = 0
    for (doc in g_bundles) {
        if (!write_bundle_text(doc.file, WriteBundleDocument(doc))) {
            g_status = "cannot write 'game/bundles/{doc.file}.bundle'"
            return
        }
        saved++
    }
    g_dirty = false
    g_status = "saved {saved} bundle(s); Play reloads them on start"
}

def private CreateBundle(name : string) {
    let doc <- BundleDocument(file = name, version = 1u, name = name)

    if (!empty(read_bundle_text(name))) {
        g_status = "'game/bundles/{name}.bundle' already exists"
        return
    }
    let problem = BundleProblem(doc)
    if (!empty(problem)) {
        g_status = problem
        return
    }
    // The file is written at once: a bundle is build input, not a draft only this panel knows
    // about. A bad name is rejected by the same C++ rule that guards the write.
    if (!write_bundle_text(name, WriteBundleDocument(doc))) {
        g_status = "cannot create '{name}': use letters, digits, '_' and '-'"
        return
    }
    LoadAll()
    SelectBundle(name)
    g_status = "created 'game/bundles/{name}.bundle'"
}

def private BuildBundles() {
    if (g_dirty) {
        g_status = "save the bundles before building"
        return
    }
    let dir = CurrentBuildDir()
    if (empty(dir)) {
        g_status = "choose a build folder in BuildSettings first"
        return
    }
    CreateBuild(dir)
    g_status = "bundles -> {dir}/bundles (result in Log)"
}

def private HasRequire(index : int; name : string) : bool {
    for (required in g_bundles[index].requires) {
        if (required == name) {
            return true
        }
    }
    return false
}

//! Selects a bundle by its file stem. A click on the list does the same; `CreateBundle` uses it
//! after writing the file, and the suite uses it to draw a bundle other than the first one.
def public SelectBundle(file : string) : bool {
    for (i in range(length(g_bundles))) {
        if (g_bundles[i].file == file) {
            g_selected = i
            return true
        }
    }
    return false
}

def private IsLoadedBundle(name : string) : bool {
    for (doc in g_bundles) {
        if (doc.name == name) {
            return true
        }
    }
    return false
}

def private ToggleRequire(index : int; name : string) {
    var found = -1
    for (i in range(length(g_bundles[index].requires))) {
        if (g_bundles[index].requires[i] == name) {
            found = i
        }
    }
    if (found >= 0) {
        erase(g_bundles[index].requires, found)
    } else {
        push(g_bundles[index].requires, name)
    }
    g_dirty = true
}

def private PathAlreadyListed(index : int; path : string) : bool {
    for (entry in g_bundles[index].documents) {
        if (entry.path == path) {
            return true
        }
    }
    for (entry in g_bundles[index].assets) {
        if (entry.path == path) {
            return true
        }
    }
    return false
}

//! Adds an entry for an asset path: the drop zone calls this, and the suite calls it to build
//! rows without a mouse. An unsupported extension or a path already in the bundle is refused
//! with a status line, not appended twice.
def public AddDroppedAsset(path : string) {
    if (g_selected < 0 || g_selected >= length(g_bundles)) {
        g_status = "select a bundle before dropping an asset"
        return
    }
    // A glTF source is not a bundle entry: the build takes the meshes a prefab needs out of the
    // model's artifacts. Drop the prefab instead.
    if (ends_with(path, ".glb") || ends_with(path, ".gltf")) {
        g_status = "'{path}' is a model: save a prefab from it and add the prefab"
        return
    }
    let kind = BundleKindOfPath(path)
    if (empty(kind)) {
        g_status = "'{path}' is not a scene, prefab, texture, font, material, mesh or shader"
        return
    }
    if (PathAlreadyListed(g_selected, path)) {
        g_status = "'{path}' is already in this bundle"
        return
    }

    var entry = BundleEntry(key = BundleDefaultKey(path), path = path)
    if (kind == "scene" || kind == "prefab") {
        push(g_bundles[g_selected].documents, entry)
    } else {
        push(g_bundles[g_selected].assets, entry)
    }
    g_dirty = true
    g_status = "added '{entry.key}' ({kind})"
}

def private RemoveEntry(index : int; documents : bool; at : int) {
    if (documents) {
        erase(g_bundles[index].documents, at)
    } else {
        erase(g_bundles[index].assets, at)
    }
    g_dirty = true
}

//! Draws one entry row; true means the row's remove button was clicked, and the caller
//! removes it after the loop (erasing inside a `range` loop would invalidate the index).
def private DrawKeyRow(index : int; documents : bool; at : int) : bool {
    let entry_key = "{g_bundles[index].file}|{documents ? "d" : "a"}|{at}"
    let current_key = documents ? g_bundles[index].documents[at].key : g_bundles[index].assets[at].key
    let current_path = documents ? g_bundles[index].documents[at].path : g_bundles[index].assets[at].path

    with_item_width(-70.0f) {
        if (!key_exists(g_key_text, entry_key) || g_key_text[entry_key].value != current_key) {
            EditorWidgets::InitInputText(g_key_text[entry_key], current_key)
        }
        if (input_text(g_key_text[entry_key], (text = "##bundle_key_{entry_key}",
                                               flags = ImGuiInputTextFlags.None))) {
            if (documents) {
                g_bundles[index].documents[at].key = g_key_text[entry_key].value
            } else {
                g_bundles[index].assets[at].key = g_key_text[entry_key].value
            }
            g_dirty = true
        }
    }
    // A widget call site runs once per frame, so a row's `same_line` needs its own state.
    same_line(g_same_line_rows[entry_key])
    var remove_clicked = false
    with_id("bundle_remove_{entry_key}") {
        if (button(g_remove_rows[entry_key], (text = "x"))) {
            remove_clicked = true
        }
    }
    text(g_path_text[entry_key], (text = "    {current_path}"))
    return remove_clicked
}

def private DrawRequires(index : int) {
    text("requires: loaded before this bundle")
    for (i in range(length(g_bundles))) {
        if (i == index || empty(g_bundles[i].name)) {
            continue
        }
        let name = g_bundles[i].name
        let row_key = "{g_bundles[index].file}|req|{i}"
        let checked = HasRequire(index, name)
        let marker = checked ? "[x] " : "[ ] "
        if (selectable_label(g_require_rows[row_key], "{marker}{name}", checked)) {
            ToggleRequire(index, name)
        }
    }
    // A name no file declares would fail the build; it is shown so it can be removed here. The
    // removal waits for the loop: erasing shifts the indices the loop still walks.
    var missing = ""
    for (at in range(length(g_bundles[index].requires))) {
        let name = g_bundles[index].requires[at]
        if (IsLoadedBundle(name)) {
            continue
        }
        let row_key = "{g_bundles[index].file}|missing|{at}"
        if (selectable_label(g_require_rows[row_key], "[x] missing: {name}", true)) {
            missing = name
        }
    }
    if (!empty(missing)) {
        ToggleRequire(index, missing)
    }
}

def private DrawDropZone() {
    // The whole bordered box is the drop target: the invisible button fills what the hint does
    // not use, so an asset can be dropped anywhere inside it.
    child(BUNDLE_DROP_CHILD, (text = "BundleDropZone", size = float2(0.0f, 92.0f),
                              child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
        text(BUNDLE_DROP_HINT, (text = "Drop an asset from the Asset Browser"))
        invisible_button(BUNDLE_DROP_SPACE, "##bundle_drop", GetContentRegionAvail())
        drag_drop_target(BUNDLE_DROP_TARGET) {
            let payload = AcceptDragDropPayload("Asset", ImGuiDragDropFlags.None)
            if (payload != null) {
                var dropped : AssetItem
                unsafe {
                    dropped = (reinterpret<AssetItem? const>(payload.Data))[0]
                }
                AddDroppedAsset(dropped.path)
            }
        }
    }
}

def private DrawBundleDetails() {
    let index = g_selected
    if (index < 0 || index >= length(g_bundles)) {
        text("Select a bundle on the left, or create one below.")
        return
    }

    text("{g_bundles[index].file}.bundle")
    if (g_bundles[index].name != g_bundles[index].file) {
        text_colored(NAME_MISMATCH, kErrorColor, "name '{g_bundles[index].name}' does not match the file name")
    }
    DrawRequires(index)

    separator()
    text("documents: {length(g_bundles[index].documents)}")
    var remove_document = -1
    for (at in range(length(g_bundles[index].documents))) {
        if (DrawKeyRow(index, true, at)) {
            remove_document = at
        }
    }

    separator()
    text("assets: {length(g_bundles[index].assets)}")
    var remove_asset = -1
    for (at in range(length(g_bundles[index].assets))) {
        if (DrawKeyRow(index, false, at)) {
            remove_asset = at
        }
    }

    // Rows are gone from the model, not from the arrays the loops above walk.
    if (remove_document >= 0) {
        RemoveEntry(index, true, remove_document)
    }
    if (remove_asset >= 0) {
        RemoveEntry(index, false, remove_asset)
    }

    separator()
    DrawDropZone()
}

def private DrawBundleList() {
    for (i in range(length(g_bundles))) {
        let name = g_bundles[i].file
        let row_text = "{name}  ({length(g_bundles[i].documents)} doc, {length(g_bundles[i].assets)} asset)"
        if (selectable_label(g_bundle_rows[name], row_text, g_selected == i)) {
            g_selected = i
        }
    }
    separator()
    input_text(g_new_bundle_name, (text = "New bundle name"))
    same_line()
    if (button(NEW_BUNDLE_CREATE, (text = "Create"))) {
        CreateBundle(g_new_bundle_name.value)
    }
}

def private DrawIssues() {
    for (i in range(length(g_issues))) {
        text_colored(g_issue_text[i], kErrorColor, g_issues[i])
    }
}

def private DrawToolbar() {
    if (button(BUNDLES_RELOAD, (text = "Reload"))) {
        LoadAll()
    }
    same_line()
    if (button(BUNDLES_SAVE, (text = g_dirty ? "Save*" : "Save"))) {
        SaveAll()
    }
    same_line()
    if (button(BUNDLES_BUILD, (text = "Build"))) {
        BuildBundles()
    }
    if (!empty(g_status)) {
        text(BUNDLES_STATUS, (text = g_status))
    }
}

[profile]
def public DrawBundleWindow() {
    if (!g_loaded) {
        LoadAll()
    }
    EditorWindows::BeforeWindow(BUNDLES_WINDOW, "Bundles")
    window(BUNDLES_WINDOW, (text = "Bundles", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Bundles")
        DrawToolbar()
        DrawIssues()
        separator()
        columns_open(2, "bundle_columns", true)
        child(BUNDLES_LIST_CHILD, (text = "BundlesList", size = float2(0.0f, 0.0f),
                                   child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
            DrawBundleList()
        }
        next_col()
        child(BUNDLES_DETAILS_CHILD, (text = "BundleDetails", size = float2(0.0f, 0.0f),
                                      child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
            DrawBundleDetails()
        }
        columns_close()
    }
}
