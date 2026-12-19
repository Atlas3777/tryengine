options gen2
options gc = true
options persistent_heap
options intern_strings
options relaxed_assign = false
options rtti = true

//! The benchmark host script. The `bench` app compiles this file from disk and calls the same
//! entry points as a game: `GameStart` once, `GameUpdate` every frame.
//!
//! Real time is the default, because the question is what a player sees: physics advances on
//! its own fixed clock (as many `kFixedStep` steps as the frame delta allows, capped) while the
//! frame loop renders as fast as the machine can with vsync off — the game's loop. The window is
//! wall-clock seconds, so a 20 s run takes 20 s and the frame count is whatever the machine
//! managed. The render pose is interpolated between the last two steps by `FixedAlpha`, which is
//! how a 60 Hz simulation looks smooth on a 350 Hz display.
//!
//! `TRY_BENCH_FRAMES > 0` switches to the fixed mode: one frame is `steps` simulation steps and
//! the window is counted in frames. Nothing on screen matches the player's speed there — a fast
//! machine plays it fast-forward — but every run does exactly the same work, which is what A/B
//! comparison, the frame log and `--video` need.
//!
//! In both modes the scene is a function of simulation steps, never of frame time: the spawn
//! schedule, the camera path and the pile's shape at step N are the same on every machine.

require math
require daslib/math_boost
require tryengine/core/Engine
require tryengine/core/Input
require tryengine/core/Log
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/Ecs
require tryengine/ecs/Interpolation
require tryengine/ecs/TransformSystem
require tryengine/physics/Physics
require tryengine/render/Render
require tryengine/ui/Ui
require bench/BenchConfig
require bench/BenchSnow
require bench/BenchSpline
require bench/BenchTerrain
require bench/BenchWorld
require tryengine/world/Terrain
require tryengine/world/TerrainPhysics

let private kGroundHalf : float = 60.0
//! The pool: walls high enough to hold a first layer or two, so the pile spills over the rim
//! during the run instead of only filling up. Bodies are dropped from `kDropHeight`.
let private kBasinHeight : float = 1.6
let private kDropHeight : float = 9.0

var private g_config = BenchConfig()
var private g_camera : EntityId
var private g_path : SplinePath
//! Simulation steps since the scene exists, and frames rendered while the capture is open.
var private g_step : int
var private g_frame : int
var private g_measured : int
//! Simulation step the measured window started at: the camera's loop is counted from here, so
//! the measured frames cover exactly one path loop whatever the warmup was.
var private g_capture_step : int
var private g_capturing : bool
var private g_built : bool
//! Wall clock (seconds since `TimeInit`) when the scene became ready and when the window opened.
var private g_ready_at : double
var private g_capture_at : double

//! Where the camera looks: the middle of the pile, a little above the ground.
let private kTarget : float3 = float3(0.0, 0.0, 2.5)
//! The target this run actually uses. The compass cameras replace it once in `BuildScene`,
//! and every frame must look at the same point or the camera would snap back to the pile.
var private g_look_target : float3 = kTarget

[export]
def GameStart() {
    g_config = BenchConfig::Parse()
    LogInfo(LogCategory.Script, "benchmark {BenchConfig::Describe(g_config)}")
    if (g_config.terrain) {
        // The terrain camera ring is high above the 200 m square so the whole surface is in view.
        g_path <- BenchTerrain::CameraPath(g_config.terrain_height_scale)
    } elif (g_config.snow) {
        // The snow look-dev camera follows the valley at a few metres of clearance; the basin
        // path would cut through the heights. The start is in the south-west, so the low sun
        // lights the snow from behind the viewer instead of flaring straight into the lens.
        g_path <- BenchSnow::CameraPath(3.927f)
    } else {
        g_path <- BenchSpline::Ring(float3(0.0, 0.0, 0.0), 22.0, 10.0, 6)
    }
}

def private BuildScene() {
    if (g_config.terrain) {
        BenchTerrain::Build(float2(g_config.terrain_size, g_config.terrain_size), g_config.terrain_height_scale,
                            g_config.terrain_height_offset, g_config.terrain_chunk, uint(g_config.terrain_cells),
                            uint(g_config.terrain_lods), g_config.terrain_near, g_config.terrain_skirt,
                            g_config.terrain_snow_depth,
                            float2(g_config.terrain_snow_wind_x, g_config.terrain_snow_wind_y),
                            g_config.terrain_snow_strength, g_config.terrain_snow_generated,
                            g_config.terrain_snow_seed)
    } else {
        BenchWorld::BuildGround(kGroundHalf)
        // The basin fills itself while the run goes; lights and the sun are knobs on top of it, so a
        // run differs from another only by what the command line asked for.
        BenchWorld::BuildBasin(float3(0.0, 0.0, 0.0), g_config.basin, kBasinHeight)
        BenchWorld::BuildPointLights(float3(0.0, 0.0, 0.0), g_config.lights)
    }
    if (g_config.sun) {
        BenchWorld::BuildSun(g_config.shadows, g_config.sun_time)
    }
    BenchWorld::BuildSky(g_config.aurora, g_config.overcast, g_config.clouds)
    BenchWorld::BuildSettings(g_config.exposure, g_config.ssao, g_config.csm, g_config.bloom,
                              g_config.bloom_intensity, g_config.bloom_threshold)

    let start = BenchSpline::Sample(g_path, 0.0)
    // The compass cameras stand where `fixed` does and look at that side of the sky, so a run
    // can put the sun or the aurora in frame without moving the path the other modes measure.
    let look_at = start + SkyLookOffset(g_config.camera)
    let height_offset = float3(0.0, 0.0, g_config.camera_height)
    g_look_target = length(look_at - start) > 0.0 ? look_at + height_offset : kTarget + height_offset
    let camera_position = start + height_offset
    g_camera = BenchWorld::BuildCamera(camera_position, BenchSpline::LookRotation(camera_position, g_look_target))
    g_built = true
    LogInfo(LogCategory.Script, "benchmark scene: {BenchConfig::DescribeScene(g_config)}")
}

//! The snow look-dev scene: the generated valley plus the same sky/sun/settings the basin uses.
//! There is no ground plane, no basin and no point lights, so the frame is the snow, the sun
//! and the atmosphere.
def private BuildSnowScene() {
    if (g_config.sun) {
        BenchWorld::BuildSun(g_config.shadows, g_config.sun_time)
    }
    BenchWorld::BuildSky(g_config.aurora, g_config.overcast, g_config.clouds)
    BenchWorld::BuildSettings(g_config.exposure, g_config.ssao, g_config.csm, g_config.bloom,
                              g_config.bloom_intensity, g_config.bloom_threshold)

    let start = BenchSpline::Sample(g_path, 0.0)
    let look_at = start + SkyLookOffset(g_config.camera)
    let height_offset = float3(0.0, 0.0, g_config.camera_height)
    let snow_target = float3(0.0, 0.0, BenchSnow::HeightAt(0.0f, 0.0f) + 0.4f)
    g_look_target = length(look_at - start) > 0.0 ? look_at + height_offset : snow_target + height_offset
    let camera_position = start + height_offset
    g_camera = BenchWorld::BuildCamera(camera_position, BenchSpline::LookRotation(camera_position, g_look_target))
    g_built = true
    LogInfo(LogCategory.Script, "benchmark scene: {BenchConfig::DescribeScene(g_config)}")
}

def private IsFixedFrames() : bool => g_config.frames > 0

//! Simulation steps the camera spline spans: one loop covers the whole measured window, so a
//! quick run and a long one exercise the same path.
def private SceneSteps() : int {
    if (IsFixedFrames()) {
        return max(1, g_config.frames * g_config.steps)
    }
    return max(1, int(g_config.seconds * 60.0))
}

//! Camera position for a simulation step. `fixed` keeps the first spline point, so a run can
//! measure the frame without the shadow-ray and culling noise a moving camera brings.
//!
//! The step is fractional because the frame draws the pose between the last two ticks: a
//! camera driven by the integer step alone would jump at 60 Hz while the objects around it
//! moved smoothly, which reads as the whole picture stuttering.
def private CameraAt(step : float) : float3 {
    let height_offset = float3(0.0, 0.0, g_config.camera_height)
    if (g_config.camera == "fixed" || SkyLookOffset(g_config.camera) != float3(0.0, 0.0, 0.0)) {
        return BenchSpline::Sample(g_path, 0.0) + height_offset
    }
    return BenchSpline::Sample(g_path, step / float(SceneSteps())) + height_offset
}

//! Where a compass camera looks, relative to its position. The vector is not normalized: an
//! empty one means "the orbit/fixed mode keeps looking at the pile".
def private SkyLookOffset(camera : string) : float3 {
    if (camera == "north") {
        return float3(0.0, 1.0, 0.35)
    }
    if (camera == "south") {
        return float3(0.0, -1.0, 0.35)
    }
    if (camera == "east") {
        return float3(1.0, 0.0, 0.35)
    }
    if (camera == "west") {
        return float3(-1.0, 0.0, 0.35)
    }
    if (camera == "down") {
        return float3(0.0, 0.0, -1.0)
    }
    return float3(0.0, 0.0, 0.0)
}

//! One simulation step: spawn what is due at this scene time, then advance the world. The spawn
//! ordinal is the body count, so step N drops exactly the same bodies everywhere.
def private DoStep() {
    let remaining = (g_config.snow || g_config.terrain) ? 0 : max(0, g_config.bodies - BenchWorld::PoolCount())
    for (i in range(min(g_config.spawn, remaining))) {
        BenchWorld::SpawnPoolBody(BenchWorld::PoolCount(), g_config.basin, kDropHeight)
    }
    Physics::Step()
    g_step += 1
}

[export, profile]
def GameUpdate() {
    // Assets stream in on the frames before the scene exists; the run clock starts after them.
    if (!g_built) {
        if (g_config.snow) {
            if (!BenchSnow::Build()) {
                return
            }
            BuildSnowScene()
        } else {
            if (!BenchWorld::Prepare()) {
                return
            }
            BuildScene()
        }
        g_ready_at = TimeTotal(root_clock)
        return
    }

    let now = TimeTotal(root_clock)
    if (!g_capturing) {
        var warmed = false
        if (IsFixedFrames()) {
            warmed = g_frame >= g_config.warmup
        } else {
            warmed = float(now - g_ready_at) >= g_config.warmup_s
        }
        if (g_config.terrain && !Terrain::IsSettled()) {
            // Wait for the complete chunk set: the per-frame build budget would otherwise let
            // the capture start while distant chunks are still being generated.
            warmed = false
        }
        if (warmed) {
            ProfileStartCapture(uint64(g_config.capture_mb) * 1024ul * 1024ul)
            g_capturing = true
            g_capture_at = now
            g_capture_step = g_step
            LogInfo(LogCategory.Script, "benchmark capture started at frame {g_frame}")
        }
    } else {
        var over = false
        if (IsFixedFrames()) {
            over = g_measured >= g_config.frames
        } else {
            over = float(now - g_capture_at) >= g_config.seconds
        }
        if (over) {
            ProfileStopCapture()
            LogInfo(LogCategory.Script, "benchmark done: {g_measured} frames in {float(now - g_capture_at)} s")
            RequestQuit()
            return
        }
    }

    // The frame starts from the composed pose: `UpdateRenderTransforms` left last frame's blend
    // in `WorldTransform`, and the snapshot inside the fixed loop must capture the logical pose
    // of the previous tick, not that blend.
    UpdateWorldTransforms()
    // Every tick remembers the pose it is about to replace, then composes the new one: the two
    // endpoints of the render interpolation are a logical step apart whatever the frame rate.
    if (IsFixedFrames()) {
        for (i in range(g_config.steps)) {
            SnapshotPrevWorldTransforms()
            DoStep()
            UpdateWorldTransforms()
        }
    } else {
        // The game's loop: the accumulator takes the real frame delta, so physics advances by
        // `kFixedStep` whatever the frame rate is, and a slow frame gets more steps.
        Physics::BeginFixedFrame()
        while (Physics::NextFixedStep()) {
            SnapshotPrevWorldTransforms()
            DoStep()
            UpdateWorldTransforms()
        }
        Physics::EndFixedFrame()
    }

    // Draw the pose between the last two steps, blended by the fraction of the step already
    // elapsed: six display frames then show one 60 Hz step smoothly instead of six duplicates.
    // The fixed mode never runs the clock, so its alpha stays 0. Until the capture opens the
    // camera stands at the first point of the path, so nothing jumps when it starts.
    let alpha = Physics::FixedAlpha()
    let cam_step = g_capturing ? max(0.0f, float(g_step - g_capture_step) - 1.0f + alpha) : 0.0f
    UpdateRenderTransforms(alpha)
    // The camera is placed after the blend and is not part of it: its position already follows
    // the interpolated time `step - 1 + alpha`, so blending it again would move it by the frame
    // fraction twice and shake it — hardest where the path moves fastest, which is the vertical
    // arc of this one. Only the camera's own subtree is composed here, or the pass would
    // recompose the bodies and drop their blend.
    let position = CameraAt(cam_step)
    BenchWorld::MoveCamera(g_camera, position, BenchSpline::LookRotation(position, g_look_target))
    UpdateWorldTransformsFor(g_camera)
    if (g_config.terrain) {
        Terrain::Update(false)
    }
    g_frame += 1
    if (g_capturing) {
        g_measured += 1
    }
}
