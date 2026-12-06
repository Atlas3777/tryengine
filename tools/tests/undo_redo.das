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

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private SpawnAt(name : string; pos : float3) : EntityId {
    let eid = Spawn()
    EcsSet(eid, Tag(value = name))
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
    Check(EcsGet(resolved_child, type<Tag>).value == "leaf", "the restored child keeps its data")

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
    Check(EcsGet(pasted, type<Tag>).value == "source", "the paste keeps the data")
    UndoRedo::Undo()
    Check(!EcsIsAlive(pasted), "one undo removes the paste")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
