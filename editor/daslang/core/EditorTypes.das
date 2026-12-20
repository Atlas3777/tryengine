options gen2
options relaxed_assign = false

module EditorTypes shared public

//! Editor-only components. The editor viewport camera is editor state, not scene content: it
//! carries this marker instead of `MainCameraTag`, so the engine's game camera query never
//! sees it, and the editor registers a scene root filter to keep the entity out of saves.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

[Component(hidden, transient)]
struct EditorCameraTag {
    //! Flight speed in units per second. The editor's Mover changes it with the mouse wheel and
    //! scales it while Shift/Ctrl is held; it is editor state, so it is transient like the tag.
    speed : float = 3.0f
}
