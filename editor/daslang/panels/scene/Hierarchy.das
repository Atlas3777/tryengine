options gen2
options relaxed_assign = false
// The tree row owns a per-entity context popup: raw ImGui ids are what makes one popup per
// row possible, the same reason the profiler's row menus use the legacy escape.
options _allow_imgui_legacy = true

module Hierarchy shared

require imgui
require imgui/imgui_widgets_builtin
require imgui/imgui_containers_builtin
require imgui/imgui_layout_builtin
require imgui/imgui_id_builtin
require imgui/imgui_boost_runtime
require imgui/imgui_style_builtin
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/ecs/Ecs
require tryeditor/core/EditorTypes
require tryengine/ecs/EcsMacros
require tryengine/core/Profiling
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryengine/world/Prefab
require tryeditor/panels/scene/UndoRedo
require tryeditor/core/EditorWindows

var ENTITY_NODE : TreeNodeState

// Prefab instance roots get a blue label so an authored prefab is visible in the tree
// without selecting it: `PrefabInstance` is the runtime marker the spawn writes on the root.
let private kPrefabColor : float4 = float4(0.45f, 0.68f, 1.0f, 1.0f)

// A context-menu action mutates the world (and changes archetypes), so it is deferred until
// the root query walk below is over; applying it inside `DrawEntityNode` would move the row
// the query is still reading.
var private g_context_action : string = ""
var private g_context_eid : EntityId = INVALID_ENTITY_ID

// Drag&drop reparent. The payload is the raw entity id; the drop is deferred to the end of the
// tree walk for the same reason as the context menu (`AddChild` moves the archetype a query is
// still reading). Row state is per entity because the rows are a loop: one call site per frame
// is the ImGui widget rule.
let private kEntityPayload : string = "tryengine/entity"
var private g_row_source : table<string; DragDropSourceState>
var private g_row_target : table<string; DragDropTargetState>
var private g_reparent_from : EntityId = INVALID_ENTITY_ID
var private g_reparent_to : EntityId = INVALID_ENTITY_ID
var private g_reparent_root : bool

// The empty space under the rows is a drop target of its own (the scene root) and the surface
// a click on that space hits, so it needs one item state per frame and not one per row.
var private HIERARCHY_ROOT : ClickState
var private HIERARCHY_ROOT_DROP : DragDropTargetState

// Right click on empty space (below the tree) opens the scene-level menu. It has the create
// entries and Paste; the kit that builds them lives in `Primitives`, which requires this
// module, so it registers its menu body here instead of being required from above.
let private HIERARCHY_MENU : string = "hierarchy_empty"
typedef public CreateMenuHook = function<() : bool>

def private CreateMenuNoop() : bool => false
var private g_create_menu_hook : CreateMenuHook = @@CreateMenuNoop

//! Registers the create entries of the empty-space menu. The callback returns true when one of
//! its items was clicked, so the caller can close the popup.
def public SetCreateMenuHook(hook : CreateMenuHook) {
    g_create_menu_hook = hook
}

//! The selection is editor state, not world state: `@live` keeps it on the restored world
//! (the id is stable there because the world is the same snapshot).
var @live selected_eid : EntityId = INVALID_ENTITY_ID

// Selection reveal: when selected_eid changes (viewport pick, prefab spawn, inspector),
// open the selection's ancestors once, then scroll it into view. The force is one frame
// only, so the user can collapse the node afterwards.
var private g_last_selected_eid : EntityId = INVALID_ENTITY_ID
var private g_selection_chain : array<EntityId>
var private g_force_open_selection : bool
var private g_scroll_to_selection : bool
// A row click is the one selection change ImGui also acts on: the clicked node toggles itself
// on mouse release. Forcing that node open would flip it right back on the next frame, so the
// reveal is skipped for a click and only opens the chain for a pick made elsewhere.
var private g_selection_from_row : bool

def private IsInSelectionChain(eid : EntityId) : bool {
    for (chain_eid in g_selection_chain) {
        if (chain_eid == eid) {
            return true
        }
    }
    return false
}

def private UpdateSelectionReveal() {
    if (selected_eid == g_last_selected_eid) {
        return
    }
    g_last_selected_eid = selected_eid

    clear(g_selection_chain)
    g_force_open_selection = false
    g_scroll_to_selection = false

    // The row's own toggle already opens a clicked node; the chain above it is visible by
    // definition, so a click needs no reveal at all.
    if (g_selection_from_row) {
        g_selection_from_row = false
        return
    }

    if (selected_eid == INVALID_ENTITY_ID || !EcsIsAlive(selected_eid)) {
        return
    }

    // The chain is the selection and its ancestors: the tree opens exactly those nodes.
    var current = selected_eid
    var depth = 0
    while (current != ECS_NULL_ENTITY && depth < 1024) {
        g_selection_chain |> push(current)
        current = ParentOf(current)
        depth++
    }

    g_force_open_selection = true
    g_scroll_to_selection = true
}

[export]
def SetSelectedEntity(eid : uint64) {
    selected_eid = Ecs::EcsFromRaw(eid)
}

//! A completed viewport pick with no entity means the click landed on empty space. The GPU
//! readback lives in C++, so the picker calls this to drop the selection the same way a click
//! on empty Hierarchy space does.
[export]
def ClearSelectedEntity() {
    selected_eid = INVALID_ENTITY_ID
}

def private IsEntityEditable(eid : EntityId) : bool {
    return EcsIsAlive(eid) && !EcsHas(eid, type<EditorCameraTag>) && !UndoRedo::IsSuspended()
}

//! A drop makes `to_eid` the new parent of `from_eid`; `ECS_NULL_ENTITY` is the scene root, so
//! dropping on empty space takes the node out of its parent. The editor camera is editor state
//! and is neither dragged nor a target; reparenting a node under its own descendant would be a
//! cycle, which `AddChild` panics on.
def private CanReparent(from_eid : EntityId; to_eid : EntityId) : bool {
    if (!IsEntityEditable(from_eid)) {
        return false
    }
    if (to_eid == ECS_NULL_ENTITY) {
        return true
    }
    if (from_eid == to_eid || !IsEntityEditable(to_eid)) {
        return false
    }
    return !IsDescendantOf(to_eid, from_eid)
}

//! Records the drop for `ApplyReparent`, which runs after the tree walk. The root drop is its
//! own flag: `ECS_NULL_ENTITY` is also `INVALID_ENTITY_ID`, so the target id cannot say whether
//! a request is pending.
def private RequestReparent(from_eid : EntityId; to_eid : EntityId) {
    if (!CanReparent(from_eid, to_eid)) {
        return
    }
    g_reparent_from = from_eid
    g_reparent_to = to_eid
    g_reparent_root = to_eid == ECS_NULL_ENTITY
}

//! Moves the dragged subtree under the row it was dropped on, or to the scene root. Called
//! after the hierarchy walk, when changing the `ChildOf` pair is safe. The world pass rebuilds
//! the poses, and the move is one undo step.
def private ApplyReparent() {
    if (g_reparent_from == INVALID_ENTITY_ID || (g_reparent_to == ECS_NULL_ENTITY && !g_reparent_root)) {
        return
    }
    let from_eid = g_reparent_from
    let to_eid = g_reparent_to
    g_reparent_from = INVALID_ENTITY_ID
    g_reparent_to = INVALID_ENTITY_ID
    g_reparent_root = false
    if (!CanReparent(from_eid, to_eid)) {
        return
    }
    let old_parent = ParentOf(from_eid)
    if (old_parent == to_eid) {
        return
    }
    let old_sibling = old_parent != ECS_NULL_ENTITY ? ChildIndexIn(old_parent, from_eid) : 0
    if (to_eid != ECS_NULL_ENTITY) {
        AddChild(to_eid, from_eid)
    }
    UpdateWorldTransformsFor(from_eid)
    let new_sibling = to_eid != ECS_NULL_ENTITY ? ChildIndexIn(to_eid, from_eid) : 0
    UndoRedo::RecordReparent(from_eid, old_parent, old_sibling, to_eid, new_sibling)
    selected_eid = from_eid
}

//! Drag source and drop target of one hierarchy row. Both must follow the row item so ImGui
//! binds them to the row's own id and rect; `with_id` around the row makes the widget paths
//! and the state tables unique per entity.
def private DrawEntityDragDrop(eid : EntityId; row_name : string) {
    if (!IsEntityEditable(eid)) {
        return
    }
    let key = "{Ecs::EcsRaw(eid)}"
    drag_drop_source(g_row_source[key], (flags = ImGuiDragDropFlags.None)) {
        var raw : uint64 = Ecs::EcsRaw(eid)
        unsafe {
            SetDragDropPayload(kEntityPayload, addr(raw), uint64(typeinfo sizeof(raw)), ImGuiCond.Once)
        }
        text("Move {row_name}")
    }
    drag_drop_target(g_row_target[key]) {
        let payload = AcceptDragDropPayload(kEntityPayload, ImGuiDragDropFlags.None)
        if (payload != null) {
            var raw : uint64 = 0ul
            unsafe {
                raw = (reinterpret<uint64? const>(payload.Data))[0]
            }
            RequestReparent(Ecs::EcsFromRaw(raw), eid)
        }
    }
}

//! The one place a brand-new entity is authored: the `+ New Entity` button and the empty-space
//! menu both go through it, so the name, transform and undo step cannot drift apart.
def private SpawnNewEntity() {
    let new_eid = Spawn()
    EcsSet(new_eid, Name(value = "New Entity"))
    ApplyEntityTransform(new_eid, float3(0.0f, 0.0f, 0.0f),
                         float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    selected_eid = new_eid
    UndoRedo::RecordCreated(new_eid, "New entity")
}

def private BeginContextAction(action : string; eid : EntityId) {
    g_context_action = action
    g_context_eid = eid
    CloseCurrentPopup()
}

//! Runs the action picked in the entity context menu. Called after the hierarchy walk:
//! delete/paste/duplicate change the archetype the query was iterating.
def private ApplyContextAction() {
    if (empty(g_context_action)) {
        return
    }
    let action = g_context_action
    let eid = g_context_eid
    g_context_action = ""
    g_context_eid = INVALID_ENTITY_ID

    if (action == "new_entity") {
        SpawnNewEntity()
        return
    }
    if (action == "paste") {
        let pasted = UndoRedo::PasteClipboard()
        if (pasted != INVALID_ENTITY_ID) {
            selected_eid = pasted
        }
        return
    }

    if (!EcsIsAlive(eid)) {
        return
    }
    if (action == "copy") {
        UndoRedo::CopyEntity(eid)
    } elif (action == "cut") {
        if (UndoRedo::CopyEntity(eid) && UndoRedo::DeleteSubtree(eid)) {
            selected_eid = INVALID_ENTITY_ID
        }
    } elif (action == "duplicate") {
        if (UndoRedo::CopyEntity(eid)) {
            let pasted = UndoRedo::PasteClipboard()
            if (pasted != INVALID_ENTITY_ID) {
                selected_eid = pasted
            }
        }
    } elif (action == "delete") {
        if (UndoRedo::DeleteSubtree(eid)) {
            selected_eid = INVALID_ENTITY_ID
        }
    }
}

//! Right-click menu of one hierarchy row. It only records the action; `ApplyContextAction`
//! runs it after the tree walk, when changing archetypes is safe.
def private DrawEntityContextMenu(eid : EntityId) {
    let menu_id = "entity_context"
    if (IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)) {
        selected_eid = eid
        OpenPopup(menu_id)
    }
    if (BeginPopup(menu_id)) {
        let editable = IsEntityEditable(eid)
        if (MenuItem("Copy", "Ctrl+C", false, editable)) {
            BeginContextAction("copy", eid)
        }
        if (MenuItem("Cut", "Ctrl+X", false, editable)) {
            BeginContextAction("cut", eid)
        }
        if (MenuItem("Duplicate", "", false, editable)) {
            BeginContextAction("duplicate", eid)
        }
        Separator()
        if (MenuItem("Paste", "Ctrl+V", false, UndoRedo::HasClipboard() && !UndoRedo::IsSuspended())) {
            BeginContextAction("paste", eid)
        }
        Separator()
        if (MenuItem("Delete", "Del", false, editable)) {
            BeginContextAction("delete", eid)
        }
        EndPopup()
    }
}

[profile]
def DrawHierarchy() {
    EditorWindows::BeforeWindow(BASICS_WIN, "HierarchyDas", "Hierarchy")
    window(BASICS_WIN, (text = "HierarchyDas", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Hierarchy")
        if (button(BT_GO, (text = "+ New Entity"))) {
            SpawnNewEntity()
        }
        separator()

        UpdateSelectionReveal()

        // The hierarchy is the built-in `ChildOf`: a root is an entity without a parent, and
        // the children of a node are in sibling order. Nothing here keeps links of its own.
        //
        // A tree row is a row, not a line of text: the indent is tighter than ImGui's default
        // (a prefab hierarchy is deep, and names ran out of room at 21 px per level), while the
        // row is a little taller than the text (a node carries `FramePadding`) and spaced, so
        // rows read as a list instead of one block of glued names. Entities outnumber
        // components, so rows stay close to the text height: one line per entity fits.
        with_style((ImGuiStyleVar.IndentSpacing, 12.0f), (ImGuiStyleVar.FramePadding, float2(4.0f, 1.0f)),
                   (ImGuiStyleVar.ItemSpacing, float2(6.0f, 2.0f))) {
            query() $(eid : EntityId) {
                if (ParentOf(eid) != ECS_NULL_ENTITY) {
                    return
                }
                DrawEntityNode(eid, 0)
            }
        }

        // The empty space under the rows is the scene root: dropping a row there takes it out
        // of its parent, which is the one hierarchy move a row-to-row drop cannot express. The
        // same button owns what a click on that space does — it drops the selection, and a
        // right click opens the scene menu.
        var root_clicked = false
        var root_right_clicked = false
        let empty_space = GetContentRegionAvail()
        if (empty_space.y > 1.0f) {
            root_clicked = invisible_button(HIERARCHY_ROOT, "##hierarchy_root", empty_space)
            root_right_clicked = IsItemHovered() && IsMouseClicked(ImGuiMouseButton.Right, false)
            drag_drop_target(HIERARCHY_ROOT_DROP) {
                let payload = AcceptDragDropPayload(kEntityPayload, ImGuiDragDropFlags.None)
                if (payload != null) {
                    var raw : uint64 = 0ul
                    unsafe {
                        raw = (reinterpret<uint64? const>(payload.Data))[0]
                    }
                    RequestReparent(Ecs::EcsFromRaw(raw), ECS_NULL_ENTITY)
                }
            }
        }
        if (root_clicked) {
            selected_eid = INVALID_ENTITY_ID
        }

        // One-shot: if the selection was not drawn (dead entity, collapsed window), do not
        // keep the force/scroll request alive for the next frame.
        g_force_open_selection = false
        g_scroll_to_selection = false

        ApplyContextAction()
        ApplyReparent()

        // Right click outside every row: the scene-level menu (create + paste).
        if (root_right_clicked || (IsMouseClicked(ImGuiMouseButton.Right, false) && IsWindowHovered() &&
                                   !IsAnyItemHovered())) {
            OpenPopup(HIERARCHY_MENU)
        }
        if (BeginPopup(HIERARCHY_MENU)) {
            let allowed = !UndoRedo::IsSuspended()
            if (MenuItem("Create Empty", "", false, allowed)) {
                BeginContextAction("new_entity", INVALID_ENTITY_ID)
            }
            var create_clicked = false
            if (BeginMenu("Create", allowed)) {
                create_clicked = invoke(g_create_menu_hook)
                EndMenu()
            }
            if (create_clicked) {
                CloseCurrentPopup()
            }
            Separator()
            if (MenuItem("Paste", "Ctrl+V", false, UndoRedo::HasClipboard() && allowed)) {
                BeginContextAction("paste", INVALID_ENTITY_ID)
            }
            EndPopup()
        }
    }
}

def DrawEntityNode(eid : EntityId; depth : int) {
    if (depth > 1024 || !EcsIsAlive(eid)) {
        return
    }

    var node_label = "Entity [{Ecs::EcsRaw(eid)}]"
    var entity_name : Name = Name()
    if (EcsTryGet(eid, type<Name>, entity_name) && !empty(entity_name.value)) {
        node_label = entity_name.value
    }

    // Only the cheap leaf question is asked while the row is collapsed: `ChildrenOf` builds
    // and sorts an array per node, and a large subtree is what made expanding a branch hitch.
    let has_children = HasChildren(eid)
    let is_selected = (eid == selected_eid)
    let is_prefab = EcsHas(eid, type<PrefabInstance>)

    // A plain click toggles the node as well as selecting it. `OpenOnArrow` used to swallow
    // label clicks, so an already-selected branch needed a second click on the arrow; the
    // auto-reveal of a freshly selected entity then opened it one frame later and looked
    // like a lag. `FramePadding` gives the row the height of a widget row, so the selection
    // covers the whole row and the arrow is centred in it.
    var flags = ImGuiTreeNodeFlags.SpanAvailWidth | ImGuiTreeNodeFlags.FramePadding
    if (!has_children) {
        flags |= ImGuiTreeNodeFlags.Leaf
    }
    if (is_selected) {
        flags |= ImGuiTreeNodeFlags.Selected
    }

    with_id("{Ecs::EcsRaw(eid)}") {
        if (g_force_open_selection && IsInSelectionChain(eid)) {
            SetNextItemOpen(true, ImGuiCond.Always)
        }

        if (is_prefab) {
            PushStyleColor(ImGuiCol.Text, kPrefabColor)
        }
        let opened = tree_node_ex(ENTITY_NODE, (text = node_label, flags = flags))
        if (is_prefab) {
            PopStyleColor(1)
        }

        if (IsItemClicked() && eid != selected_eid) {
            selected_eid = eid
            g_selection_from_row = true
        }
        DrawEntityDragDrop(eid, node_label)
        DrawEntityContextMenu(eid)

        if (g_scroll_to_selection && is_selected) {
            if (!IsItemVisible()) {
                SetScrollHereY(0.5f)
            }
            g_scroll_to_selection = false
        }

        if (opened) {
            var children <- ChildrenOf(eid)
            for (child in children) {
                DrawEntityNode(child, depth + 1)
            }
            tree_pop()
        }
    }
}
