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
// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Profiling
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryengine/world/Prefab
require tryeditor/panels/scene/UndoRedo

var ENTITY_NODE : TreeNodeState

// Prefab instance roots get a blue label so an authored prefab is visible in the tree
// without selecting it: `PrefabInstance` is the runtime marker the spawn writes on the root.
let private kPrefabColor : float4 = float4(0.45f, 0.68f, 1.0f, 1.0f)

// A context-menu action mutates the world (and changes archetypes), so it is deferred until
// the root query walk below is over; applying it inside `DrawEntityNode` would move the row
// the query is still reading.
var private g_context_action : string = ""
var private g_context_eid : EntityId = INVALID_ENTITY_ID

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

def private IsEntityEditable(eid : EntityId) : bool {
    return EcsIsAlive(eid) && !EcsHas(eid, type<EditorCameraTag>) && !UndoRedo::IsSuspended()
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
    window(BASICS_WIN, (text = "HierarchyDas", closable = false, flags = ImGuiWindowFlags.None)) {
        if (button(BT_GO, (text = "+ New Entity"))) {
            let new_eid = Spawn()
            EcsSet(new_eid, Tag(value = "New Entity"))
            ApplyEntityTransform(new_eid, float3(0.0f, 0.0f, 0.0f),
                                 float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
            selected_eid = new_eid
            UndoRedo::RecordCreated(new_eid, "New entity")
        }
        separator()

        if (IsMouseClicked(ImGuiMouseButton.Left) && IsWindowHovered() && !IsAnyItemHovered()) {
            selected_eid = INVALID_ENTITY_ID
        }

        UpdateSelectionReveal()

        // The hierarchy is the built-in `ChildOf`: a root is an entity without a parent, and
        // the children of a node are in sibling order. Nothing here keeps links of its own.
        query() $(eid : EntityId) {
            if (ParentOf(eid) != ECS_NULL_ENTITY) {
                return
            }
            DrawEntityNode(eid, 0)
        }

        // One-shot: if the selection was not drawn (dead entity, collapsed window), do not
        // keep the force/scroll request alive for the next frame.
        g_force_open_selection = false
        g_scroll_to_selection = false

        ApplyContextAction()
    }
}

def DrawEntityNode(eid : EntityId; depth : int) {
    if (depth > 1024 || !EcsIsAlive(eid)) {
        return
    }

    var node_label = "Entity [{Ecs::EcsRaw(eid)}]"
    var tag : Tag = Tag()
    if (EcsTryGet(eid, type<Tag>, tag) && !empty(tag.value)) {
        node_label = tag.value
    }

    // Only the cheap leaf question is asked while the row is collapsed: `ChildrenOf` builds
    // and sorts an array per node, and a large subtree is what made expanding a branch hitch.
    let has_children = HasChildren(eid)
    let is_selected = (eid == selected_eid)
    let is_prefab = EcsHas(eid, type<PrefabInstance>)

    // A plain click toggles the node as well as selecting it. `OpenOnArrow` used to swallow
    // label clicks, so an already-selected branch needed a second click on the arrow; the
    // auto-reveal of a freshly selected entity then opened it one frame later and looked
    // like a lag.
    var flags = ImGuiTreeNodeFlags.SpanAvailWidth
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

        if (IsItemClicked()) {
            selected_eid = eid
        }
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
