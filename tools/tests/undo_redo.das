options gen2
options relaxed_assign = false

//! Undo/redo history on the ECS world: a component edit restores the entity in place, a
//! deleted subtree comes back with new ids that earlier history still resolves, and the
//! clipboard is a template like everything else.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryeditor/panels/scene/UndoRedo

var g_failures : int

// The material panel owns the document format and registers a restore hook; the test replaces
// it with this recorder to check what the history writes back.
var g_asset_text = ""

def FakeAssetRestore(guid : uint64; path : string; text : string) : bool {
    g_asset_text = text
    return true
}

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private SpawnAt(name : string; pos : float3) : EntityId {
    let eid = Spawn()
    EcsSet(eid, Name(value = name))
    ApplyEntityTransform(eid, pos, float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    return eid
}

[export]
def main() : int {
    UndoRedo::ClearHistory()
    UndoRedo::MarkSaved()
    Check(!UndoRedo::HasUnsavedChanges(), "a saved scene starts clean")

    // --- a component edit is restored in place: the entity keeps its id ---
    let eid = SpawnAt("box", float3(0.0f, 0.0f, 0.0f))
    var before <- UndoRedo::CaptureEntity(eid)
    var moved := EcsGet(eid, type<Transform>)
    moved.position = float3(1.0f, 2.0f, 3.0f)
    EcsSet(eid, moved)
    var after <- UndoRedo::CaptureEntity(eid)
    Check(!UndoRedo::SameEntityState(before, after), "an edit changes the snapshot")
    Check(UndoRedo::PushEdit(before, after, false), "the edit is recorded")
    Check(UndoRedo::CanUndo(), "the history can undo")
    Check(UndoRedo::HasUnsavedChanges(), "an edit marks the scene dirty")
    UndoRedo::MarkSaved()
    Check(!UndoRedo::HasUnsavedChanges(), "saving clears the dirty marker")

    Check(UndoRedo::Undo() == eid, "undo returns the edited entity")
    Check(EcsGet(eid, type<Transform>).position == float3(0.0f, 0.0f, 0.0f), "undo restores the value")
    Check(UndoRedo::Redo() == eid, "redo returns the edited entity")
    Check(EcsGet(eid, type<Transform>).position == float3(1.0f, 2.0f, 3.0f), "redo re-applies the value")

    // --- a gesture is one step ---
    UndoRedo::ClearHistory()
    UndoRedo::BeginEdit(eid)
    var dragged := EcsGet(eid, type<Transform>)
    dragged.position = float3(5.0f, 0.0f, 0.0f)
    EcsSet(eid, dragged)
    UndoRedo::EndEdit()
    Check(UndoRedo::HistorySize() == 1, "a gesture records one step")
    UndoRedo::Undo()
    Check(EcsGet(eid, type<Transform>).position == float3(1.0f, 2.0f, 3.0f), "undo reverts the gesture")

    // --- a panel gesture is recorded on release, one step for the whole drag ---
    UndoRedo::ClearHistory()
    UndoRedo::BeginPanelEdit(eid, false)
    UndoRedo::EndPanelEdit(false)
    Check(UndoRedo::HistorySize() == 0, "an unchanged panel frame records nothing")

    UndoRedo::BeginPanelEdit(eid, false)
    var held := EcsGet(eid, type<Transform>)
    held.position = float3(2.0f, 0.0f, 0.0f)
    EcsSet(eid, held)
    UndoRedo::EndPanelEdit(true)
    for (i in range(3)) {
        UndoRedo::BeginPanelEdit(eid, true)
        held = EcsGet(eid, type<Transform>)
        held.position = float3(float(i) + 3.0f, 0.0f, 0.0f)
        EcsSet(eid, held)
        UndoRedo::EndPanelEdit(true)
    }
    Check(UndoRedo::HistorySize() == 0, "a held value records nothing")
    UndoRedo::BeginPanelEdit(eid, true)
    UndoRedo::EndPanelEdit(false)
    Check(UndoRedo::HistorySize() == 1, "the release records one step for the whole drag")
    UndoRedo::Undo()
    Check(EcsGet(eid, type<Transform>).position == float3(1.0f, 2.0f, 3.0f),
          "the step starts at the value the drag began with")
    UndoRedo::Redo()

    // A second release is a second step: the history does not merge it into the previous one.
    UndoRedo::BeginPanelEdit(eid, false)
    held = EcsGet(eid, type<Transform>)
    held.position = float3(7.0f, 0.0f, 0.0f)
    EcsSet(eid, held)
    UndoRedo::EndPanelEdit(false)
    Check(UndoRedo::HistorySize() == 2, "each release is its own step")
    UndoRedo::Undo()
    Check(EcsGet(eid, type<Transform>).position == float3(5.0f, 0.0f, 0.0f), "undo takes back the last release")

    // --- deleting a subtree and restoring it ---
    UndoRedo::ClearHistory()
    let tree_root = SpawnAt("tree", float3(0.0f, 0.0f, 0.0f))
    let tree_child = SpawnAt("leaf", float3(0.0f, 0.0f, 2.0f))
    AddChild(tree_root, tree_child)
    UndoRedo::RecordCreated(tree_root, "Create tree")

    Check(UndoRedo::DeleteSubtree(tree_root), "the subtree is deleted")
    Check(!EcsIsAlive(tree_root) && !EcsIsAlive(tree_child), "the whole subtree is gone")

    let restored = UndoRedo::Undo()
    Check(restored != INVALID_ENTITY_ID, "undo brings the subtree back")
    Check(EcsIsAlive(restored), "the restored root is alive")
    let resolved_child = UndoRedo::ResolveEid(tree_child)
    Check(EcsIsAlive(resolved_child), "an id recorded before the deletion resolves to the new entity")
    Check(ParentOf(resolved_child) == restored, "the restored hierarchy is whole")
    Check(EcsGet(resolved_child, type<Name>).value == "leaf", "the restored child keeps its data")

    Check(UndoRedo::Redo() == INVALID_ENTITY_ID, "redo of a delete removes the subtree again")
    Check(!EcsIsAlive(resolved_child), "the re-done delete removed the child")

    // --- clipboard ---
    UndoRedo::ClearHistory()
    let source = SpawnAt("source", float3(3.0f, 0.0f, 0.0f))
    Check(UndoRedo::CopyEntity(source), "an entity is copied")
    Check(UndoRedo::HasClipboard(), "the clipboard is not empty")
    let pasted = UndoRedo::PasteClipboard()
    Check(pasted != INVALID_ENTITY_ID && EcsIsAlive(pasted), "a paste spawns an entity")
    Check(pasted != source, "the paste is a new entity")
    Check(EcsGet(pasted, type<Name>).value == "source", "the paste keeps the data")
    UndoRedo::Undo()
    Check(!EcsIsAlive(pasted), "one undo removes the paste")

    // --- a hierarchy move is one undoable step ---
    UndoRedo::ClearHistory()
    let parent_a = SpawnAt("parent a", float3(0.0f, 0.0f, 0.0f))
    let parent_b = SpawnAt("parent b", float3(5.0f, 0.0f, 0.0f))
    let moved_eid = SpawnAt("moved", float3(0.0f, 0.0f, 0.0f))
    AddChild(parent_a, moved_eid)
    let old_parent = ParentOf(moved_eid)
    let old_sibling = ChildIndexIn(old_parent, moved_eid)
    AddChild(parent_b, moved_eid)
    Check(UndoRedo::RecordReparent(moved_eid, old_parent, old_sibling, parent_b, ChildIndexIn(parent_b, moved_eid)),
        "a reparent is recorded")
    Check(EcsIsAlive(moved_eid) && ParentOf(moved_eid) == parent_b, "the child moved under the new parent")
    Check(UndoRedo::Undo() == moved_eid, "undo returns the moved entity")
    Check(ParentOf(moved_eid) == parent_a, "undo puts the child back under the old parent")
    UndoRedo::Redo()
    Check(ParentOf(moved_eid) == parent_b, "redo moves the child again")

    // --- detaching to the scene root is reversible ---
    UndoRedo::ClearHistory()
    let detach_parent = ParentOf(moved_eid)
    let detach_sibling = ChildIndexIn(detach_parent, moved_eid)
    RemoveChild(detach_parent, moved_eid)
    Check(ParentOf(moved_eid) == ECS_NULL_ENTITY, "the child was detached")
    Check(UndoRedo::RecordReparent(moved_eid, detach_parent, detach_sibling, ECS_NULL_ENTITY, 0),
        "detaching to the root is recorded")
    UndoRedo::Undo()
    Check(ParentOf(moved_eid) == detach_parent, "undo re-attaches a detached root")

    // --- an asset edit restores the document through the registered hook ---
    UndoRedo::ClearHistory()
    UndoRedo::MarkSaved()
    UndoRedo::SetAssetRestoreHook(@@FakeAssetRestore)
    Check(UndoRedo::PushAssetEdit(42ul, "game/data/materials/test.mat", "before: string = \"a\"",
                                  "after: string = \"b\"", false), "an asset edit is recorded")
    Check(!UndoRedo::HasUnsavedChanges(), "an asset edit does not mark the scene dirty")
    UndoRedo::Undo()
    Check(g_asset_text == "before: string = \"a\"", "undo writes the stored document back")
    UndoRedo::Redo()
    Check(g_asset_text == "after: string = \"b\"", "redo writes the edited document back")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
