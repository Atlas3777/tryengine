options gen2
options relaxed_assign = false

module PrefabAuthoring shared public

// Prefab authoring actions that start from the edited scene, not from a prefab document:
// "Save Selection as Prefab". They live outside the inspector so the inspector stays a
// read-only view of the selected prefab.

require imgui/imgui_file_dialog
require strings
require daslib/async_boost

require tryengine/core/AsyncTaskManager
require tryengine/ecs/Ecs
require tryengine/core/Log
require tryengine/content/Content
require tryengine/world/Prefab
require tryengine/core/Profiling
require tryengine/ecs/Types

require tryeditor/core/EditorActions
require tryeditor/core/AssetAuthoring
require tryeditor/panels/scene/Hierarchy

var private g_save_selection_eid : EntityId = INVALID_ENTITY_ID

def private SelectedEntityName() : string {
    if (!EcsIsAlive(selected_eid)) {
        return ""
    }
    var entity_name : Name = Name()
    EcsTryGet(selected_eid, type<Name>, entity_name)
    return entity_name.value
}

def private SanitizePrefabName(name : string) : string {
    var result = replace(name, " ", "_")
    result = replace(result, "/", "_")
    result = replace(result, "\\", "_")
    if (empty(result)) {
        return "prefab"
    }
    return result
}

[async]
def private SaveSelectionAsync(eid : EntityId; path : string) : void {
    let saved : bool <- await(Prefab::SavePrefabFromEntity(eid, path))
    if (saved) {
        // The prefab already registered its path; the editor inserts its tree node now, so a
        // new file is visible without a full rescan.
        let canonical = Content::ResolvePath(DocumentKind.Prefab, path)
        AssetAuthoring::RegisterCreatedAsset(canonical)
        LogInfo("prefab saved to '{path}'")
    } else {
        LogError("failed to save prefab to '{path}'")
    }
}

//! Opens a save dialog for the current selection and writes it as a pre-order prefab.
def public SaveSelectionAsPrefab() {
    if (selected_eid == INVALID_ENTITY_ID) {
        LogWarn("select an entity before saving a prefab")
        return
    }

    g_save_selection_eid = selected_eid
    let default_name = "{SanitizePrefabName(SelectedEntityName())}.prefab"
    open_editor_file_dialog(
        FileDialogConfig(
            title = "Save Selection as Prefab",
            mode = FileDialogMode.save,
            default_name = default_name,
            start_dir = "game/content",
            filters <- file_filters("Prefab Files|prefab|All Files|")
        ),
        @(path : string; ctx : string) : void {
            if (g_save_selection_eid != INVALID_ENTITY_ID) {
                StartTask(SaveSelectionAsync(g_save_selection_eid, path))
            }
        }
    )
}
