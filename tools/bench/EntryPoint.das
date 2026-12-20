options gen2
options gc = true
options persistent_heap
options intern_strings
options relaxed_assign = false
options rtti = true

//! The benchmark host script.
//!
//! `bench` compiles this file from disk and calls `BenchStart` once, then `BenchUpdate` every
//! frame. The host loads the scene named by `TRY_BENCH_SCENE` through the same loader and
//! `Scene::Load` path the game and the editor use, then drives the same frame loop: physics on
//! its fixed clock, scheduled events, scripts, world transforms, procedural geometry and terrain.
//!
//! What to measure is the scene itself. The `Benchmark` script attached to an entity in the
//! editor starts the measurement window from its `[on_attach]`; this host only discovers it
//! after the load and refuses to run a scene that has no trigger. The scene may contain any
//! component or script the editor can save, because the game program is compiled into this
//! host just as it is into the editor.

require daslib/env_registry
require math
require tryengine/content/Assets
require tryengine/content/Content
require tryengine/content/Loader
require tryengine/core/AsyncTaskManager
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/Schedule
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Procedural
require tryengine/render/Render
require tryengine/world/Scene
require tryengine/world/Terrain
require bench/BenchRunner
require game/Game

let private kDefaultScene : string = "game/content/bench.scene"

var private g_scene : string
var private g_loading : bool
var private g_loaded : bool
var private g_failed : bool

def private OnSceneLoaded() {
    g_loading = false
    if (!Scene::LoadPath(g_scene)) {
        LogError(LogCategory.Script, "benchmark: scene '{g_scene}' failed to apply")
        g_failed = true
        RequestQuit()
        return
    }
    g_loaded = true
    // Create the runtime state of the components before the trigger is polled for the first
    // time: a terrain must have its chunk states before `IsSettled` can hold the capture back.
    UpdateWorldTransforms()
    Procedural::Update()
    Terrain::Update(false)
    LogInfo(LogCategory.Script, "benchmark scene: {Scene::GetScenePath()}")
    if (!BenchRunner::IsAttached()) {
        let scene_path = Scene::GetScenePath()
        LogError(LogCategory.Script, "benchmark: scene '{scene_path}' has no Benchmark script; add the Benchmark component in the editor")
        g_failed = true
        RequestQuit()
    }
}

//! Called once when the script context is ready.
[export]
def BenchStart() {
    BenchRunner::EnableHost()
    Physics::ResetFixedClock()
    g_scene = env_value_of("TRY_BENCH_SCENE")
    if (empty(g_scene)) {
        g_scene = kDefaultScene
    }
    g_scene = Content::ResolvePath(Content::DocumentKind.Scene, g_scene)
    let scene_id = Assets::RegisterPath(g_scene)
    if (scene_id == 0ul) {
        LogError(LogCategory.Script, "benchmark: scene '{g_scene}' is not a readable scene document")
        g_failed = true
        RequestQuit()
        return
    }
    var request <- LoaderRequest()
    request.AddDocument(Content::DocumentKind.Scene, scene_id)
    g_loading = true
    StartTask(Loader::Load(request, @@OnSceneLoaded))
}

//! Called once per rendered frame, before the frame's render.
[export]
def BenchUpdate() {
    if (g_failed || !g_loaded) {
        if (g_loading && Loader::IsFailed()) {
            let load_error = Loader::Error()
            LogError(LogCategory.Script, "benchmark: scene load failed: {load_error}")
            g_loading = false
            g_failed = true
            RequestQuit()
        }
        return
    }
    if (BenchRunner::FrameBegin()) {
        return
    }

    let steps = BenchRunner::StepsPerFrame()
    if (steps > 0) {
        // Fixed mode: one rendered frame is `steps` simulation ticks. The physics clock is not
        // advanced, so every run performs the same number of ticks per frame on any machine.
        for (i in range(steps)) {
            SnapshotPrevWorldTransforms()
            Schedule::Tick(Physics::kFixedStep)
            Physics::Step()
            Ecs::DispatchScripts()
            UpdateWorldTransforms()
        }
        UpdateRenderTransforms(1.0f)
    } else {
        // The game's loop: the accumulator takes the real frame delta, so physics advances by
        // `kFixedStep` whatever the frame rate is, and a slow frame gets more steps.
        UpdateWorldTransforms()
        Physics::BeginFixedFrame()
        while (Physics::NextFixedStep()) {
            SnapshotPrevWorldTransforms()
            Schedule::Tick(Physics::kFixedStep)
            Physics::Step()
            Ecs::DispatchScripts()
            UpdateWorldTransforms()
        }
        Physics::EndFixedFrame()
        UpdateRenderTransforms(Physics::FixedAlpha())
    }
    Procedural::Update()
    Terrain::Update(false)
    BenchRunner::FrameEnd()
}
