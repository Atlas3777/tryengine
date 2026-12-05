options gen2
options relaxed_assign = false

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
require tryeditor/panels/scene/UndoRedo

var ENTITY_NODE : TreeNodeState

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

    var children <- ChildrenOf(eid)
    let has_children = !empty(children)
    let is_selected = (eid == selected_eid)

    var flags = ImGuiTreeNodeFlags.OpenOnArrow | ImGuiTreeNodeFlags.SpanAvailWidth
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

        let opened = tree_node_ex(ENTITY_NODE, (text = node_label, flags = flags))

        if (IsItemClicked()) {
            selected_eid = eid
        }

        if (g_scroll_to_selection && is_selected) {
            if (!IsItemVisible()) {
                SetScrollHereY(0.5f)
            }
            g_scroll_to_selection = false
        }

        if (opened) {
            for (child in children) {
                DrawEntityNode(child, depth + 1)
            }
            tree_pop()
        }
    }
}
