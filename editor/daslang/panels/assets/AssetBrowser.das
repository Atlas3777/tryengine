options gen2
options relaxed_assign = false

module AssetBrowser shared public

require tryengine/core/Profiling
require TryEditor

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_boost_v2
require imgui/imgui_scope_builtin
require imgui/imgui_style_builtin
require tryeditor/core/FileSystemUtils
require strings
require math
require daslib/fio
require tryeditor/core/AssetAuthoring
require tryeditor/core/EditorWindows

// Настройки темы Asset Browser
let AB_WINDOW_PADDING = float2(4.0f, 4.0f)
let AB_FRAME_PADDING = float2(4.0f, 2.0f)
let AB_ITEM_SPACING = float2(4.0f, 2.0f)
let AB_INDENT = 10.0f

// Универсальная стилизация элементов ресурсов (папки и файлы)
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

// Create-asset dialog. The kind list and resolution list are filled once at init; one modal
// serves every kind, which keeps the file written and the tree node inserted in one action.
var private g_create_popup = PopupState(open = false)
var private g_create_name <- InputTextState()
var private g_create_name_text = ""
var private g_create_kind : AssetKind = AssetKind.Scene
var private g_create_kind_combo <- ComboState()
var private g_create_kind_names : array<string>
var private g_create_size_combo <- ComboState()
var private g_create_size_names : array<string>
var private g_create_status = ""

[init]
def private InitCreateAssetDialog() {
    g_create_kind_names |> push("Scene")
    g_create_kind_names |> push("Prefab")
    g_create_kind_names |> push("Heightmap")
    g_create_size_names |> push("256 x 256")
    g_create_size_names |> push("512 x 512")
    g_create_size_names |> push("1024 x 1024")
    g_create_size_names |> push("2048 x 2048")
    g_create_size_combo.value = 2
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
    }
    return AssetKind.Scene
}

def private CreateKindIndex(kind : AssetKind) : int {
    if (kind == AssetKind.Prefab) {
        return 1
    } elif (kind == AssetKind.Heightmap) {
        return 2
    }
    return 0
}

def private CreateKindDefault() : AssetKind {
    if (current_domain == StorageDomain.Content) {
        return AssetKind.Scene
    }
    if (current_domain == StorageDomain.Game) {
        return AssetKind.Heightmap
    }
    return AssetKind.Scene
}

def private CreateAssetFolder(kind : AssetKind) : string {
    if (kind == AssetKind.Scene || kind == AssetKind.Prefab) {
        if (current_domain == StorageDomain.Content) {
            assume folders = get_folders(current_domain)
            if (current_folder_idx >= 0 && current_folder_idx < length(folders)) {
                return folders[current_folder_idx].path
            }
        }
    } else {
        if (current_domain == StorageDomain.Game) {
            assume folders = get_folders(current_domain)
            if (current_folder_idx >= 0 && current_folder_idx < length(folders)) {
                return folders[current_folder_idx].path
            }
        }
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

def private OpenCreateAssetDialog() {
    g_create_kind = CreateKindDefault()
    g_create_kind_combo.value = CreateKindIndex(g_create_kind)
    g_create_name_text = ""
    InitInputTextValue(g_create_name, "")
    g_create_status = ""
    open_popup(g_create_popup)
}

def private CreateAssetFromDialog() {
    let kind = CreateKindFromIndex(g_create_kind_combo.value)
    let name = AssetAuthoring::CleanAssetName(g_create_name_text, kind)
    let problem = AssetAuthoring::AssetNameProblem(name)
    if (!empty(problem)) {
        g_create_status = problem
        return
    }

    let folder = CreateAssetFolder(kind)
    let path = AssetAuthoring::NewAssetPath(kind, folder, name)
    if (fio::stat(path).is_valid) {
        g_create_status = "file '{path}' already exists"
        return
    }

    var id = 0ul
    if (kind == AssetKind.Scene) {
        id = AssetAuthoring::CreateScene(path, name)
    } elif (kind == AssetKind.Prefab) {
        id = AssetAuthoring::CreatePrefab(path, name)
    } else {
        let size = CreateHeightmapSize(g_create_size_combo.value)
        id = AssetAuthoring::CreateHeightmap(path, size, size)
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
        g_create_kind = CreateKindFromIndex(g_create_kind_combo.value)
        input_text(g_create_name, (text = "Name", flags = ImGuiInputTextFlags.None))
        g_create_name_text = g_create_name.value
        let name = AssetAuthoring::CleanAssetName(g_create_name_text, g_create_kind)
        let folder = CreateAssetFolder(g_create_kind)
        if (g_create_kind == AssetKind.Heightmap) {
            combo(g_create_size_combo, (text = "Resolution", items = g_create_size_names))
            text("file: {folder}/{name}.png")
            text("Created flat at mid-height; sculpt it with the Terrain tool.")
        } else {
            text("file: {folder}/{name}{AssetAuthoring::AssetKindExtension(g_create_kind)}")
        }
        separator()
        with_disabled(empty(name)) {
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

            // Основная область
            with_style((ImGuiStyleVar.ItemSpacing, float2(2.0f, 2.0f))) {
                columns_open(2, "asset_browser_columns", true)

                // Дерево папок (слева)
                child(FolderTreeRegion, (text = "FolderTreeRegion", size = float2(0.0f, 0.0f), child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
                    with_style(
                        (ImGuiStyleVar.IndentSpacing, 8.0f),
                        (ImGuiStyleVar.FramePadding, float2(4.0f, 1.0f)),
                        (ImGuiStyleVar.ItemSpacing, float2(2.0f, 1.0f))
                    ) {
                        DrawFolderTreeNode(0, folders)
                    }
                }

                next_col()

                // Содержимое выбранной папки (справа)
                child(FolderContentRegion, (text = "FolderContentRegion", size = float2(0.0f, 0.0f), child_flags = ImGuiChildFlags.Borders, window_flags = ImGuiWindowFlags.None)) {
                    DrawFolderContent(folders, current_folder_idx)
                }

                columns_close()
            }
            }
            DrawCreateAssetDialog()
        }
    }
}

// ---------------------------------------------------------------------
// Выбор корня и пересборка деревьев
// ---------------------------------------------------------------------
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

    DrawDomainButton(StorageDomain.GameShaders, "Game Shaders")
    same_line()
    DrawDomainButton(StorageDomain.EngineShaders, "Engine Shaders")
    same_line()
    DrawDomainButton(StorageDomain.Editor, "Editor")
    same_line()
    if (button(BT_CREATE_ASSET, (text = "Create"))) {
        OpenCreateAssetDialog()
    }

    // Полная пересборка деревьев: пока нет файлового вотчера, новые файлы видны только так.
    if (button(BT_REFRESH_TREE, (text = "Refresh"))) {
        RefreshAssetTrees()
        ResetSelection()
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

    var flags = ImGuiTreeNodeFlags.OpenOnArrow | ImGuiTreeNodeFlags.SpanAvailWidth
    if (!has_children) {
        flags |= ImGuiTreeNodeFlags.Leaf
    }
    if (is_selected) {
        flags |= ImGuiTreeNodeFlags.Selected
    }

    with_id("folder_tree_{folder_idx}") {
        let opened = tree_node_ex(FOLDER_TREE_NODE, (text = folder_name, flags = flags))
        if (IsItemClicked()) {
            current_folder_idx = folder_idx
        }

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
// Поиск по всему корню
// ---------------------------------------------------------------------
def DrawSearchResults() {
    // Обход идёт по кешу запросов: массив не копируется, дерево пересканируется только при
    // смене ревизии. Строки берём из живого дерева, пока узел жив.
    assume folders = get_folders(current_domain)

    text("Search results across root:")
    separator(WI_SEP_1)

    let avail_w = GetContentRegionAvail().x
    let item_size = float2(avail_w, 22.0f)
    var visible_count = 0

    ForEachFile(current_domain, EXT_ANY) $(r) {
        assume folder = folders[r.folder]
        assume file = folder.files[r.file]
        if (!passes_filter(W_SEARCH_FILTER, file.name)) {
            return
        }

        let is_selected = (selected_file_folder_idx == r.folder && selected_file_idx == r.file)

        with_id("file_{r.folder}_{r.file}") {
            group(FILE_GRP) {
                AssetStyle(is_selected, false) {
                    let btn_text = "  [FILE] {file.name}  ({folder.name})"
                    if (button(BT_GO, (text = btn_text, size = item_size))) {
                        selected_file_folder_idx = r.folder
                        selected_file_idx = r.file
                        selection_serial++
                    }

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
        visible_count++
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

    // --- РЕЖИМ ГЛОБАЛЬНОГО ПОИСКА ПО ТЕКУЩЕМУ КОРНЮ ---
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
        return
    }

    let avail_w = GetContentRegionAvail().x
    let item_size = float2(avail_w, 22.0f)

    // 1. Подпапки текущей директории
    for (i in range(sub_count)) {
        let child_idx = int(folders[folder_idx].subfolders[i])
        let child_name = folders[child_idx].name
        let is_selected = (selected_file_folder_idx == child_idx && selected_file_idx == -1)

        with_id("dir_{child_idx}") {
            group(DIR_GRP) {
                AssetStyle(is_selected, true) {
                    let btn_text = "  [DIR] {child_name}"

                    // Однократный клик выделяет папку
                    if (button(BT_GO, (text = btn_text, size = item_size))) {
                        selected_file_folder_idx = child_idx
                        selected_file_idx = -1
                        selection_serial++
                    }

                    // Двойной клик переходит внутрь папки
                    if (IsItemHovered() && IsMouseDoubleClicked(ImGuiMouseButton.Left)) {
                        current_folder_idx = child_idx
                    }
                }
            }
        }
    }

    // 2. Файлы текущей директории
    for (i in range(file_count)) {
        assume file = folders[folder_idx].files[i]

        let is_selected = (selected_file_folder_idx == folder_idx && selected_file_idx == i)

        with_id("file_{folder_idx}_{i}") {
            group(FILE_GRP) {
                AssetStyle(is_selected, false) {
                    let btn_text = "  [FILE] {file.name}"
                    if (button(BT_GO, (text = btn_text, size = item_size))) {
                        selected_file_folder_idx = folder_idx
                        selected_file_idx = i
                        selection_serial++
                    }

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
    }
}
