options gen2
options relaxed_assign = false

module BenchConfig shared public

//! One benchmark run, described by environment variables so the shell script owns the sweep:
//! `TRY_BENCH_LIGHTS=10 TRY_BENCH_SHADOWS=false tools/bench.sh`.
//!
//! One scene, no presets: a basin that bodies are dropped into for the whole run, a sun and a
//! ring of point lights above it. What a run turns off is a knob, not a scene name, so two runs
//! differ by exactly what the command line said and the report can name it.
//!
//! Two clocks, and the default is the player's one. In real time (`frames = 0`) the simulation
//! steps at `kFixedStep` while the frame loop renders as fast as the machine can: `seconds` is
//! wall-clock seconds, exactly like a session with vsync off. In the fixed mode
//! (`TRY_BENCH_FRAMES > 0`, used by `--video` and by A/B runs) one frame is one `steps` step and
//! the window is counted in frames, so the run is identical on every machine — the machine is
//! then just slower than real time and nothing on screen matches the player's speed.

require strings
require math
require daslib/env_registry

struct public BenchConfig {
    //! The snow look-dev scene instead of the body basin: one generated valley with the Snow
    //! material, no bodies and no point lights. The sky, sun and exposure knobs still apply.
    snow       : bool = false
    //! The runtime terrain scene: the game heightmap through `Terrain` chunks, no basin and no
    //! bodies. The knobs below shape the chunk grid so the draw cost and the rebuilding can be
    //! measured by sweeping them.
    terrain    : bool = false
    terrain_size : float = 200.0
    terrain_height_scale : float = 40.0
    terrain_height_offset : float = 0.0
    terrain_chunk : float = 10.0
    terrain_cells : int = 128
    terrain_lods : int = 6
    terrain_near : float = 15.0
    terrain_skirt : float = 0.5
    //! Generated snow cover on the runtime terrain (opt-in TerrainSnow component): mean thickness
    //! in metres, prevailing wind
    //! in world XY and how strongly slopes bend the wind and build drifts. Depth zero measures
    //! the bare heightmap; the same terrain with another wind is another set of dunes.
    terrain_snow_depth : float = 0.0
    terrain_snow_wind_x : float = 1.0
    terrain_snow_wind_y : float = 0.0
    terrain_snow_strength : float = 1.0
    //! Grow the self-organizing dune field from `terrain_snow_seed` on top of the analytic cover.
    terrain_snow_generated : bool = false
    terrain_snow_seed : uint = 1u
    //! Wall-clock seconds of the measured window. The scene runs at 1x, so this is the real
    //! duration of the run and the frame count falls out of the machine's speed.
    seconds    : float = 20.0
    //! Wall-clock seconds before the window: fill caches, let the pile settle.
    warmup_s   : float = 2.0
    //! Frames the profiler capture covers in the fixed mode; `0` selects real time.
    frames     : int = 0
    //! Warmup frames in the fixed mode (real time counts `warmup_s` instead).
    warmup     : int = 60
    //! Bodies dropped per simulation step and the total cap. `spawn = 0` builds the empty basin:
    //! that is the "nothing falls" run, not a different scene.
    spawn      : int = 1
    bodies     : int = 600
    //! Basin half width and wall height, metres.
    basin      : float = 4.0
    lights     : int = 24
    sun        : bool = true
    //! Hours on the sun's solar path; negative keeps the authored heading. `--sun-time 0` is
    //! the night preset: the sky shows the stars, the moon and whatever `aurora` asks for.
    sun_time   : float = -1.0
    //! Aurora strength of the scene's `Sky` component. Zero builds the clear sky.
    aurora     : float = 0.0
    //! Weather of the same component: an overcast lid dims the sun and hides the night sky.
    overcast   : float = 0.0
    //! Coverage of the volumetric cloud deck; zero is the clear sky.
    clouds     : float = 0.55
    shadows    : bool = true
    //! `orbit` moves the camera along the spline, `fixed` keeps it still.
    camera     : string = "orbit"
    //! Vertical offset of the camera and of its look target, in metres. 0 is the ground
    //! camera; 2000 puts it inside the low cloud deck, 8000 above every deck.
    camera_height : float = 0.0
    //! Physics steps per rendered frame in the fixed mode. Real time takes it from the clock.
    steps      : int = 1
    //! Capture budget in megabytes; the frame log is capped by it.
    capture_mb : int = 64
    //! Scene exposure: the multiplier the tonemap applies before the ACES curve. It reaches the
    //! renderer through the `SceneSettings` component, because that is where the scene's look
    //! lives; the environment variable only seeds the component.
    exposure   : float = 1.0
    //! Same for SSAO: the switch is authored in `SceneSettings`, and `TRY_SSAO` only seeds it.
    ssao       : bool = true
    //! Sun shadows from cascaded shadow maps, also seeded into `SceneSettings`. Off is the
    //! main path: the sun's shadow is a ray query against the TLAS. `--csm true` measures the
    //! map path instead, and `shadows = false` keeps the sun but drops its shadows on both.
    csm        : bool = false
    //! Bloom of the scene highlights, seeded into `SceneSettings` like the rest of the look.
    //! `--bloom false` is the flat HDR frame the pass is measured against.
    bloom      : bool = true
    //! Glow multiplier and the luminance where the bright pass starts, in exposed units.
    bloom_intensity : float = 0.10
    bloom_threshold : float = 1.2
}

def private EnvText(name : string) : string {
    // `env_registry` is the documented accessor; an unset variable comes back empty, which is
    // the same as "not given" for every knob here.
    return env_value_of(name)
}

def private EnvInt(name : string; fallback : int) : int {
    let text = EnvText(name)
    return empty(text) ? fallback : to_int(text)
}

def private EnvFlag(name : string; fallback : bool) : bool {
    let text = EnvText(name)
    if (empty(text)) {
        return fallback
    }
    return text == "1" || text == "true" || text == "on"
}

def public Parse() : BenchConfig {
    var cfg = BenchConfig()
    let seconds = EnvText("TRY_BENCH_SECONDS")
    if (!empty(seconds)) {
        cfg.seconds = max(0.1, to_float(seconds))
    }
    let warmup_s = EnvText("TRY_BENCH_WARMUP_S")
    if (!empty(warmup_s)) {
        cfg.warmup_s = max(0.0, to_float(warmup_s))
    }
    // No `TRY_BENCH_FRAMES` is the player-facing mode; a number selects the fixed one.
    cfg.frames = max(0, EnvInt("TRY_BENCH_FRAMES", cfg.frames))
    cfg.warmup = max(0, EnvInt("TRY_BENCH_WARMUP", cfg.warmup))
    cfg.spawn = max(0, EnvInt("TRY_BENCH_SPAWN", cfg.spawn))
    cfg.bodies = max(0, EnvInt("TRY_BENCH_BODIES", cfg.bodies))
    let basin = EnvText("TRY_BENCH_BASIN")
    if (!empty(basin)) {
        cfg.basin = to_float(basin)
    }
    cfg.lights = max(0, EnvInt("TRY_BENCH_LIGHTS", cfg.lights))
    cfg.snow = EnvFlag("TRY_BENCH_SNOW", cfg.snow)
    cfg.terrain = EnvFlag("TRY_BENCH_TERRAIN", cfg.terrain)
    let terrain_size = EnvText("TRY_BENCH_TERRAIN_SIZE")
    if (!empty(terrain_size)) {
        cfg.terrain_size = clamp(to_float(terrain_size), 1.0f, 10000.0f)
    }
    let terrain_height_scale = EnvText("TRY_BENCH_TERRAIN_HEIGHT_SCALE")
    if (!empty(terrain_height_scale)) {
        cfg.terrain_height_scale = clamp(to_float(terrain_height_scale), 0.0f, 10000.0f)
    }
    let terrain_height_offset = EnvText("TRY_BENCH_TERRAIN_HEIGHT_OFFSET")
    if (!empty(terrain_height_offset)) {
        cfg.terrain_height_offset = to_float(terrain_height_offset)
    }
    let terrain_chunk = EnvText("TRY_BENCH_TERRAIN_CHUNK")
    if (!empty(terrain_chunk)) {
        cfg.terrain_chunk = clamp(to_float(terrain_chunk), 0.1f, 10000.0f)
    }
    cfg.terrain_cells = clamp(EnvInt("TRY_BENCH_TERRAIN_CELLS", cfg.terrain_cells), 1, 1024)
    cfg.terrain_lods = clamp(EnvInt("TRY_BENCH_TERRAIN_LODS", cfg.terrain_lods), 1, 16)
    let terrain_near = EnvText("TRY_BENCH_TERRAIN_NEAR")
    if (!empty(terrain_near)) {
        cfg.terrain_near = clamp(to_float(terrain_near), 0.0f, 10000.0f)
    }
    let terrain_skirt = EnvText("TRY_BENCH_TERRAIN_SKIRT")
    if (!empty(terrain_skirt)) {
        cfg.terrain_skirt = max(0.0f, to_float(terrain_skirt))
    }
    let terrain_snow_depth = EnvText("TRY_BENCH_TERRAIN_SNOW_DEPTH")
    if (!empty(terrain_snow_depth)) {
        cfg.terrain_snow_depth = clamp(to_float(terrain_snow_depth), 0.0f, 1.5f)
    }
    let terrain_snow_wind_x = EnvText("TRY_BENCH_TERRAIN_SNOW_WIND_X")
    if (!empty(terrain_snow_wind_x)) {
        cfg.terrain_snow_wind_x = to_float(terrain_snow_wind_x)
    }
    let terrain_snow_wind_y = EnvText("TRY_BENCH_TERRAIN_SNOW_WIND_Y")
    if (!empty(terrain_snow_wind_y)) {
        cfg.terrain_snow_wind_y = to_float(terrain_snow_wind_y)
    }
    let terrain_snow_strength = EnvText("TRY_BENCH_TERRAIN_SNOW_STRENGTH")
    if (!empty(terrain_snow_strength)) {
        cfg.terrain_snow_strength = clamp(to_float(terrain_snow_strength), 0.0f, 2.0f)
    }
    cfg.terrain_snow_generated = EnvFlag("TRY_BENCH_TERRAIN_SNOW_GENERATED", cfg.terrain_snow_generated)
    let terrain_snow_seed = EnvText("TRY_BENCH_TERRAIN_SNOW_SEED")
    if (!empty(terrain_snow_seed)) {
        cfg.terrain_snow_seed = uint(max(to_int(terrain_snow_seed), 1))
    }
    cfg.sun = EnvFlag("TRY_BENCH_SUN", cfg.sun)
    let sun_time = EnvText("TRY_BENCH_SUN_TIME")
    if (!empty(sun_time)) {
        cfg.sun_time = clamp(to_float(sun_time), -1.0f, 24.0f)
    }
    let aurora = EnvText("TRY_BENCH_AURORA")
    if (!empty(aurora)) {
        cfg.aurora = clamp(to_float(aurora), 0.0f, 1.0f)
    }
    let overcast = EnvText("TRY_BENCH_OVERCAST")
    if (!empty(overcast)) {
        cfg.overcast = clamp(to_float(overcast), 0.0f, 1.0f)
    }
    let clouds = EnvText("TRY_BENCH_CLOUDS")
    if (!empty(clouds)) {
        cfg.clouds = clamp(to_float(clouds), 0.0f, 1.0f)
    }
    cfg.shadows = EnvFlag("TRY_BENCH_SHADOWS", cfg.shadows)
    cfg.steps = max(1, EnvInt("TRY_BENCH_STEPS", cfg.steps))
    cfg.capture_mb = max(1, EnvInt("TRY_BENCH_CAPTURE_MB", cfg.capture_mb))
    let exposure = EnvText("TRY_BENCH_EXPOSURE")
    if (!empty(exposure)) {
        // The component's own range: a value outside it would be clamped by the tonemap anyway.
        cfg.exposure = clamp(to_float(exposure), 0.05f, 16.0f)
    }
    cfg.ssao = EnvFlag("TRY_SSAO", cfg.ssao)
    cfg.csm = EnvFlag("TRY_CSM", cfg.csm)
    cfg.bloom = EnvFlag("TRY_BLOOM", cfg.bloom)
    let bloom_intensity = EnvText("TRY_BLOOM_INTENSITY")
    if (!empty(bloom_intensity)) {
        cfg.bloom_intensity = clamp(to_float(bloom_intensity), 0.0, 1.0)
    }
    let bloom_threshold = EnvText("TRY_BLOOM_THRESHOLD")
    if (!empty(bloom_threshold)) {
        cfg.bloom_threshold = clamp(to_float(bloom_threshold), 0.0, 8.0)
    }

    let camera = EnvText("TRY_BENCH_CAMERA")
    if (!empty(camera)) {
        cfg.camera = camera
    }
    let camera_height = EnvText("TRY_BENCH_CAMERA_HEIGHT")
    if (!empty(camera_height)) {
        cfg.camera_height = clamp(to_float(camera_height), -100.0f, 20000.0f)
    }

    return cfg
}

//! One line for the log: the report is compared across runs, so the settings a run used must
//! be recoverable from its own log.
def public Describe(cfg : BenchConfig) : string {
    return "seconds={cfg.seconds} warmup_s={cfg.warmup_s} frames={cfg.frames} warmup={cfg.warmup} snow={cfg.snow} terrain={cfg.terrain} terrain_size={cfg.terrain_size} terrain_height_scale={cfg.terrain_height_scale} terrain_height_offset={cfg.terrain_height_offset} terrain_chunk={cfg.terrain_chunk} terrain_cells={cfg.terrain_cells} terrain_lods={cfg.terrain_lods} terrain_near={cfg.terrain_near} terrain_skirt={cfg.terrain_skirt} terrain_snow_depth={cfg.terrain_snow_depth} terrain_snow_wind_x={cfg.terrain_snow_wind_x} terrain_snow_wind_y={cfg.terrain_snow_wind_y} terrain_snow_strength={cfg.terrain_snow_strength} terrain_snow_generated={cfg.terrain_snow_generated} terrain_snow_seed={cfg.terrain_snow_seed} spawn={cfg.spawn} bodies={cfg.bodies} basin={cfg.basin} lights={cfg.lights} sun={cfg.sun} sun_time={cfg.sun_time} aurora={cfg.aurora} overcast={cfg.overcast} clouds={cfg.clouds} shadows={cfg.shadows} camera={cfg.camera} camera_height={cfg.camera_height} steps={cfg.steps} exposure={cfg.exposure} ssao={cfg.ssao} csm={cfg.csm} bloom={cfg.bloom} bloom_intensity={cfg.bloom_intensity} bloom_threshold={cfg.bloom_threshold}"
}

//! What was actually built, in one line: defaults fill in what the command line did not say, and
//! "is the sun on here?" is the first question a number raises.
def public DescribeScene(cfg : BenchConfig) : string {
    if (cfg.terrain) {
        var text = "runtime terrain {cfg.terrain_size} m, chunk {cfg.terrain_chunk} m x {cfg.terrain_cells} cells"
        text += ", {cfg.terrain_lods} LODs near {cfg.terrain_near} m, Snow material"
        text += ", snow depth {cfg.terrain_snow_depth * 100.0} cm, wind ({cfg.terrain_snow_wind_x}, {cfg.terrain_snow_wind_y}), strength {cfg.terrain_snow_strength}"
        if (cfg.terrain_snow_generated) {
            text += ", generated dunes seed {cfg.terrain_snow_seed}"
        }
        if (cfg.sun) {
            let path = cfg.csm ? "cascaded shadow maps" : "ray-query shadows"
            text += cfg.shadows ? ", sun with {path}" : ", sun without shadows"
        } else {
            text += ", no sun"
        }
        return text
    }
    if (cfg.snow) {
        var snow_text = "snow valley, generated height field, Snow material"
        if (cfg.sun) {
            snow_text += cfg.shadows ? ", sun with shadows" : ", sun without shadows"
            if (cfg.sun_time >= 0.0) {
                snow_text += ", sun at {cfg.sun_time} h"
            }
        } else {
            snow_text += ", no sun"
        }
        if (cfg.aurora > 0.0) {
            snow_text += ", aurora {cfg.aurora}"
        }
        if (cfg.overcast > 0.0) {
            snow_text += ", overcast {cfg.overcast}"
        }
        return snow_text
    }
    var text : string
    if (cfg.spawn > 0) {
        text = "basin {cfg.basin * 2.0} m wide, {cfg.spawn} body per step up to {cfg.bodies}, balls and cubes"
    } else {
        text = "basin {cfg.basin * 2.0} m wide, empty"
    }
    text += cfg.lights > 0 ? ", {cfg.lights} point lights" : ", no point lights"
    if (cfg.sun) {
        // Which path shades that shadow matters to the number: a ray query costs a TLAS and
        // a trace per pixel, the shadow map costs four extra draws.
        let path = cfg.csm ? "cascaded shadow maps" : "ray-query shadows"
        text += cfg.shadows ? ", sun with {path}" : ", sun without shadows"
        if (cfg.sun_time >= 0.0) {
            text += ", sun at {cfg.sun_time} h"
        }
    } else {
        text += ", no sun"
    }
    if (cfg.aurora > 0.0) {
        text += ", aurora {cfg.aurora}"
    }
    if (cfg.overcast > 0.0) {
        text += ", overcast {cfg.overcast}"
    }
    return text
}
