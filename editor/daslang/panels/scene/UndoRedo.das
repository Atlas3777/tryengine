options gen2
options relaxed_assign = false

module UndoRedo shared public

//! Undo/redo history of the editor, over the ECS world.
//!
//! Three operations exist: an edit of one entity's components, a subtree that was created and
//! a subtree that was deleted. Everything is stored as the *typed template text* the scene and
//! prefab layers already speak:
//!
//!  * an edited entity is a one-node plan (`EcsIO::WriteNode`), restored by spawning that plan
//!    into a scratch entity and copying every component onto the real one — the entity keeps
//!    its id, so children, pairs and the selection survive an undo;
//!  * a created or deleted subtree is a whole plan (`Prefab::BuildPrefabTextFromEntity`),
//!    restored by spawning it again and putting the new root back under its parent and into
//!    its sibling slot.
//!
//! Text is the storage because it is the same format a scene is saved with, it carries
//! `string` and `array` fields by value, and it makes an unchanged frame compare equal.

require daslib/linq
require tryengine/ecs/Ecs
require tryengine/ecs/EcsIO
require tryengine/ecs/EcsMacros
require tryengine/inspect/Inspect
require tryengine/core/Log
require tryengine/world/Prefab
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types

//! The saved components of one entity, as a one-node template.
struct public UndoEntityState {
    eid  : EntityId
    text : string
}

enum private UndoKind {
    KindEdit
    KindCreate
    KindDelete
}

struct private UndoOperation {
    kind   : UndoKind
    title  : string
    // KindEdit: the same entity before and after the change.
    before : UndoEntityState
    after  : UndoEntityState
    // KindCreate/KindDelete: the subtree as plan text plus what re-spawning it needs.
    // `eids` is in node order and is rewritten to the new ids after every re-spawn.
    text    : string
    root    : EntityId
    eids    : array<EntityId>
    parent  : EntityId
    sibling : int
    local   : Transform = Transform()
}

//! Entries kept before the oldest is dropped.
let private MAX_HISTORY : int = 64
//! Offset of the n-th paste of the same copy, so a copy is visible where it lands.
let private PASTE_OFFSET : float = 0.5f

var private g_history : array<UndoOperation>
var private g_cursor : int = 0

//! Old entity id -> entity that now plays its role. A restored subtree is a new set of
//! entities, and history recorded before the deletion must still address them.
var private g_alias : table<uint64; EntityId>

var private g_suspended : bool = false

// Scene dirtiness: every operation that changes the authored world bumps the revision, and
// saving records the revision it wrote. A coalesced frame edit (a dragged widget) is a change
// too, which is why the counter is separate from the history cursor.
var private g_edit_revision : uint64 = 0ul
var private g_saved_revision : uint64 = 0ul

def private Touch() {
    g_edit_revision++
}

//! True when the world differs from the last loaded or saved scene. Play/Stop keeps it: the
//! history is reset at the Play boundary, but the authored world is restored unchanged.
def public HasUnsavedChanges() : bool => g_edit_revision != g_saved_revision

//! Called after a scene write (and by scene load/unload): the current world is now the file.
def public MarkSaved() {
    g_saved_revision = g_edit_revision
}

//! Marks a scene edit that deliberately stays out of the undo history (the Material panel's
//! `Apply to selected`, the ProBuilder size field). Such an edit still belongs to the scene.
def public MarkSceneChanged() {
    Touch()
}

// The panel edit and the gizmo drag hold different slots: the panel overwrites its slot every
// frame and must not clobber the snapshot a drag is built on.
var private g_panel_before : UndoEntityState
var private g_panel_eid : EntityId = INVALID_ENTITY_ID
var private g_gesture_before : UndoEntityState
var private g_gesture_eid : EntityId = INVALID_ENTITY_ID

var private g_clipboard_text : string
var private g_clipboard_origin : float3 = float3(0.0f, 0.0f, 0.0f)
var private g_clipboard_pastes : int = 0

def private EntityKey(eid : EntityId) : uint64 {
    return Ecs::EcsRaw(eid)
}

//! The id this entity has now, following the alias chain a restored subtree left behind.
def public ResolveEid(eid : EntityId) : EntityId {
    var current = eid
    for (i in range(32)) {
        if (!key_exists(g_alias, EntityKey(current))) {
            break
        }
        let next = g_alias[EntityKey(current)]
        if (next == current) {
            break
        }
        current = next
    }
    if (!EcsIsAlive(current) && EcsIsAlive(eid)) {
        return eid
    }
    return current
}

def private RegisterAlias(old_eid : EntityId; new_eid : EntityId) {
    if (old_eid == new_eid || old_eid == INVALID_ENTITY_ID) {
        return
    }
    g_alias[EntityKey(old_eid)] = new_eid
}

def private ReadTransform(eid : EntityId) : Transform {
    var value : Transform = Transform()
    EcsTryGet(eid, type<Transform>, value)
    return <- value
}

def private WorldPosition(eid : EntityId) : float3 {
    var world : WorldTransform = WorldTransform()
    if (EcsTryGet(eid, type<WorldTransform>, world)) {
        return world.position
    }
    return ReadTransform(eid).position
}

def private EntityTag(eid : EntityId) : string {
    var tag : Tag = Tag()
    if (EcsTryGet(eid, type<Tag>, tag)) {
        return tag.value
    }
    return ""
}

def private IsEditorCamera(eid : EntityId) : bool {
    return EcsHas(eid, type<EditorCameraTag>)
}

//! The entity and its descendants in depth-first order: a parent before its children.
def private CollectSubtree(eid : EntityId; var order : array<EntityId>) {
    if (!EcsIsAlive(eid)) {
        return
    }
    order |> push(eid)
    for (child in ChildrenOf(eid)) {
        CollectSubtree(child, order)
    }
}

def private RemoveSubtree(root : EntityId) {
    let target = ResolveEid(root)
    if (!EcsIsAlive(target)) {
        return
    }
    var order : array<EntityId>
    CollectSubtree(target, order)
    // Children first: destroying a parent would otherwise leave them orphans one by one.
    var i = length(order) - 1
    while (i >= 0) {
        Ecs::Destroy(order[i])
        i--
    }
    commit()
}

// ---------------------------------------------------------------------------
// Editing one entity
// ---------------------------------------------------------------------------

//! Snapshot of one entity's saved components. The hierarchy and runtime components are not
//! part of it: those are structural and have their own operations.
def public CaptureEntity(eid : EntityId) : UndoEntityState {
    var state : UndoEntityState
    state.eid = eid
    if (!EcsIsAlive(eid)) {
        return <- state
    }
    state.text = EcsIO::WriteNode(eid)
    return <- state
}

def public SameEntityState(a : UndoEntityState; b : UndoEntityState) : bool {
    return a.eid == b.eid && a.text == b.text
}

//! Component names that differ between two snapshots, for the history title.
def private ComponentTitles(before : UndoEntityState; after : UndoEntityState) : string {
    return "Edit"
}

//! Puts the entity back to `state`. The entity keeps its id: a scratch entity is spawned from
//! the snapshot text and every component is copied from it, so children, pairs and selection
//! are untouched. Returns the entity, or INVALID_ENTITY_ID.
def public RestoreEntityState(state : UndoEntityState) : EntityId {
    let eid = ResolveEid(state.eid)
    if (!EcsIsAlive(eid)) {
        return INVALID_ENTITY_ID
    }
    if (empty(state.text)) {
        return eid
    }

    var tpl <- EcsIO::ReadTemplate(state.text)
    if (!empty(EcsIO::TakeReadError())) {
        LogError("undo: the stored entity state could not be read")
        return INVALID_ENTITY_ID
    }
    var ids <- Ecs::SpawnTemplate(tpl)
    if (empty(ids)) {
        return INVALID_ENTITY_ID
    }
    let scratch = ids[0]

    // Components the snapshot does not have are removed first: removals are structural and go
    // through the barrier, copies are value writes and apply immediately.
    for (i in range(length(g_ecs_catalog))) {
        let info & = unsafe(g_ecs_catalog[i])
        // A transient component is never in the text, so it is left alone (the editor camera
        // marker must survive an undo of its transform).
        if (info.transient) continue
        if (info.has(scratch)) continue
        if (info.has(eid)) info.remove(eid)
    }
    commit()

    for (i in range(length(g_ecs_catalog))) {
        let info & = unsafe(g_ecs_catalog[i])
        if (info.transient) continue
        if (!info.has(scratch)) continue
        info.copy(scratch, eid)
        info.write(eid)
    }

    Ecs::Destroy(scratch)
    commit()
    if (EcsIsAlive(eid)) {
        UpdateWorldTransformsFor(eid)
    }
    return eid
}

def public SetSuspended(value : bool) {
    g_suspended = value
    if (value) {
        CancelEdit()
        g_panel_eid = INVALID_ENTITY_ID
    }
}

def public IsSuspended() : bool => g_suspended

def private CanRecord() : bool => !g_suspended

def private ResetState(var state : UndoEntityState) {
    state.eid = INVALID_ENTITY_ID
    state.text = ""
}

def public ClearHistory() {
    g_history |> clear()
    g_cursor = 0
    clear(g_alias)
    ResetState(g_panel_before)
    g_panel_eid = INVALID_ENTITY_ID
    ResetState(g_gesture_before)
    g_gesture_eid = INVALID_ENTITY_ID
}

def public CanUndo() : bool => !g_suspended && g_cursor > 0

def public CanRedo() : bool => !g_suspended && g_cursor < length(g_history)

def public UndoTitle() : string => CanUndo() ? g_history[g_cursor - 1].title : ""

def public RedoTitle() : string => CanRedo() ? g_history[g_cursor].title : ""

def public HistorySize() : int => length(g_history)

def private PushOperation(var op : UndoOperation) {
    Touch()
    if (g_cursor < length(g_history)) {
        g_history |> resize(g_cursor)
    }
    // The operation is filled in place, never copied: it holds an `array<EntityId>`, and an
    // array of the distinct entity handle is not a copyable value.
    let idx = length(g_history)
    g_history |> resize(idx + 1)
    g_history[idx].kind = op.kind
    g_history[idx].title = op.title
    g_history[idx].before <- op.before
    g_history[idx].after <- op.after
    g_history[idx].text = op.text
    g_history[idx].root = op.root
    g_history[idx].eids <- op.eids
    g_history[idx].parent = op.parent
    g_history[idx].sibling = op.sibling
    g_history[idx].local = op.local
    g_cursor = length(g_history)
    if (length(g_history) > MAX_HISTORY) {
        while (length(g_history) > MAX_HISTORY) {
            g_history |> erase(0)
        }
        g_cursor = length(g_history)
    }
}

//! Records one edit of an entity. `coalesce` merges it with the previous edit of the same
//! entity, which is what a continuous widget drag looks like frame by frame.
def public PushEdit(var before : UndoEntityState; var after : UndoEntityState; coalesce : bool) : bool {
    if (!CanRecord() || SameEntityState(before, after)) {
        return false
    }
    var op <- UndoOperation()
    op.kind = UndoKind.KindEdit
    op.title = ComponentTitles(before, after)
    op.before <- before
    op.after <- after
    if (coalesce && g_cursor > 0 && g_cursor == length(g_history) &&
        g_history[g_cursor - 1].kind == UndoKind.KindEdit &&
        g_history[g_cursor - 1].after.eid == before.eid) {
        g_history[g_cursor - 1].after <- after
        // A coalesced drag is still an edit even though the history cursor did not move.
        Touch()
        return true
    }
    PushOperation(op)
    return true
}

//! Starts a discrete edit (a gizmo gesture): the before state is taken now and the operation
//! is pushed by `EndEdit`.
def public BeginEdit(eid : EntityId) {
    if (!CanRecord() || !EcsIsAlive(eid)) {
        return
    }
    g_gesture_before <- CaptureEntity(eid)
    g_gesture_eid = eid
}

def public EndEdit() {
    if (g_gesture_eid == INVALID_ENTITY_ID) {
        return
    }
    var after <- CaptureEntity(g_gesture_eid)
    var before <- g_gesture_before
    PushEdit(before, after, false)
    g_gesture_eid = INVALID_ENTITY_ID
    ResetState(g_gesture_before)
}

def public CancelEdit() {
    g_gesture_eid = INVALID_ENTITY_ID
    ResetState(g_gesture_before)
}

//! Panel edit: the Inspector snapshots the entity once per frame around its body. Widgets
//! write straight into component storage, so the text snapshot is the only way to notice the
//! change; comparing text keeps an unchanged frame from recording anything.
def public BeginPanelEdit(eid : EntityId) {
    if (!CanRecord() || !EcsIsAlive(eid)) {
        g_panel_eid = INVALID_ENTITY_ID
        return
    }
    g_panel_before <- CaptureEntity(eid)
    g_panel_eid = eid
}

def public EndPanelEdit() {
    if (g_panel_eid == INVALID_ENTITY_ID) {
        return
    }
    var after <- CaptureEntity(g_panel_eid)
    var before <- g_panel_before
    PushEdit(before, after, true)
    g_panel_eid = INVALID_ENTITY_ID
    ResetState(g_panel_before)
}

// ---------------------------------------------------------------------------
// Created / deleted subtrees
// ---------------------------------------------------------------------------

//! Records an entity subtree that was just created. The subtree becomes plan text, which is
//! what redo spawns again; the entity keeps its id until it is deleted by an undo.
def public RecordCreated(eid : EntityId; title : string) {
    if (!CanRecord()) {
        return
    }
    let target = ResolveEid(eid)
    if (!EcsIsAlive(target)) {
        return
    }

    var text = Prefab::BuildPrefabTextFromEntity(target, title)
    if (empty(text)) {
        return
    }

    var op <- UndoOperation()
    op.kind = UndoKind.KindCreate
    op.title = title
    op.text = text
    op.root = target
    op.local = ReadTransform(target)
    var order : array<EntityId>
    CollectSubtree(target, order)
    op.eids <- order
    op.parent = ParentOf(target)
    op.sibling = op.parent != ECS_NULL_ENTITY ? ChildIndexIn(op.parent, target) : 0
    PushOperation(op)
}

//! Deletes the entity and its subtree as one undoable operation. False when there is nothing
//! to delete or the entity is editor state.
def public DeleteSubtree(eid : EntityId) : bool {
    if (!CanRecord()) {
        return false
    }
    let target = ResolveEid(eid)
    if (!EcsIsAlive(target)) {
        return false
    }
    if (IsEditorCamera(target)) {
        LogWarn("undo: the editor camera cannot be deleted")
        return false
    }

    let tag = EntityTag(target)
    let title = empty(tag) ? "Delete entity" : "Delete '{tag}'"
    var text = Prefab::BuildPrefabTextFromEntity(target, title)
    if (empty(text)) {
        LogError("undo: entity {Ecs::EcsRaw(target):d} has no state to restore; not deleted")
        return false
    }

    var op <- UndoOperation()
    op.kind = UndoKind.KindDelete
    op.title = title
    op.text = text
    op.root = target
    op.local = ReadTransform(target)
    var order : array<EntityId>
    CollectSubtree(target, order)
    op.eids <- order
    op.parent = ParentOf(target)
    op.sibling = op.parent != ECS_NULL_ENTITY ? ChildIndexIn(op.parent, target) : 0
    PushOperation(op)

    RemoveSubtree(target)
    return true
}

//! Re-creates an operation's subtree from its text, remaps the recorded ids to the new ones
//! and puts the root back under the parent and into the sibling slot it had.
def private SpawnOperationSubtree(var op : UndoOperation) : EntityId {
    var tpl <- EcsIO::ReadTemplate(op.text)
    if (!empty(EcsIO::TakeReadError())) {
        LogError("undo: the stored entity could not be read")
        return INVALID_ENTITY_ID
    }
    var ids <- Ecs::SpawnTemplate(tpl)
    if (empty(ids)) {
        LogError("undo: the stored entity could not be spawned back")
        return INVALID_ENTITY_ID
    }
    let root = ids[0]

    // The text stores the root position rebased to zero (that is how a prefab is written), so
    // the authored local transform is written back before the links are restored.
    if (EcsHas(root, type<Transform>)) {
        EcsSet(root, op.local)
    }

    if (EcsIsAlive(op.parent)) {
        AddChild(op.parent, root)
        if (op.sibling > 0) {
            MoveChild(op.parent, root, op.sibling)
        }
    }
    UpdateWorldTransformsFor(root)

    // Recorded ids -> ids this spawn got, so entries older than the deletion still resolve.
    for (i in range(length(ids))) {
        if (i < length(op.eids)) {
            RegisterAlias(op.eids[i], ids[i])
        }
    }
    op.eids <- ids
    op.root = root
    return root
}

// ---------------------------------------------------------------------------
// Undo / redo
// ---------------------------------------------------------------------------

//! Reverts the last operation and returns the entity the selection should move to, or
//! INVALID_ENTITY_ID when nothing (or an entity that no longer exists) is affected.
def public Undo() : EntityId {
    if (!CanUndo()) {
        return INVALID_ENTITY_ID
    }
    Touch()
    g_cursor--
    unsafe {
        var op & = g_history[g_cursor]
        if (op.kind == UndoKind.KindEdit) {
            return RestoreEntityState(op.before)
        }
        if (op.kind == UndoKind.KindCreate) {
            RemoveSubtree(op.root)
            return INVALID_ENTITY_ID
        }
        return SpawnOperationSubtree(op)
    }
}

//! Re-applies the next operation and returns the entity to select.
def public Redo() : EntityId {
    if (!CanRedo()) {
        return INVALID_ENTITY_ID
    }
    Touch()
    var focus = INVALID_ENTITY_ID
    unsafe {
        var op & = g_history[g_cursor]
        if (op.kind == UndoKind.KindEdit) {
            focus = RestoreEntityState(op.after)
        } elif (op.kind == UndoKind.KindCreate) {
            focus = SpawnOperationSubtree(op)
        } else {
            RemoveSubtree(op.root)
        }
    }
    g_cursor++
    return focus
}

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------

def public HasClipboard() : bool => !empty(g_clipboard_text)

//! Copies the entity subtree to the clipboard, as the same plan text a prefab uses.
def public CopyEntity(eid : EntityId) : bool {
    let target = ResolveEid(eid)
    if (!EcsIsAlive(target)) {
        return false
    }
    var text = Prefab::BuildPrefabTextFromEntity(target, EntityTag(target))
    if (empty(text)) {
        return false
    }
    g_clipboard_text = text
    g_clipboard_origin = WorldPosition(target)
    g_clipboard_pastes = 0
    return true
}

//! Spawns a copy of the clipboard at the copied position and records it as a creation, so one
//! Ctrl+Z removes the paste. Returns the new root, or INVALID_ENTITY_ID.
def public PasteClipboard() : EntityId {
    if (!CanRecord() || empty(g_clipboard_text)) {
        return INVALID_ENTITY_ID
    }

    var tpl <- EcsIO::ReadTemplate(g_clipboard_text)
    if (!empty(EcsIO::TakeReadError())) {
        return INVALID_ENTITY_ID
    }
    var ids <- Ecs::SpawnTemplate(tpl)
    if (empty(ids)) {
        return INVALID_ENTITY_ID
    }
    let root = ids[0]

    // Every paste is shifted a little, so a copy is visible instead of hiding inside its
    // source, and the n-th paste of one copy does not land on the previous one.
    let origin = g_clipboard_origin + float3(PASTE_OFFSET * float(g_clipboard_pastes + 1), 0.0f,
                                             PASTE_OFFSET * float(g_clipboard_pastes + 1))
    g_clipboard_pastes++

    if (EcsHas(root, type<Transform>)) {
        var local := ReadTransform(root)
        local.position = local.position + origin
        EcsSet(root, local)
    }
    UpdateWorldTransformsFor(root)

    RecordCreated(root, "Paste")
    return root
}
