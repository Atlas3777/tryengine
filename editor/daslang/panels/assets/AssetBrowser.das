options gen2
options relaxed_assign = false
// Raw popup ids: the context menu is one popup for the whole browser, so its target is stored
// in module state instead of being baked into the ImGui ID stack of the clicked row.
options _allow_imgui_legacy = true

module AssetBrowser shared public

require tryengine/core/Profiling
require TryEditor
require tryResources

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require imgui/imgui_scope_builtin
require imgui/imgui_table_builtin
require imgui/imgui_style_builtin
require tryeditor/core/FileSystemUtils
require strings
require daslib/strings_boost
require math
require tryeditor/core/AssetAuthoring
require tryeditor/core/EditorWindows

// Настройки темы Asset Browser
let AB_WINDOW_PADDING = float2(4.0f, 4.0f)
let AB_FRAME_PADDING = float2(4.0f, 2.0f)
let AB_ITEM_SPACING = float2(4.0f, 2.0f)
let AB_INDENT = 10.0f
let AB_ROW_HEIGHT = 18.0f

// Универсальная стилизация кнопок домена/панели.
def AssetStyle(selected : bool; is_dir : bool; blk : block) {
    let bg = selected ? ImVec4(0.20f, 0.48f, 0.32f, 1.0f) : (is_dir ? ImVec4(0.18f, 0.32f, 0.52f, 1.0f) : ImVec4(0.22f, 0.24f, 0.28f, 1.0f))
    let hover = selected ? ImVec4(0.28f, 0.58f, 0.40f, 1.0f) : (is_dir ? ImVec4(0.28f, 0.50f, 0.78f, 1.0f) : ImVec4(0.30f, 0.34f, 0.38f, 1.0f))
    let align = float2(0.0f, 0.5f)

    with_style(
        (ImGuiCol.Button, bg),
        (ImGuiCol.ButtonHovered, hover),
        (ImGuiCol.Text, ImVec4(0.95f, 0.95f, 1.0f, 1.0f)),
        (ImGuiStyleVar.ButtonTextAlign, align),
        (ImGuiStyleVar.FrameRounding, is_dir ? 4.0f : 3.0f)
    ) {
        blk()
    }
}

// Состояние UI
var FOLDER_TREE_NODE : TreeNodeState
var W_SEARCH_FILTER : TextFilterState
var AB_CONTENT_EMPTY : ClickState
var AB_ASSET_ROW : ClickState
var AB_SEARCH_ROW : ClickState
var AB_SPLIT_TABLE : TableState

// Корень, который сейчас показан. Домен — это корень: game/assets, engine_content/assets,
// game/shaders и engine_content/shaders содержат ассеты (.meta + guid), game/content и
// game/data — авторитетные файлы. shader_modules — не домен: это исходники без guid.
var current_domain : StorageDomain = StorageDomain.Game
var current_folder_idx : int = 0
var selected_file_folder_idx : int = -1
var selected_file_idx : int = -1
// Каждый клик по файлу/папке увеличивает счётчик. Панели, которые реагируют на выбор
// (например Material), сравнивают serial: повторный клик по тому же файлу — тоже событие.
var private selection_serial : uint64 = 0ul

var private g_domains : array<StorageDomain>

// Create-asset dialog. One modal serves every kind, which keeps the file written and the tree
// node inserted in one action.
var private g_create_popup = PopupState(open = false)
var private g_create_name <- InputTextState()
var private g_create_name_text = ""
var private g_create_kind_combo <- ComboState()
var private g_create_kind_names : array<string>
var private g_create_size_combo <- ComboState()
var private g_create_size_names : array<string>
var private g_create_status = ""
var private g_create_folder = ""
var private g_create_domain : StorageDomain = StorageDomain.Game
var private g_create_shader_names : array<string>
var private g_create_shader_guids : array<uint64>
var private g_create_shader_combo <- ComboState()
var private g_create_shader_kind_seen = -1

// Rename / new folder / delete dialogs.
var private g_rename_popup = PopupState(open = false)
var private g_rename_input <- InputTextState()
var private g_rename_text = ""
var private g_rename_status = ""
var private g_rename_path = ""
var private g_rename_name = ""
var private g_rename_ext = ""
var private g_rename_is_folder = false
var private g_rename_domain : StorageDomain = StorageDomain.Game

var private g_folder_popup = PopupState(open = false)
var private g_folder_input <- InputTextState()
var private g_folder_text = ""
var private g_folder_status = ""
var private g_folder_parent = ""
var private g_folder_domain : StorageDomain = StorageDomain.Game

var private g_delete_popup = PopupState(open = false)
var private g_delete_path = ""
var private g_delete_name = ""
var private g_delete_parent = ""
var private g_delete_domain : StorageDomain = StorageDomain.Game

// Clipboard for copy/cut/paste. Paths are repo-relative, like every asset path in the tree.
var private g_clip_path = ""
var private g_clip_name = ""
var private g_clip_domain : StorageDomain = StorageDomain.Game
var private g_clip_cut = false

// Right-click target. The menu itself is drawn once, after the tree walk, so an action that
// rebuilds the tree can never invalidate the iteration that is drawing it.
enum private AssetContextKind {
    None
    Folder
    File
    Background
}

var private g_ctx_kind : AssetContextKind = AssetContextKind.None
var private g_ctx_domain : StorageDomain = StorageDomain.Game
var private g_ctx_folder_idx : int = -1
var private g_ctx_file_idx : int = -1
var private g_ctx_path = ""
var private g_ctx_name = ""
var private g_ctx_is_folder = false
var private g_ctx_is_root = false
var private g_ctx_target_folder = ""
var private g_ctx_target_domain : StorageDomain = StorageDomain.Game
var private g_ctx_parent_path = ""
var private g_ctx_action = ""

// Drag&drop into folders. The drop copies the payload path into module state and the move
// runs after the tree walk, like a context-menu action: moving a file rebuilds the trees and
// must not invalidate the folders array the walk is reading.
var private g_drop_targets : table<string; DragDropTargetState>
var private g_drop_pending = false
var private g_drop_source_path = ""
var private g_drop_target_folder = ""
var private g_drop_domain : StorageDomain = StorageDomain.Game

let private AB_CONTEXT_MENU : string = "asset_browser_context"

[init]
def private InitAssetBrowser() {
    g_domains |> push(StorageDomain.Game)
    g_domains |> push(StorageDomain.Engine)
    g_domains |> push(StorageDomain.Content)
    g_domains |> push(StorageDomain.Data)
    g_domains |> push(StorageDomain.GameShaders)
    g_domains |> push(StorageDomain.EngineShaders)
    g_domains |> push(StorageDomain.Editor)

    g_create_kind_names |> push("Scene")
    g_create_kind_names |> push("Prefab")
    g_create_kind_names |> push("Heightmap")
    g_create_kind_names |> push("Material")
    g_create_kind_names |> push("Shader")
    g_create_size_names |> push("256 x 256")
    g_create_size_names |> push("512 x 512")
    g_create_size_names |> push("1024 x 1024")
    g_create_size_names |> push("2048 x 2048")
    g_create_size_combo.value = 2
}

def private DomainTitle(domain : StorageDomain) : string {
    if (domain == StorageDomain.Engine) {
        return "Engine"
    } elif (domain == StorageDomain.Game) {
        return "Game"
    } elif (domain == StorageDomain.Content) {
        return "Content"
    } elif (domain == StorageDomain.Data) {
        return "Data"
    } elif (domain == StorageDomain.EngineShaders) {
        return "Engine Shaders"
    } elif (domain == StorageDomain.GameShaders) {
        return "Game Shaders"
    }
    return "Editor"
}

def private PathParent(path : string) : string {
    let slash = rfind(path, "/")
    if (slash < 0) {
        return ""
    }
    return slice(path, 0, slash)
}

def private PathBase(path : string) : string {
    let slash = rfind(path, "/")
    if (slash < 0) {
        return path
    }
    return slice(path, slash + 1, length(path))
}

def private InitInputTextValue(var state : InputTextState; value : string) {
    state.value = value
    let len = length(value)
    state.capacity = max(256, len + 1)
    resize(state.buffer, state.capacity)
    for (j in range(len)) {
        state.buffer[j] = uint8(character_at(value, j))
    }
    state.buffer[len] = 0u8
}

def private CreateKindFromIndex(index : int) : AssetKind {
    if (index == 1) {
        return AssetKind.Prefab
    } elif (index == 2) {
        return AssetKind.Heightmap
    } elif (index == 3) {
        return AssetKind.Material
    } elif (index == 4) {
        return AssetKind.Shader
    }
    return AssetKind.Scene
}

def private CreateKindIndex(kind : AssetKind) : int {
    if (kind == AssetKind.Prefab) {
        return 1
    } elif (kind == AssetKind.Heightmap) {
        return 2
    } elif (kind == AssetKind.Material) {
        return 3
    } elif (kind == AssetKind.Shader) {
        return 4
    }
    return 0
}

def private CreateTargetFolder(kind : AssetKind) : string {
    let domain = AssetAuthoring::AssetKindDomain(kind)
    if (g_create_domain == domain) {
        return g_create_folder
    }
    if (kind == AssetKind.Shader && g_create_domain == StorageDomain.EngineShaders) {
        return g_create_folder
    }
    return AssetAuthoring::AssetKindRoot(kind)
}

def private CreateHeightmapSize(index : int) : uint {
    if (index <= 0) {
        return 256u
    } elif (index == 1) {
        return 512u
    } elif (index == 2) {
        return 1024u
    }
    return 2048u
}

def private AddShaderChoice(domain : StorageDomain; ref : AssetFileRef) {
    let file = TreeFile(domain, ref)
    let attributes = GetShaderRequiredAttributes(file.guid)
    if (attributes == 0xFFFFFFFEu) {
        // UI/debug pass shader: a material built on it would never draw a mesh.
        return
    }
    var choice_label = "{file.name} ({DescribeMeshAttributes(attributes)})"
    if (attributes == 0xFFFFFFFFu) {
        choice_label = "{file.name} (shader loading)"
    } elif (attributes == 0u) {
        choice_label = "{file.name} (position only)"
    }
    g_create_shader_names |> push(choice_label)
    g_create_shader_guids |> push(file.guid)
}

def private RebuildShaderChoices() {
    clear(g_create_shader_names)
    clear(g_create_shader_guids)
    let slang = asset_ext_key(".slang")
    ForEachFile(StorageDomain.GameShaders, slang) $(ref) {
        AddShaderChoice(StorageDomain.GameShaders, ref)
    }
    ForEachFile(StorageDomain.EngineShaders, slang) $(ref) {
        AddShaderChoice(StorageDomain.EngineShaders, ref)
    }
    g_create_shader_combo.value = clamp(g_create_shader_combo.value, 0, max(0, length(g_create_shader_guids) - 1))
}

def private OpenCreateAssetDialog(folder : string; domain : StorageDomain; kind : AssetKind) {
    g_create_folder = folder
    g_create_domain = domain
    g_create_kind_combo.value = CreateKindIndex(kind)
    g_create_name_text = ""
    InitInputTextValue(g_create_name, "")
    g_create_status = ""
    g_create_shader_kind_seen = -1
    open_popup(g_create_popup)
}

def private OpenCreateAssetDialogForContext(kind : AssetKind) {
    OpenCreateAssetDialog(g_ctx_target_folder, g_ctx_target_domain, kind)
}

def private CreateAssetFromDialog() {
    let kind = CreateKindFromIndex(g_create_kind_combo.value)
    let name = AssetAuthoring::CleanAssetName(g_create_name_text, kind)
    let problem = AssetAuthoring::AssetNameProblem(name)
    if (!empty(problem)) {
        g_create_status = problem
        return
    }

    let folder = CreateTargetFolder(kind)
    let path = AssetAuthoring::NewAssetPath(kind, folder, name)
    if (FileSystemUtils::PathExists(path)) {
        g_create_status = "file '{path}' already exists"
        return
    }

    var id = 0ul
    if (kind == AssetKind.Scene) {
        id = AssetAuthoring::CreateScene(path, name)
    } elif (kind == AssetKind.Prefab) {
        id = AssetAuthoring::CreatePrefab(path, name)
    } elif (kind == AssetKind.Heightmap) {
        let size = CreateHeightmapSize(g_create_size_combo.value)
        id = AssetAuthoring::CreateHeightmap(path, size, size)
    } elif (kind == AssetKind.Material) {
        if (length(g_create_shader_guids) == 0) {
            g_create_status = "no shader found: import a .slang shader first"
            return
        }
        g_create_shader_combo.value = clamp(g_create_shader_combo.value, 0, length(g_create_shader_guids) - 1)
        id = AssetAuthoring::CreateMaterial(path, name, g_create_shader_guids[g_create_shader_combo.value])
    } else {
        id = AssetAuthoring::CreateShader(path, name)
    }
    if (id == 0ul) {
        g_create_status = "creation failed: see the Log"
        return
    }

    close_current_popup(g_create_popup)
    // The creation already inserted the node; the rescan is only a fallback for an exotic
    // failure of the direct insert (for example a not-yet-built tree).
    if (!SelectAssetPath(path)) {
        RefreshAssetTrees()
        SelectAssetPath(path)
    }
}

def private DrawCreateAssetDialog() {
    popup_modal(g_create_popup, (text = "Create Asset", closable = true, flags = ImGuiWindowFlags.None)) {
        combo(g_create_kind_combo, (text = "Type", items = g_create_kind_names))
        let kind = CreateKindFromIndex(g_create_kind_combo.value)
        if (kind == AssetKind.Material && g_create_shader_kind_seen != g_create_kind_combo.value) {
            RebuildShaderChoices()
            g_create_shader_kind_seen = g_create_kind_combo.value
        }
        input_text(g_create_name, (text = "Name", flags = ImGuiInputTextFlags.None))
        g_create_name_text = g_create_name.value
        let name = AssetAuthoring::CleanAssetName(g_create_name_text, kind)
        let folder = CreateTargetFolder(kind)
        if (kind == AssetKind.Heightmap) {
            combo(g_create_size_combo, (text = "Resolution", items = g_create_size_names))
            text("file: {folder}/{name}.png")
            text("Created flat at mid-height; sculpt it with the Terrain tool.")
        } elif (kind == AssetKind.Material) {
            if (length(g_create_shader_names) == 0) {
                text("No mesh shader found under game/shaders or engine_content/shaders.")
            } else {
                combo(g_create_shader_combo, (text = "Shader", items = g_create_shader_names))
                text("file: {folder}/{name}{AssetAuthoring::AssetKindExtension(kind)}")
            }
        } else {
            text("file: {folder}/{name}{AssetAuthoring::AssetKindExtension(kind)}")
        }
        separator()
        let can_create = !empty(name) && (kind != AssetKind.Material || length(g_create_shader_guids) > 0)
        with_disabled(!can_create) {
            if (button(NEW_ASSET_OK, (text = "Create"))) {
                CreateAssetFromDialog()
            }
        }
        same_line()
        if (button(NEW_ASSET_CANCEL, (text = "Cancel"))) {
            close_current_popup(g_create_popup)
        }
        if (!empty(g_create_status)) {
            text("{g_create_status}")
        }
    }
}

// ---------------------------------------------------------------------
// Rename / new folder / delete dialogs
// ---------------------------------------------------------------------
def private OpenRenameDialog(path : string; name : string; is_folder : bool; domain : StorageDomain) {
    g_rename_path = path
    g_rename_domain = domain
    g_rename_is_folder = is_folder
    g_rename_name = name
    g_rename_ext = ""
    var base = name
    if (!is_folder) {
        let dot = rfind(name, ".")
        if (dot > 0) {
            base = slice(name, 0, dot)
            g_rename_ext = slice(name, dot, length(name))
        }
    }
    g_rename_text = base
    InitInputTextValue(g_rename_input, base)
    g_rename_status = ""
    open_popup(g_rename_popup)
}

def private RenameTargetFromDialog() {
    let base = trim(g_rename_text)
    let problem = AssetAuthoring::AssetNameProblem(base)
    if (!empty(problem)) {
        g_rename_status = problem
        return
    }
    let new_name = g_rename_is_folder ? base : "{base}{g_rename_ext}"
    let parent = PathParent(g_rename_path)
    let new_path = "{parent}/{new_name}"
    if (new_path == g_rename_path) {
        close_current_popup(g_rename_popup)
        return
    }
    if (FileSystemUtils::PathExists(new_path)) {
        g_rename_status = "a file or folder with this name already exists"
        return
    }
    if (!asset_move_path(g_rename_path, new_path)) {
        g_rename_status = "rename failed: see the Log"
        return
    }
    close_current_popup(g_rename_popup)
    if (g_rename_is_folder) {
        if (current_domain == g_rename_domain) {
            assume folders = get_folders(g_rename_domain)
            if (current_folder_idx >= 0 && current_folder_idx < length(folders)) {
                let current_path = folders[current_folder_idx].path
                if (current_path == g_rename_path || starts_with(current_path, "{g_rename_path}/")) {
                    let suffix = slice(current_path, length(g_rename_path), length(current_path))
                    SelectFolderPath(g_rename_domain, "{new_path}{suffix}")
                }
            }
        }
    } else {
        SelectAssetPath(new_path)
    }
}

def private DrawRenameDialog() {
    popup_modal(g_rename_popup, (text = "Rename", closable = true, flags = ImGuiWindowFlags.None)) {
        input_text(g_rename_input, (text = "Name", flags = ImGuiInputTextFlags.None))
        g_rename_text = g_rename_input.value
        separator()
        if (button(RENAME_OK, (text = "Rename"))) {
            RenameTargetFromDialog()
        }
        same_line()
        if (button(RENAME_CANCEL, (text = "Cancel"))) {
            close_current_popup(g_rename_popup)
        }
        if (!empty(g_rename_status)) {
            text("{g_rename_status}")
        }
    }
}

def private OpenNewFolderDialog(parent : string; domain : StorageDomain) {
    g_folder_parent = parent
    g_folder_domain = domain
    g_folder_text = ""
    InitInputTextValue(g_folder_input, "")
    g_folder_status = ""
    open_popup(g_folder_popup)
}

def private CreateFolderFromDialog() {
    let name = trim(g_folder_text)
    let problem = AssetAuthoring::AssetNameProblem(name)
    if (!empty(problem)) {
        g_folder_status = problem
        return
    }
    let path = "{g_folder_parent}/{name}"
    if (FileSystemUtils::PathExists(path)) {
        g_folder_status = "a file or folder with this name already exists"
        return
    }
    if (!asset_create_folder(path)) {
        g_folder_status = "folder creation failed: see the Log"
        return
    }
    close_current_popup(g_folder_popup)
    SelectFolderPath(g_folder_domain, path)
}

def private DrawNewFolderDialog() {
    popup_modal(g_folder_popup, (text = "New Folder", closable = true, flags = ImGuiWindowFlags.None)) {
        input_text(g_folder_input, (text = "Name", flags = ImGuiInputTextFlags.None))
        g_folder_text = g_folder_input.value
        text("folder: {g_folder_parent}/{trim(g_folder_text)}")
        separator()
        if (button(FOLDER_OK, (text = "Create"))) {
            CreateFolderFromDialog()
        }
        same_line()
        if (button(FOLDER_CANCEL, (text = "Cancel"))) {
            close_current_popup(g_folder_popup)
        }
        if (!empty(g_folder_status)) {
            text("{g_folder_status}")
        }
    }
}

def private OpenDeleteDialog(path : string; name : string; parent : string; domain : StorageDomain) {
    g_delete_path = path
    g_delete_name = name
    g_delete_parent = parent
    g_delete_domain = domain
    open_popup(g_delete_popup)
}

def private DeleteFromDialog() {
    if (!asset_delete_path(g_delete_path)) {
        close_current_popup(g_delete_popup)
        return
    }
    close_current_popup(g_delete_popup)
    if (!SelectFolderPath(g_delete_domain, g_delete_parent)) {
        ResetSelection()
    }
}

def private DrawDeleteDialog() {
    popup_modal(g_delete_popup, (text = "Delete", closable = true, flags = ImGuiWindowFlags.None)) {
        text("Delete '{g_delete_name}'?")
        separator()
        if (button(DELETE_OK, (text = "Delete"))) {
            DeleteFromDialog()
        }
        same_line()
        if (button(DELETE_CANCEL, (text = "Cancel"))) {
            close_current_popup(g_delete_popup)
        }
    }
}

// ---------------------------------------------------------------------
// Selection helpers
// ---------------------------------------------------------------------
// Payload перетаскивания. Поля и порядок совпадают с AssetItem: на принимающей стороне
// (SceneViewPort) буфер читается как AssetItem, поэтому layout менять нельзя.
struct AssetDrag {
    guid : uint64
    ext : uint64
    name : string
    path : string
}

var public PAYLOAD_VALUE : AssetDrag

// Current file selection, for panels that inspect one asset kind and must not keep their
// own copy of the content tree. `valid` is false while a folder or nothing is selected.
struct public AssetSelection {
    valid : bool
    path : string
    name : string
    ext : uint64
    guid : uint64
    //! Растёт на каждый выбор в дереве, включая повторный клик по тому же узлу.
    serial : uint64
}

def public GetSelectedFile() : AssetSelection {
    var selection : AssetSelection
    if (selected_file_folder_idx < 0 || selected_file_idx < 0) {
        return <- selection
    }

    assume folders = get_folders(current_domain)
    if (selected_file_folder_idx >= length(folders)) {
        return <- selection
    }
    assume folder = folders[selected_file_folder_idx]
    if (selected_file_idx >= length(folder.files)) {
        return <- selection
    }

    assume file = folder.files[selected_file_idx]
    selection.valid = true
    selection.path = file.path
    selection.name = file.name
    selection.ext = file.ext
    selection.guid = file.guid
    selection.serial = selection_serial
    return <- selection
}

//! Selects a file by its authored path in any domain. Used after the editor creates a file:
//! the tree is rescanned, then the new asset is shown as selected in the browser.
def public SelectAssetPath(path : string) : bool {
    if (SelectInDomain(StorageDomain.Game, path)) {
        return true
    }
    if (SelectInDomain(StorageDomain.Engine, path)) {
        return true
    }
    if (SelectInDomain(StorageDomain.Content, path)) {
        return true
    }
    if (SelectInDomain(StorageDomain.Data, path)) {
        return true
    }
    if (SelectInDomain(StorageDomain.EngineShaders, path)) {
        return true
    }
    if (SelectInDomain(StorageDomain.GameShaders, path)) {
        return true
    }
    return SelectInDomain(StorageDomain.Editor, path)
}

def private SelectInDomain(domain : StorageDomain; path : string) : bool {
    assume folders = get_folders(domain)
    for (f in range(length(folders))) {
        for (i in range(length(folders[f].files))) {
            if (folders[f].files[i].path == path) {
                current_domain = domain
                current_folder_idx = f
                selected_file_folder_idx = f
                selected_file_idx = i
                selection_serial++
                return true
            }
        }
    }
    return false
}

def private SelectFolderPath(domain : StorageDomain; path : string) : bool {
    assume folders = get_folders(domain)
    for (f in range(length(folders))) {
        if (folders[f].path == path) {
            current_domain = domain
            current_folder_idx = f
            selected_file_folder_idx = -1
            selected_file_idx = -1
            selection_serial++
            return true
        }
    }
    return false
}

def private ResetSelection() {
    current_folder_idx = 0
    selected_file_folder_idx = -1
    selected_file_idx = -1
    selection_serial++
}

def private SelectDomain(domain : StorageDomain) {
    if (current_domain == domain) {
        return
    }
    current_domain = domain
    ResetSelection()
}

// ---------------------------------------------------------------------
// Main panel
// ---------------------------------------------------------------------
def private SetFolderContext(domain : StorageDomain; folder_idx : int; path : string; is_root : bool) {
    g_ctx_kind = AssetContextKind.Folder
    g_ctx_domain = domain
    g_ctx_folder_idx = folder_idx
    g_ctx_file_idx = -1
    g_ctx_path = path
    g_ctx_name = PathBase(path)
    g_ctx_is_folder = true
    g_ctx_is_root = is_root
    g_ctx_target_folder = path
    g_ctx_target_domain = domain
    g_ctx_parent_path = PathParent(path)
}

def private SetFileContext(domain : StorageDomain; folder_idx : int; file_idx : int; path : string; name : string; folder_path : string) {
    g_ctx_kind = AssetContextKind.File
    g_ctx_domain = domain
    g_ctx_folder_idx = folder_idx
    g_ctx_file_idx = file_idx
    g_ctx_path = path
    g_ctx_name = name
    g_ctx_is_folder = false
    g_ctx_is_root = false
    g_ctx_target_folder = folder_path
    g_ctx_target_domain = domain
    g_ctx_parent_path = folder_path
}

def private SetBackgroundContext(folder_path : string; domain : StorageDomain) {
    g_ctx_kind = AssetContextKind.Background
    g_ctx_domain = domain
    g_ctx_folder_idx = current_folder_idx
    g_ctx_file_idx = -1
    g_ctx_path = folder_path
    g_ctx_name = PathBase(folder_path)
    g_ctx_is_folder = true
    g_ctx_is_root = current_folder_idx == 0
    g_ctx_target_folder = folder_path
    g_ctx_target_domain = domain
    g_ctx_parent_path = PathParent(folder_path)
}

def private UniqueAssetPath(folder : string; source_path : string) : string {
    let base = PathBase(source_path)
    let direct = "{folder}/{base}"
    if (!FileSystemUtils::PathExists(direct)) {
        return direct
    }
    var stem = base
    var ext = ""
    let dot = rfind(base, ".")
    if (dot > 0) {
        stem = slice(base, 0, dot)
        ext = slice(base, dot, length(base))
    }
    for (i in range(1, 1000)) {
        let candidate = "{folder}/{stem} ({i}){ext}"
        if (!FileSystemUtils::PathExists(candidate)) {
            return candidate
        }
    }
    return direct
}

def private RequestAssetDrop(source_path : string; folder : string; domain : StorageDomain) {
    if (empty(source_path) || empty(folder) || source_path == folder) {
        return
    }
    if (FileSystemUtils::IsDirectory(source_path) && starts_with(folder, "{source_path}/")) {
        return
    }
    g_drop_pending = true
    g_drop_source_path = source_path
    g_drop_target_folder = folder
    g_drop_domain = domain
}

def private DrawFolderDropTarget(key : string; folder : string; domain : StorageDomain) {
    drag_drop_target(g_drop_targets[key]) {
        let payload = AcceptDragDropPayload("Asset", ImGuiDragDropFlags.None)
        if (payload != null) {
            var dropped : AssetItem
            unsafe {
                dropped = (reinterpret<AssetItem? const>(payload.Data))[0]
            }
            RequestAssetDrop(dropped.path, folder, domain)
        }
    }
}

//! Applies a drop once the browser is done walking its trees. A move keeps the directory the
//! user is looking at open (falling back to the destination if that folder was itself moved).
def private ApplyAssetDrop() {
    if (!g_drop_pending) {
        return
    }
    g_drop_pending = false
    let source = g_drop_source_path
    let folder = g_drop_target_folder
    let domain = g_drop_domain
    g_drop_source_path = ""
    g_drop_target_folder = ""
    if (empty(source) || empty(folder) || PathParent(source) == folder) {
        return
    }

    var open_folder = ""
    assume folders = get_folders(domain)
    if (current_folder_idx >= 0 && current_folder_idx < length(folders)) {
        open_folder = folders[current_folder_idx].path
    }

    let destination = UniqueAssetPath(folder, source)
    if (destination == source || !asset_move_path(source, destination)) {
        return
    }
    if (!empty(open_folder) && SelectFolderPath(domain, open_folder)) {
        return
    }
    if (FileSystemUtils::IsDirectory(destination)) {
        SelectFolderPath(domain, destination)
    } else {
        SelectAssetPath(destination)
    }
}

def private ProcessContextAction() {
    if (empty(g_ctx_action)) {
        return
    }
    let action = g_ctx_action
    g_ctx_action = ""
    if (action == "new_scene") {
        OpenCreateAssetDialogForContext(AssetKind.Scene)
    } elif (action == "new_prefab") {
        OpenCreateAssetDialogForContext(AssetKind.Prefab)
    } elif (action == "new_heightmap") {
        OpenCreateAssetDialogForContext(AssetKind.Heightmap)
    } elif (action == "new_material") {
        OpenCreateAssetDialogForContext(AssetKind.Material)
    } elif (action == "new_shader") {
        OpenCreateAssetDialogForContext(AssetKind.Shader)
    } elif (action == "new_folder") {
        OpenNewFolderDialog(g_ctx_target_folder, g_ctx_target_domain)
    } elif (action == "rename") {
        OpenRenameDialog(g_ctx_path, g_ctx_name, g_ctx_is_folder, g_ctx_domain)
    } elif (action == "copy") {
        g_clip_path = g_ctx_path
        g_clip_name = g_ctx_name
        g_clip_domain = g_ctx_domain
        g_clip_cut = false
    } elif (action == "cut") {
        g_clip_path = g_ctx_path
        g_clip_name = g_ctx_name
        g_clip_domain = g_ctx_domain
        g_clip_cut = true
    } elif (action == "paste") {
        if (!empty(g_clip_path) && g_ctx_target_domain == g_clip_domain) {
            if (g_clip_cut && PathParent(g_clip_path) == g_ctx_target_folder) {
                g_clip_path = ""
                g_clip_cut = false
                return
            }
            let destination = UniqueAssetPath(g_ctx_target_folder, g_clip_path)
            if (g_clip_cut) {
                if (destination != g_clip_path) {
                    if (asset_move_path(g_clip_path, destination)) {
                        g_clip_path = ""
                        g_clip_cut = false
                        if (FileSystemUtils::IsDirectory(destination)) {
                            SelectFolderPath(g_ctx_target_domain, destination)
                        } else {
                            SelectAssetPath(destination)
                        }
                    }
                }
            } else {
                if (asset_copy_path(g_clip_path, destination)) {
                    if (FileSystemUtils::IsDirectory(destination)) {
                        SelectFolderPath(g_ctx_target_domain, destination)
                    } else {
                        SelectAssetPath(destination)
                    }
                }
            }
        }
    } elif (action == "delete") {
        if (!g_ctx_is_root) {
            OpenDeleteDialog(g_ctx_path, g_ctx_name, g_ctx_is_folder ? PathParent(g_ctx_path) : g_ctx_target_folder,
                             g_ctx_domain)
        }
    } elif (action == "reimport") {
        RequestReimport(g_ctx_path)
    } elif (action == "refresh") {
        RefreshAssetTrees()
        ResetSelection()
    }
}

def private IsAssetStorageDomain(domain : StorageDomain) : bool {
    if (domain == StorageDomain.Game || domain == StorageDomain.Engine || domain == StorageDomain.GameShaders) {
        return true
    }
    return domain == StorageDomain.EngineShaders
}

def private DrawAssetContextMenuItems() {
    let has_item = g_ctx_kind == AssetContextKind.Folder || g_ctx_kind == AssetContextKind.File
    let can_modify = has_item && !g_ctx_is_root
    var can_reimport = false
    if (g_ctx_kind == AssetContextKind.File && IsAssetStorageDomain(g_ctx_domain)) {
        can_reimport = FileSystemUtils::PathExists("{g_ctx_path}.meta")
    }
    if (BeginMenu("New", true)) {
        if (MenuItem("Scene", "", false, true)) {
            g_ctx_action = "new_scene"
        }
        if (MenuItem("Prefab", "", false, true)) {
            g_ctx_action = "new_prefab"
        }
        if (MenuItem("Heightmap", "", false, true)) {
            g_ctx_action = "new_heightmap"
        }
        if (MenuItem("Material", "", false, true)) {
            g_ctx_action = "new_material"
        }
        if (MenuItem("Shader", "", false, true)) {
            g_ctx_action = "new_shader"
        }
        EndMenu()
    }
    if (MenuItem("New Folder...", "", false, true)) {
        g_ctx_action = "new_folder"
    }
    Separator()
    if (MenuItem("Rename...", "F2", false, can_modify)) {
        g_ctx_action = "rename"
    }
    if (MenuItem("Reimport", "", false, can_reimport)) {
        g_ctx_action = "reimport"
    }
    if (MenuItem("Copy", "Ctrl+C", false, can_modify)) {
        g_ctx_action = "copy"
    }
    if (MenuItem("Cut", "Ctrl+X", false, can_modify)) {
        g_ctx_action = "cut"
    }
    if (MenuItem("Paste", "Ctrl+V", false, !empty(g_clip_path) && g_ctx_target_domain == g_clip_domain)) {
        g_ctx_action = "paste"
    }
    Separator()
    if (MenuItem("Delete", "Del", false, can_modify)) {
        g_ctx_action = "delete"
    }
    if (MenuItem("Refresh", "", false, true)) {
        g_ctx_action = "refresh"
    }
    if (!empty(g_ctx_action)) {
        CloseCurrentPopup()
    }
}

// The popup lives in the scope of the clicked row: opening it at the browser's top level
// after the table lost the popup on the next frame. Actions still run after the walk.
def private DrawRowContextMenu() {
    if (BeginPopup(AB_CONTEXT_MENU)) {
        DrawAssetContextMenuItems()
        EndPopup()
    }
}

// ---------------------------------------------------------------------
// Выбор корня и пересборка деревьев
// ---------------------------------------------------------------------
def private DrawDomainButton(domain : StorageDomain; text : string) {
    with_id("domain_{int(domain)}") {
        AssetStyle(current_domain == domain, false) {
            if (button(BT_DOMAIN, (text = text))) {
                SelectDomain(domain)
            }
        }
    }
}

def private DrawRootSelector() {
    DrawDomainButton(StorageDomain.Game, "Game")
    same_line()
    DrawDomainButton(StorageDomain.Engine, "Engine")
    same_line()
    DrawDomainButton(StorageDomain.Content, "Content")
    same_line()
    DrawDomainButton(StorageDomain.Data, "Data")
    same_line()
    DrawDomainButton(StorageDomain.GameShaders, "Game Shaders")
    same_line()
    DrawDomainButton(StorageDomain.EngineShaders, "Engine Shaders")
    same_line()
    DrawDomainButton(StorageDomain.Editor, "Editor")
}

[profile]
def public DrawAssetBrowser() {
    with_style(
        (ImGuiStyleVar.WindowPadding, AB_WINDOW_PADDING),
        (ImGuiStyleVar.FramePadding, AB_FRAME_PADDING),
        (ImGuiStyleVar.ItemSpacing, AB_ITEM_SPACING),
        (ImGuiStyleVar.IndentSpacing, AB_INDENT)) {
        EditorWindows::BeforeWindow(ASSET_BROWSER_WIN, "Asset Browser")
        window(ASSET_BROWSER_WIN, (text = "Asset Browser", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
            EditorWindows::AfterWindowBegin("Asset Browser")
            DrawRootSelector()

            assume folders = get_folders(current_domain)
            if (length(folders) == 0) {
                text("No folders under this root.")
            } else {
                if (current_folder_idx >= length(folders)) {
                    current_folder_idx = 0
                }

                text_filter(W_SEARCH_FILTER, "Search", 200f)
                separator(WI_SEP_0)

                // Folders on the left, contents of the selected folder on the right. A table
                // remembers the divider width in imgui.ini, unlike the old Columns block.
                let body_h = max(1.0f, GetContentRegionAvail().y)
                let pane_h = max(1.0f, body_h - 4.0f)
                with_style((ImGuiStyleVar.ItemSpacing, float2(2.0f, 2.0f))) {
                    data_table(AB_SPLIT_TABLE, "asset_browser_split", 2,
                               ImGuiTableFlags.Resizable | ImGuiTableFlags.BordersInnerV | ImGuiTableFlags.NoPadOuterX | ImGuiTableFlags.NoPadInnerX,
                               float2(0.0f, body_h), 0.0f) {
                        table_setup_column("Folders", ImGuiTableColumnFlags.WidthFixed, 220.0f)
                        table_setup_column("Contents", ImGuiTableColumnFlags.WidthStretch)
                        table_next_row()
                        if (table_set_column_index(0)) {
                            child(FolderTreeRegion, (text = "FolderTreeRegion", size = float2(0.0f, pane_h), child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
                                with_style(
                                    (ImGuiStyleVar.IndentSpacing, 12.0f),
                                    (ImGuiStyleVar.FramePadding, float2(4.0f, 1.0f)),
                                    (ImGuiStyleVar.ItemSpacing, float2(6.0f, 2.0f))
                                ) {
                                    DrawFolderTreeNode(0, folders)
                                }
                            }
                        }
                        if (table_set_column_index(1)) {
                            // Содержимое выбранной папки (справа)
                            child(FolderContentRegion, (text = "FolderContentRegion", size = float2(0.0f, pane_h), child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
                                DrawFolderContent(folders, current_folder_idx)
                            }
                        }
                    }
                }
            }
            ProcessContextAction()
            ApplyAssetDrop()
            DrawCreateAssetDialog()
            DrawRenameDialog()
            DrawNewFolderDialog()
            DrawDeleteDialog()
        }
    }
}

// ---------------------------------------------------------------------
// Дерево папок (левая панель)
// ---------------------------------------------------------------------
def DrawFolderTreeNode(folder_idx : int; let folders) {
    if (folder_idx < 0 || folder_idx >= length(folders)) {
        return
    }

    let folder_name = folders[folder_idx].name
    let sub_count = length(folders[folder_idx].subfolders)
    let has_children = sub_count > 0
    let is_selected = (folder_idx == current_folder_idx)

    var flags = ImGuiTreeNodeFlags.OpenOnArrow | ImGuiTreeNodeFlags.SpanAvailWidth | ImGuiTreeNodeFlags.FramePadding
    if (!has_children) {
        flags |= ImGuiTreeNodeFlags.Leaf
    }
    if (is_selected) {
        flags |= ImGuiTreeNodeFlags.Selected
    }

    with_id("folder_tree_{folders[folder_idx].path}") {
        let opened = tree_node_ex(FOLDER_TREE_NODE, (text = folder_name, flags = flags))
        if (IsItemClicked()) {
            current_folder_idx = folder_idx
        }
        if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
            SetFolderContext(current_domain, folder_idx, folders[folder_idx].path, folder_idx == 0)
            OpenPopup(AB_CONTEXT_MENU)
        }
        DrawRowContextMenu()
        DrawFolderDropTarget("tree|{folders[folder_idx].path}", folders[folder_idx].path, current_domain)

        if (opened) {
            if (has_children) {
                for (sub_idx in folders[folder_idx].subfolders) {
                    DrawFolderTreeNode(int(sub_idx), folders)
                }
            }
            tree_pop()
        }
    }
}

// ---------------------------------------------------------------------
// Поиск по всем доменам
// ---------------------------------------------------------------------
def DrawSearchResults() {
    text("Search results across all roots:")
    separator(WI_SEP_1)

    var visible_count = 0

    for (domain in g_domains) {
        assume folders = get_folders(domain)
        ForEachFile(domain, EXT_ANY) $(r) {
            assume folder = folders[r.folder]
            assume file = folder.files[r.file]
            if (!passes_filter(W_SEARCH_FILTER, file.name)) {
                return
            }

            let is_selected = (current_domain == domain && selected_file_folder_idx == r.folder && selected_file_idx == r.file)
            with_id("search_{int(domain)}_{r.folder}_{r.file}") {
                let btn_text = "  {file.name}  [{DomainTitle(domain)}]  {folder.path}"
                if (selectable_label(AB_SEARCH_ROW, btn_text, is_selected, ImGuiSelectableFlags.None,
                                     float2(GetContentRegionAvail().x, AB_ROW_HEIGHT))) {
                    current_domain = domain
                    current_folder_idx = r.folder
                    selected_file_folder_idx = r.folder
                    selected_file_idx = r.file
                    selection_serial++
                }
                if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
                    SetFileContext(domain, r.folder, r.file, file.path, file.name, folder.path)
                    OpenPopup(AB_CONTEXT_MENU)
                }
                DrawRowContextMenu()
                drag_drop_source(SOURCE_DD, (flags = ImGuiDragDropFlags.None)) {
                    // Строки дерева принадлежат пайплайну; в payload копируем свои.
                    PAYLOAD_VALUE.name = "{file.name}"
                    PAYLOAD_VALUE.path = "{file.path}"
                    PAYLOAD_VALUE.guid = file.guid
                    PAYLOAD_VALUE.ext = file.ext
                    unsafe {
                        SetDragDropPayload("Asset", addr(PAYLOAD_VALUE),
                            uint64(typeinfo sizeof(PAYLOAD_VALUE)),
                            ImGuiCond.Once)
                    }
                    text("Dragging asset: {PAYLOAD_VALUE.name}\nGUID: {PAYLOAD_VALUE.guid}\nPath: {PAYLOAD_VALUE.path}")
                }
            }
            visible_count++
        }
    }

    if (visible_count == 0) {
        text("No matching files found.")
    }
}

// ---------------------------------------------------------------------
// Содержимое директории (правая панель)
// ---------------------------------------------------------------------
def DrawFolderContent(let folders; folder_idx : int) {
    if (folder_idx < 0 || folder_idx >= length(folders)) {
        text("Select a directory")
        return
    }

    // Сброс выделения при клике по пустому месту
    if (IsMouseClicked(ImGuiMouseButton.Left) && IsWindowHovered() && !IsAnyItemHovered()) {
        selected_file_folder_idx = -1
        selected_file_idx = -1
        selection_serial++
    }

    // --- РЕЖИМ ГЛОБАЛЬНОГО ПОИСКА ПО ВСЕМ ДОМЕНАМ ---
    if (is_active(W_SEARCH_FILTER)) {
        DrawSearchResults()
        return
    }

    // --- ОБЫЧНЫЙ РЕЖИМ (ОТОБРАЖЕНИЕ ТОЛЬКО ТЕКУЩЕЙ ПАПКИ) ---
    text("Directory: {folders[folder_idx].path}")
    separator(WI_SEP_1)

    let sub_count = length(folders[folder_idx].subfolders)
    let file_count = length(folders[folder_idx].files)

    if (file_count == 0 && sub_count == 0) {
        text("Folder is empty")
    }

    with_style((ImGuiStyleVar.ItemSpacing, float2(4.0f, 1.0f))) {
        // 1. Подпапки текущей директории
        for (i in range(sub_count)) {
            let child_idx = int(folders[folder_idx].subfolders[i])
            let child_name = folders[child_idx].name
            let is_selected = (selected_file_folder_idx == child_idx && selected_file_idx == -1)

            with_id("dir_{child_idx}") {
                let btn_text = "  {child_name}/"
                if (selectable_label(AB_ASSET_ROW, btn_text, is_selected, ImGuiSelectableFlags.None,
                                     float2(GetContentRegionAvail().x, AB_ROW_HEIGHT))) {
                    selected_file_folder_idx = child_idx
                    selected_file_idx = -1
                    selection_serial++
                }
                if (IsItemHovered() && IsMouseDoubleClicked(ImGuiMouseButton.Left)) {
                    current_folder_idx = child_idx
                }
                if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
                    SetFolderContext(current_domain, child_idx, folders[child_idx].path, false)
                    OpenPopup(AB_CONTEXT_MENU)
                }
                DrawRowContextMenu()
                DrawFolderDropTarget("content|{folders[child_idx].path}", folders[child_idx].path, current_domain)
            }
        }

        // 2. Файлы текущей директории
        for (i in range(file_count)) {
            assume file = folders[folder_idx].files[i]

            let is_selected = (selected_file_folder_idx == folder_idx && selected_file_idx == i)

            with_id("file_{folder_idx}_{i}") {
                let btn_text = "  {file.name}"
                if (selectable_label(AB_ASSET_ROW, btn_text, is_selected, ImGuiSelectableFlags.None,
                                     float2(GetContentRegionAvail().x, AB_ROW_HEIGHT))) {
                    selected_file_folder_idx = folder_idx
                    selected_file_idx = i
                    selection_serial++
                }
                if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
                    SetFileContext(current_domain, folder_idx, i, file.path, file.name, folders[folder_idx].path)
                    OpenPopup(AB_CONTEXT_MENU)
                }
                DrawRowContextMenu()
                drag_drop_source(SOURCE_DD, (flags = ImGuiDragDropFlags.None)) {
                    // Строки дерева принадлежат пайплайну; в payload копируем свои.
                    PAYLOAD_VALUE.name = "{file.name}"
                    PAYLOAD_VALUE.path = "{file.path}"
                    PAYLOAD_VALUE.guid = file.guid
                    PAYLOAD_VALUE.ext = file.ext
                    unsafe {
                        SetDragDropPayload("Asset", addr(PAYLOAD_VALUE),
                            uint64(typeinfo sizeof(PAYLOAD_VALUE)),
                            ImGuiCond.Once)
                    }
                    text("Dragging asset: {PAYLOAD_VALUE.name}\nGUID: {PAYLOAD_VALUE.guid}\nPath: {PAYLOAD_VALUE.path}")
                }
            }
        }
    }

    // Empty space under the rows: left click clears the selection, right click opens the
    // folder-level menu (new file, new folder, paste). One invisible button owns that area.
    let empty = GetContentRegionAvail()
    if (empty.y > 1.0f) {
        if (invisible_button(AB_CONTENT_EMPTY, "##asset_content_empty", float2(0.0f, empty.y))) {
            selected_file_folder_idx = -1
            selected_file_idx = -1
            selection_serial++
        }
        if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
            SetBackgroundContext(folders[folder_idx].path, current_domain)
            OpenPopup(AB_CONTEXT_MENU)
        }
        DrawRowContextMenu()
        DrawFolderDropTarget("content|{folders[folder_idx].path}", folders[folder_idx].path, current_domain)
    }
}
