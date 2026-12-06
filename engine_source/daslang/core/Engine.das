options gen2
options relaxed_assign = false
options gc = true
options persistent_heap
options intern_strings

module Engine shared public

require tryengine/core/AsyncTaskManager
require tryengine/ecs/Ecs
require tryengine/core/Input
require tryengine/core/Profiling
require daslib/just_in_time
require tryengine/core/Time
require tryengine/ecs/TransformSystem

// A zone around the tick: tick_async_tasks finishes hot-reload work for scripts, and one
// frame in a long run can cost hundreds of milliseconds. Without a name that time hangs on
// the frame root and reads as "no idea where it went".
[export, profile]
def EngineUpdate() {
    // The frame's dt is read here and nowhere else; every clock derives from it, so all
    // systems see the same frame and no caller passes dt around. Physics is stepped by the
    // game's fixed loop, not here.
    TimeTick()
    tick_async_tasks()
    UpdateWorldTransforms()
}

//! Garbage-collection boundary for a host whose program declares `options gc`.
//! The ECS keeps every das-managed value where the collector already sees it: a POD component
//! lives in archetype bytes and owns nothing, while a string/array component and a non-POD
//! script field live in a typed table of the declaring module. There is nothing to root by
//! hand — the old DECS heap stored those values in raw archetype memory and needed a per-frame
//! root walk. Call this from the frame loop between script calls, never from inside a query.
[export, no_jit]
def EngineCollectGarbage() {
    unsafe { heap_collect_if_needed() }
}

[export]
def EngineStart() {
    TimeInit()
    SetInputSource()
}
