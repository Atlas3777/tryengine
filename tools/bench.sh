#!/usr/bin/env bash
# Frame benchmark for the engine.
#
# Real time by default, the way a player sees it: vsync off, frames unlimited, physics on its
# own 60 Hz clock, render pose interpolated between the last two simulation steps. `--seconds 20`
# is 20 seconds of wall clock; the frame count falls out of how fast the machine is.
#
#   tools/bench.sh                          # full: basin, bodies falling, 24 lights, sun shadows
#   tools/bench.sh --lights 10 --shadows false
#   tools/bench.sh --quick                  # 3 s, for a fast look
#   tools/bench.sh --seconds 60             # longer window
#   tools/bench.sh --repeats 3 --save       # 3 runs, keep the median as the baseline
#   tools/bench.sh --sweep lights=0,10,24   # one run per value of one knob
#   tools/bench.sh --sun true --sun-time 18.2     # the sun on its evening path
#   tools/bench.sh --sun-time 0 --aurora 1 --camera north   # night preset in the aurora camera
#   tools/bench.sh --overcast 1                  # the weather lid: grey sky, dim sun
#   tools/bench.sh --clouds 0.3                  # volumetric cloud coverage (0 clear, 1 solid)
#   tools/bench.sh --snow                        # snow valley look-dev scene instead of the body basin
#   tools/bench.sh --terrain                     # runtime heightmap terrain instead of the body basin
#   tools/bench.sh --terrain --sweep terrain_cells=32,64,128   # price the chunk grid
#   tools/bench.sh --terrain --terrain-snow-depth 0.4          # thinner wind-shaped snow cover
#   tools/bench.sh --camera-height 2000          # camera at cloud altitude (inside the low deck)
#   tools/bench.sh --ray-trace                   # the reference tracer instead of the raster path
#   tools/bench.sh --camera north                 # stand still and look at the northern sky
#   tools/bench.sh --sweep shadows=false,true
#   tools/bench.sh --upscaler dlss-quality      # scene at 1280x720, NVIDIA DLSS up to the target
#   tools/bench.sh --upscaler dlss-dlaa          # scene at the target size, DLSS anti-aliasing only
#   tools/bench.sh --upscaler taa                # native temporal AA: no model, no upscale
#   tools/bench.sh --upscaler off                # no AA: the baseline for comparisons
#   tools/bench.sh --upscaler performance        # same, bilinear composite (no model)
#   tools/bench.sh --upscaler dlss-quality --dlss-preset convolutional   # cheaper model (E)
#   tools/bench.sh --upscaler dlss-quality --dlss-preset j   # transformer J (no grid on bright areas)
#   tools/bench.sh --upscaler dlss-quality --dlss-preset m   # DLSS 4.5 model, 3x the cost here
#   tools/bench.sh --exposure 2.0                # tonemap exposure (default 1.0)
#   tools/bench.sh --ssao false                  # forward path: the AO target is cleared to white
#   tools/bench.sh --csm true                    # cascaded shadow maps instead of the default ray query
#   tools/bench.sh --csm-cascades 3 --csm-distance 60   # cascade count and shadow reach
#   tools/bench.sh --bloom false                 # the flat HDR frame, no glow
#   tools/bench.sh --bloom-intensity 0.2 --bloom-threshold 1.5   # glow strength and bright pass
#   tools/bench.sh --no-rt                       # force the no-ray-tracing shader/device path
#   tools/bench.sh --fullscreen --size 1920x1080
#   tools/bench.sh --offscreen              # the frame cost without the compositor
#   tools/bench.sh --frames 1200            # fixed mode: identical work, not a player's speed
#   tools/bench.sh --offscreen --video logs/bench.mp4   # 60 fps clip of the scene
#   tools/bench.sh --shot logs/frame.ppm    # the last measured frame, lossless, no encoder
#   tools/bench.sh --shot logs/frame.ppm --upscaler dlss-quality --camera fixed
#
# What a run is: the `bench` app compiles `tools/bench/EntryPoint.das` from disk (systems are
# configured exactly as in game_client) and builds one scene out of the committed primitive
# artifacts: a basin, a body dropped into it every simulation step, a sun and a ring of point
# lights. There is no scene name — what a run has on screen is the knobs it was given, and the
# report prints that line per run. The scene is a function of simulation steps, never of frame
# time: the spawn schedule, the camera path and the pile at step N are the same everywhere, so
# two runs stay comparable even though the frame count does not.
#
# The fixed mode (`--frames`, `--video`) inverts that: one simulation step per rendered frame and
# the window counted in frames. Every machine then does identical work — the right thing for an
# A/B regression — but a fast machine plays the scene in fast-forward and its fps is not what a
# player gets.
#
# Windowed runs present to the screen. The driver picks the present mode and it is printed next
# to the settings: `fifo` waits for vblank, so the frame time is 1/refresh, not work; `mailbox`
# does not block, so the loop can outrun the monitor. `--offscreen` renders into its own image
# without a swapchain and measures the work itself.
#
# Output: mean fps, 1% and 0.1% low, frame percentiles, where the frame goes, what the frame
# drew (draw calls, triangles, descriptor writes), and the hottest scopes per run. The full report of one run is `tools/prof-report.sh <capture>`; the capture
# path is printed at the end. `--video` writes the measured frames (BGRA8, straight from the GPU)
# into a fifo that ffmpeg turns into an mp4 — recording adds a PCIe readback and the encoder's CPU
# time, so take the numbers from a run without it. `--shot` writes the same readback as a PPM of
# the last measured frame: no encoder, so the file is what the GPU produced and nothing else. An
# mp4 is for watching, a PPM is for measuring — even a lossy codec rounds the edges it is asked to
# judge.
#
# The GPU matters: inside an agent sandbox there is no /dev/dri and Vulkan falls back to
# llvmpipe, so numbers from a sandbox are a smoke test, not a measurement. Run it on the
# desktop session — or from a process that is not sandboxed.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/agent/env.sh"

need_file "$ROOT/project.das_project"
ensure_tmp
need_tool find
need_tool sort

seconds=20
warmup_s=2
frames=""
warmup=""
repeats=1
save_baseline=0
do_build=1
show_window=1
fullscreen=0
offscreen=0
video=""
shot=""
size="${TRY_BENCH_SIZE:-1280x720}"
camera="${TRY_BENCH_CAMERA:-orbit}"
camera_height=""
snow=""
terrain=""
terrain_size=""
terrain_height_scale=""
terrain_height_offset=""
terrain_chunk=""
terrain_cells=""
terrain_lods=""
terrain_near=""
terrain_skirt=""
terrain_snow_depth=""
terrain_snow_wind_x=""
terrain_snow_wind_y=""
terrain_snow_strength=""
terrain_snow_generated=""
terrain_snow_seed=""
steps="${TRY_BENCH_STEPS:-1}"
spawn=""
bodies=""
basin=""
lights=""
sun=""
sun_time=""
aurora=""
overcast=""
clouds=""
shadows=""
sweep=""
present_note=""
scene_note=""
upscaler=""
preset=""
exposure=""
ssao=""
csm=""
csm_cascades=""
csm_distance=""
bloom=""
bloom_intensity=""
bloom_threshold=""
no_rt=0
ray_trace=0

usage() {
    sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage ;;
        --quick) seconds=3 ;;
        --seconds) seconds="${2:?}"; shift ;;
        --frames) frames="${2:?}"; shift ;;
        --warmup) warmup_s="${2:?}"; shift ;;
        --repeats) repeats="${2:?}"; shift ;;
        --spawn) spawn="${2:?}"; shift ;;
        --bodies) bodies="${2:?}"; shift ;;
        --basin) basin="${2:?}"; shift ;;
        --lights) lights="${2:?}"; shift ;;
        --steps) steps="${2:?}"; shift ;;
        --size) size="${2:?}"; shift ;;
        --camera) camera="${2:?}"; shift ;;
        --camera-height) camera_height="${2:?}"; shift ;;
        --sun) sun="${2:?}"; shift ;;
        --sun-time) sun_time="${2:?}"; shift ;;
        --aurora) aurora="${2:?}"; shift ;;
        --overcast) overcast="${2:?}"; shift ;;
        --clouds) clouds="${2:?}"; shift ;;
        --snow) snow=1 ;;
        --terrain) terrain=1 ;;
        --terrain-size) terrain_size="${2:?}"; shift ;;
        --terrain-height-scale) terrain_height_scale="${2:?}"; shift ;;
        --terrain-height-offset) terrain_height_offset="${2:?}"; shift ;;
        --terrain-chunk) terrain_chunk="${2:?}"; shift ;;
        --terrain-cells) terrain_cells="${2:?}"; shift ;;
        --terrain-lods) terrain_lods="${2:?}"; shift ;;
        --terrain-near) terrain_near="${2:?}"; shift ;;
        --terrain-skirt) terrain_skirt="${2:?}"; shift ;;
        --terrain-snow-depth) terrain_snow_depth="${2:?}"; shift ;;
        --terrain-snow-wind-x) terrain_snow_wind_x="${2:?}"; shift ;;
        --terrain-snow-wind-y) terrain_snow_wind_y="${2:?}"; shift ;;
        --terrain-snow-strength) terrain_snow_strength="${2:?}"; shift ;;
        --terrain-snow-generated) terrain_snow_generated="${2:?}"; shift ;;
        --terrain-snow-seed) terrain_snow_seed="${2:?}"; shift ;;
        --shadows) shadows="${2:?}"; shift ;;
        --upscaler) upscaler="${2:?}"; shift ;;
        --dlss-preset) preset="${2:?}"; shift ;;
        --exposure) exposure="${2:?}"; shift ;;
        --ssao) ssao="${2:?}"; shift ;;
        --csm) csm="${2:?}"; shift ;;
        --csm-cascades) csm_cascades="${2:?}"; shift ;;
        --csm-distance) csm_distance="${2:?}"; shift ;;
        --bloom) bloom="${2:?}"; shift ;;
        --bloom-intensity) bloom_intensity="${2:?}"; shift ;;
        --bloom-threshold) bloom_threshold="${2:?}"; shift ;;
        --no-rt) no_rt=1 ;;
        --ray-trace) ray_trace=1 ;;
        --sweep) sweep="${2:?}"; shift ;;
        --save) save_baseline=1 ;;
        --no-build) do_build=0 ;;
        --show) show_window=1 ;;
        --hide) show_window=0 ;;
        --fullscreen) fullscreen=1 ;;
        --offscreen) offscreen=1 ;;
        --video) video="${2:?}"; shift ;;
        --shot) shot="${2:?}"; shift ;;
        -*) die "unknown option: $1 (try --help)" ;;
        *) die "unexpected argument: $1 (the scene is fixed; use --sweep for variants)" ;;
    esac
    shift
done

# Кадр-дамп: PNG-подобный PPM прямо из выгрузки, без кодировщика. Это единственный честный
# способ сравнивать качество картинки — компрессор сглаживает края сам.
if [[ -n "$shot" ]]; then
    [[ "$repeats" == 1 ]] || die "--shot takes --repeats 1, got $repeats"
    offscreen=1
fi
# Видео снимает один прогон: клип склеенный из разных сцен и повторов ничего не показывает.
if [[ -n "$video" ]]; then
    [[ -z "$sweep" ]] || die "--video cannot be combined with --sweep"
    [[ "$repeats" == 1 ]] || die "--video takes --repeats 1, got $repeats"
    # Кадр уходит в ffmpeg из своей картинки: у swapchain читать нечего.
    offscreen=1
    # Клип — сцена по одному шагу на кадр: тогда 60 fps видео показывают реальную скорость.
    # В реальном времени кадров на секунду гуляет, и клип шёл бы рывками.
    [[ -n "$frames" ]] || frames=$(awk -v s="$seconds" 'BEGIN { printf "%d", s * 60 }')
    steps=1
fi

# Два режима, по часам на каждый. По умолчанию окно — настенные секунды, а симуляция идёт в
# реальном времени: `--seconds 20` значит прогон занимает 20 с, а кадров получается столько,
# сколько успела машина. `--frames N` включает фиксированный режим: один шаг на кадр, окно в
# кадрах — одинаковая работа на любой машине, но экран идёт ускоренно и fps там не игроцкий.
warmup_frames=$(awk -v s="$warmup_s" 'BEGIN { printf "%d", s * 60 }')
if [[ -n "$frames" ]]; then
    [[ -n "$warmup" ]] || warmup=$warmup_frames
elif [[ "$steps" != 1 ]]; then
    log "note: --steps only shapes the fixed mode; real time takes its steps from the clock"
fi

# One knob swept over several values: `lights=0,32,128`. The knob name is the environment
# variable suffix, so every setting of `tools/bench/BenchConfig.das` can be swept.
sweep_key=""
sweep_values=()
if [[ -n "$sweep" ]]; then
    sweep_key="${sweep%%=*}"
    [[ "$sweep" == *=* && -n "$sweep_key" ]] || die "bad --sweep '$sweep': expected name=v1,v2,..."
    IFS=',' read -r -a sweep_values <<<"${sweep#*=}"
    [[ ${#sweep_values[@]} -gt 0 ]] || die "bad --sweep '$sweep': no values"
fi

binary="$RELEASE_DIR/bin/bench"
if (( do_build )); then
    log "==> building bench (Release)"
    "$ROOT/tools/agent/build.sh" bench --release >/dev/null
fi
[[ -x "$binary" ]] || die "missing $binary: run tools/agent/build.sh bench --release"

# The das SDK ships the daScript runtime as shared libraries; the app expects them on the
# loader path (the IDE sets it, a shell does not).
sdk_root="$(cd -- "$(dirname -- "$DASLANG")/.." && pwd)"
export LD_LIBRARY_PATH="$sdk_root/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# Апскейл — режим рендера, а не аргумент сцены: приложение читает его из окружения.
if [[ -n "$upscaler" ]]; then
    export TRY_UPSCALER="$upscaler"
elif [[ -n "$shot" ]]; then
    # Снимок — это то, что нарисовал движок, пиксель в пиксель: кадр из меньшего разрешения,
    # растянутый DLSS или билинейкой, отвечает на вопрос «как выглядит апскейл», а не «как
    # выглядит кадр». Переменная окружения могла остаться от другого прогона, поэтому
    # снимок её снимает; явный `--upscaler` её возвращает.
    export TRY_UPSCALER=off
fi

# Модель DLSS — такая же часть режима рендера: у трансформера и свёрточной модели цена
# кадра отличается вдвое, поэтому «dlss медленнее натива» почти всегда означает пресет.
if [[ -n "$preset" ]]; then
    export TRY_DLSS_PRESET="$preset"
fi

if [[ -n "$exposure" ]]; then
    export TRY_BENCH_EXPOSURE="$exposure"
fi

# Two hard stops, both safety nets rather than measurements: the frame limit counts frames of the
# capture (so loading frames cannot eat it) and the timeout catches a scene that never builds. In
# real time the window is wall clock, so the frame limit is off and only the timeout remains.
if [[ -n "$frames" ]]; then
    limit=$(( warmup + frames + 400 ))
    timeout=$(( frames / 10 + 120 ))
else
    limit=0
    timeout=$(awk -v s="$seconds" -v w="$warmup_s" 'BEGIN { printf "%d", s + w + 120 }')
fi

runs_dir="$TMP_DIR/bench"
rm -rf "$runs_dir"
mkdir -p "$runs_dir"

# --- video ---------------------------------------------------------------------------------
# Кадры идут по fifo прямо в кодировщик: на диске не остаётся ни гигабайтов raw, ни
# промежуточных png. Пишет их `bench`, читает ffmpeg, запущенный здесь.
video_fifo=""
video_pid=""
video_out=""
if [[ -n "$video" ]]; then
    need_tool ffmpeg
    need_tool mkfifo
    mkdir -p "$(dirname -- "$video")"
    video_out="$video"
    video_fifo="$runs_dir/video.fifo"
    mkfifo "$video_fifo"
    # `.mkv` is the lossless path (FFV1, RGB): the codec reads for the eye and the codec to
    # measure image quality need different settings, and a 4:2:0 mpeg4 at crf 20 blurs an edge
    # by itself — never judge sharpness from it.
    video_codec=libx264
    video_args=(-preset veryfast -crf 20 -pix_fmt yuv420p)
    case "$video_out" in
        *.mkv | *.nut)
            video_codec=ffv1
            video_args=(-pix_fmt bgr0)
            ;;
        *)
            if ! ffmpeg -hide_banner -encoders 2>/dev/null | grep -q ' libx264'; then
                video_codec=mpeg4
                log "ffmpeg has no libx264 here, encoding $video_out with mpeg4 (use .mkv for lossless)"
            fi
            ;;
    esac
    ffmpeg -nostdin -hide_banner -loglevel error -y \
        -f rawvideo -pix_fmt bgra -s "$size" -r 60 -i "$video_fifo" \
        -c:v "$video_codec" "${video_args[@]}" "$video_out" &
    video_pid=$!
fi
summary="$runs_dir/summary.tsv"
printf '' >"$summary"

# One run. `label` is what the summary calls it, and the rest are extra `NAME=value` pairs (the
# sweep). Writes `<prefix>.tsv` and `<prefix>.capture`.
run_once() {
    local label=$1 prefix=$2
    shift 2
    local stamp="$TMP_DIR/bench-stamp"
    touch "$stamp"
    local app_log="$prefix.app.log"

    local env_args=(
        "TRY_BENCH_SECONDS=$seconds"
        "TRY_BENCH_WARMUP_S=$warmup_s"
        "TRY_BENCH_LIMIT=$limit"
        "TRY_BENCH_TIMEOUT=$timeout"
        "TRY_BENCH_SIZE=$size"
        "TRY_BENCH_CAMERA=$camera"
        "TRY_BENCH_STEPS=$steps"
        "TRY_BENCH_SHOW=$show_window"
        "TRY_BENCH_FULLSCREEN=$fullscreen"
        "TRY_BENCH_OFFSCREEN=$offscreen"
    )
    # Без TRY_BENCH_FRAMES сцена идёт в реальном времени.
    [[ -n "$frames" ]] && env_args+=("TRY_BENCH_FRAMES=$frames" "TRY_BENCH_WARMUP=$warmup")
    [[ -n "$video_fifo" ]] && env_args+=("TRY_BENCH_VIDEO=$video_fifo")
    [[ -n "$shot" ]] && env_args+=("TRY_BENCH_SCREENSHOT=$shot")
    [[ -n "$spawn" ]] && env_args+=("TRY_BENCH_SPAWN=$spawn")
    [[ -n "$bodies" ]] && env_args+=("TRY_BENCH_BODIES=$bodies")
    [[ -n "$basin" ]] && env_args+=("TRY_BENCH_BASIN=$basin")
    [[ -n "$lights" ]] && env_args+=("TRY_BENCH_LIGHTS=$lights")
    [[ -n "$sun" ]] && env_args+=("TRY_BENCH_SUN=$sun")
    [[ -n "$sun_time" ]] && env_args+=("TRY_BENCH_SUN_TIME=$sun_time")
    [[ -n "$aurora" ]] && env_args+=("TRY_BENCH_AURORA=$aurora")
    [[ -n "$overcast" ]] && env_args+=("TRY_BENCH_OVERCAST=$overcast")
    [[ -n "$clouds" ]] && env_args+=("TRY_BENCH_CLOUDS=$clouds")
    [[ -n "$snow" ]] && env_args+=("TRY_BENCH_SNOW=$snow")
    [[ -n "$terrain" ]] && env_args+=("TRY_BENCH_TERRAIN=$terrain")
    [[ -n "$terrain_size" ]] && env_args+=("TRY_BENCH_TERRAIN_SIZE=$terrain_size")
    [[ -n "$terrain_height_scale" ]] && env_args+=("TRY_BENCH_TERRAIN_HEIGHT_SCALE=$terrain_height_scale")
    [[ -n "$terrain_height_offset" ]] && env_args+=("TRY_BENCH_TERRAIN_HEIGHT_OFFSET=$terrain_height_offset")
    [[ -n "$terrain_chunk" ]] && env_args+=("TRY_BENCH_TERRAIN_CHUNK=$terrain_chunk")
    [[ -n "$terrain_cells" ]] && env_args+=("TRY_BENCH_TERRAIN_CELLS=$terrain_cells")
    [[ -n "$terrain_lods" ]] && env_args+=("TRY_BENCH_TERRAIN_LODS=$terrain_lods")
    [[ -n "$terrain_near" ]] && env_args+=("TRY_BENCH_TERRAIN_NEAR=$terrain_near")
    [[ -n "$terrain_skirt" ]] && env_args+=("TRY_BENCH_TERRAIN_SKIRT=$terrain_skirt")
    [[ -n "$terrain_snow_depth" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_DEPTH=$terrain_snow_depth")
    [[ -n "$terrain_snow_wind_x" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_WIND_X=$terrain_snow_wind_x")
    [[ -n "$terrain_snow_wind_y" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_WIND_Y=$terrain_snow_wind_y")
    [[ -n "$terrain_snow_strength" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_STRENGTH=$terrain_snow_strength")
    [[ -n "$terrain_snow_generated" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_GENERATED=$terrain_snow_generated")
    [[ -n "$terrain_snow_seed" ]] && env_args+=("TRY_BENCH_TERRAIN_SNOW_SEED=$terrain_snow_seed")
    [[ -n "$camera_height" ]] && env_args+=("TRY_BENCH_CAMERA_HEIGHT=$camera_height")
    [[ -n "$shadows" ]] && env_args+=("TRY_BENCH_SHADOWS=$shadows")
    [[ -n "$ssao" ]] && env_args+=("TRY_SSAO=$ssao")
    [[ -n "$csm" ]] && env_args+=("TRY_CSM=$csm")
    [[ -n "$csm_cascades" ]] && env_args+=("TRY_CSM_CASCADES=$csm_cascades")
    [[ -n "$csm_distance" ]] && env_args+=("TRY_CSM_DISTANCE=$csm_distance")
    [[ -n "$bloom" ]] && env_args+=("TRY_BLOOM=$bloom")
    [[ -n "$bloom_intensity" ]] && env_args+=("TRY_BLOOM_INTENSITY=$bloom_intensity")
    [[ -n "$bloom_threshold" ]] && env_args+=("TRY_BLOOM_THRESHOLD=$bloom_threshold")
    (( no_rt )) && env_args+=("TRY_NO_RT=1")
    (( ray_trace )) && env_args+=("TRY_RAY_TRACE=1")
    env_args+=("$@")

    if [[ -n "$frames" ]]; then
        log "==> $label ($frames frames + $warmup warmup, fixed step)"
    else
        log "==> $label (${seconds} s wall clock + ${warmup_s} s warmup)"
    fi
    local started_ns finished_ns
    started_ns=$(date +%s%N)
    if ! env "${env_args[@]}" "$binary" >"$app_log" 2>&1; then
        # Прогон состоялся, если сцена дошла до конца и кадр-лог закрыт: на llvmpipe процесс
        # падает уже на выходе, после `benchmark done`. Настоящий сбой (нет сцены, нет
        # кадров) по-прежнему ошибка.
        if ! grep -q "benchmark done:" "$app_log"; then
            tail -n 30 "$app_log" >&2
            die "run failed: $label (log: $(rel "$app_log"))"
        fi
        log "warning: $label exited nonzero after the capture; see $(rel "$app_log")"
    fi
    finished_ns=$(date +%s%N)
    printf '%s\n' "$(( (finished_ns - started_ns) / 1000000 ))" >"$prefix.wall_ms"
    if grep -q 'error\[' "$app_log"; then
        grep 'error\[' "$app_log" | head -5 >&2
        die "script error during '$label' (log: $(rel "$app_log"))"
    fi

    # Что реально собрано: пресет решает больше, чем флаги, а «а солнце тут есть?» — первый
    # вопрос к числу. Строку печатает само приложение.
    scene_note="$(grep -o 'benchmark scene: .*' "$app_log" | tail -1 | sed 's/^benchmark scene: //' || true)"

    # Режим презентации выбирает драйвер, и от него зависит смысл p50: fifo на 120 Гц — это
    # ровно 8.333 ms независимо от сцены.
    present_note="$(grep -o 'Vulkan present mode: [a-z_]*' "$app_log" | tail -1 || true)"

    local capture
    capture="$(find "$ROOT/logs" -name '*.tryprof' -newer "$stamp" -printf '%T@ %p\n' 2>/dev/null |
        sort -n | tail -1 | cut -d' ' -f2-)"
    [[ -n "$capture" ]] || die "no capture written by '$label' (app log: $(rel "$app_log"))"

    # Только строки отчёта: инструмент пишет в stdout и строки журнала.
    "$ROOT/tools/prof-report.sh" --tsv "$capture" 2>/dev/null | grep -E '^(run|zone|counter)' >"$prefix.tsv" ||
        die "report failed for $capture"
    [[ -s "$prefix.tsv" ]] || die "empty report for $capture"
    printf '%s\n' "$capture" >"$prefix.capture"
}

median_of() {
    printf '%s\n' "$@" | sort -n | awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }'
}

# Every configuration `repeats` times; the middle run is kept, so one noisy run cannot set the
# number. The spread of the repeats is the error bar of the whole method. Without `--sweep` the
# run is one configuration called `bench`; with it, one run per value.
run_index=0
variants=("")
if [[ -n "$sweep_key" ]]; then
    variants=("${sweep_values[@]}")
fi

for value in "${variants[@]}"; do
    label="bench"
    extra=()
    if [[ -n "$value" ]]; then
        label="bench $sweep_key=$value"
        # Два флага рендера читает не BenchConfig по TRY_BENCH_*, а приложение по своему
        # имени; остальные ключи — поля BenchConfig.
        case "$sweep_key" in
            ssao) extra+=("TRY_SSAO=$value") ;;
            csm) extra+=("TRY_CSM=$value") ;;
            bloom) extra+=("TRY_BLOOM=$value") ;;
            *) extra+=("TRY_BENCH_$(printf '%s' "$sweep_key" | tr '[:lower:]' '[:upper:]')=$value") ;;
        esac
    fi

    means=(); fpses=(); low1s=(); low01s=(); p95s=(); p99s=(); maxes=()
    kept=""
    for ((i = 0; i < repeats; ++i)); do
        prefix="$runs_dir/run-$run_index"
        run_index=$((run_index + 1))
        run_once "$label" "$prefix" "${extra[@]}"
        IFS=$'\t' read -r _ run_frames _run_p50 run_p95 run_p99 run_max run_mean run_fps run_low1 run_low01 \
            < <(grep '^run' "$prefix.tsv")
        means+=("$run_mean"); fpses+=("$run_fps"); low1s+=("$run_low1"); low01s+=("$run_low01")
        p95s+=("$run_p95"); p99s+=("$run_p99"); maxes+=("$run_max")
        kept="$prefix"
    done

    mean_ms="$(median_of "${means[@]}")"
    # `s run` is the measured window (frames x mean frame), `s all` the whole process:
    # the difference is load, compile and shutdown, which is not part of the frame cost.
    run_s="$(awk -v ms="$mean_ms" -v n="$run_frames" 'BEGIN { printf "%.2f", ms * n / 1000 }')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$run_frames" "$mean_ms" \
        "$(median_of "${fpses[@]}")" "$(median_of "${low1s[@]}")" "$(median_of "${low01s[@]}")" \
        "$(median_of "${p95s[@]}")" "$(median_of "${p99s[@]}")" "$(median_of "${maxes[@]}")" \
        "$run_s" "$(awk -v ms="$(cat "$kept.wall_ms")" 'BEGIN { printf "%.1f", ms / 1000 }')" \
        "$kept.tsv" "$(rel "$(cat "$kept.capture")")" "$scene_note" >>"$summary"
done

# --- summary -------------------------------------------------------------------------------
printf '\n%s\n' "== benchmark =="
if [[ -n "$frames" ]]; then
    printf 'settings    %s frames (fixed mode: %s step(s) each) + %s warmup, %s%s, camera %s' \
        "$frames" "$steps" "$warmup" "$size" "$( (( fullscreen )) && printf ', fullscreen' )" "$camera"
else
    printf 'settings    %s s of wall clock + %s s warmup, %s%s, camera %s%s' \
        "$seconds" "$warmup_s" "$size" "$( (( fullscreen )) && printf ', fullscreen' )" "$camera" \
        "$( [[ -n "$upscaler" ]] && printf ', upscaler %s' "$upscaler" )$( [[ -n "$preset" ]] && printf ', dlss preset %s' "$preset" )$( [[ -n "$exposure" ]] && printf ', exposure %s' "$exposure" )$( [[ -n "$bloom" ]] && printf ', bloom %s' "$bloom" )$( [[ -n "$bloom_intensity" ]] && printf ', bloom intensity %s' "$bloom_intensity" )$( [[ -n "$clouds" ]] && printf ', clouds %s' "$clouds" )$( [[ -n "$camera_height" ]] && printf ', camera height %s' "$camera_height" )"
fi
printf '\n'
if (( offscreen )); then
    printf 'frame       offscreen %sx%s, no swapchain: the frame cost is GPU + CPU work, not the monitor\n' \
        "${size%x*}" "${size#*x}"
elif [[ -n "$present_note" ]]; then
    printf 'frame       %s\n' "$present_note"
    case "$present_note" in
        *fifo*) printf 'note        fifo waits for vblank: the frame time is 1/refresh, not work — rerun with --offscreen\n' ;;
        *mailbox*) printf 'note        mailbox does not block, so the loop can outrun the monitor\n' ;;
    esac
fi
# `s run` — сколько заняли измеренные кадры, `s all` — весь процесс с загрузкой и компиляцией
# сцены: их разница не потерянные кадры, а старт.
if [[ -n "$frames" ]]; then
    printf 'note        fixed mode: a frame is one simulation step, so a fast machine plays it fast-forward\n'
    printf 'note        `s run` is how long the measured frames took, `s all` the whole process\n'
else
    printf 'note        real time: physics steps at 60 Hz whatever the frame rate, frames are unlimited,\n'
    printf '            the window is wall clock — this is what a player gets with vsync off\n'
fi
awk -F'\t' 'BEGIN {
        printf "%-22s %7s  %8s %7s %8s | %8s %7s %7s %7s | %6s %6s\n", "scene", "frames", "fps mean", "1% low", "0.1% low", "ms mean", "p95", "p99", "max", "s run", "s all"
    }
    { printf "%-22s %7s  %8s %7s %8s | %8s %7s %7s %7s | %6s %6s\n", $1, $2, $4, $5, $6, $3, $7, $8, $9, $10, $11 }' "$summary"

# Bars are the mean of each run relative to the slowest one: with a sweep or several scenes the
# chart answers "which setting costs more" at a glance. For a single run there is nothing to
# compare, so it is skipped.
if (( $(wc -l <"$summary") > 1 )); then
    printf '\n%s\n' "== mean frame per run (bar length is relative) =="
    awk -F'\t' 'BEGIN { max = 0 }
        { value[NR] = $3; name[NR] = $1; fps[NR] = $4; if ($3 > max) max = $3 }
        END {
            for (i = 1; i <= NR; ++i) {
                width = max > 0 ? int(value[i] / max * 40.0 + 0.5) : 0
                bar = ""
                for (j = 0; j < width; ++j) bar = bar "#"
                printf "%-22s %7.2f ms  %-40s %6.1f fps\n", name[i], value[i], bar, fps[i]
            }
        }' "$summary"
fi

# --- where the frame goes ------------------------------------------------------------------
# Four questions, four tables, each with its own section line and a blank line before it: they
# share the column layout, and without the break the old header of one read as the last row of
# another.
#   * CPU phases is a partition: the direct children of the frame root add up to the frame (plus
#     the time the loop spends outside any phase), so it says *what* the frame is spent on.
#   * GPU passes are their own clock: the sum is GPU work, not the frame, and on a vblank-locked
#     frame the gap between it and the frame time is the GPU waiting.
#   * Counts are work, not time: how many draws, triangles and descriptor sets the frame asked
#     for, which a time table cannot show.
#   * Hottest self time is a ranking: it says which function to open, and its percentages
#     overlap on purpose (a nested scope is inside its parent). The depths come from the events,
#     not from the zone table: a zone called at two levels reports the level of its last
#     registration there, which is how the partition used to add up to 128%.
printf '\n%s\n' "== where the frame goes =="
while IFS=$'\t' read -r label _frames mean _fps _low1 _low01 p95 _p99 _max _run_s _all_s tsv _capture scene_note; do
    frame="$(awk -F'\t' '$1 == "run" { print $7 }' "$tsv")"
    printf '\n%s\n' "-- $label (frame mean $frame ms)"
    [[ -n "$scene_note" ]] && printf '   scene: %s\n' "$scene_note"
    printf '\n  %s\n' "CPU phases, children of the frame root: they add up to the frame"
    printf '  %-26s %9s %9s %9s\n' "phase" "total ms" "% frame" "self ms"
    awk -F'\t' -v frame="$frame" '
        $1 == "zone" && $3 == "cpu" && $4 == 1 {
            n += 1; name[n] = $2; total[n] = $6; self[n] = $5; covered += $6
        }
        END {
            # Busiest first: the partition is a table to scan, and the biggest phase is the answer.
            for (i = 1; i <= n; ++i)
                for (j = i + 1; j <= n; ++j)
                    if (total[j] > total[i]) {
                        t = total[i]; total[i] = total[j]; total[j] = t
                        t = self[i]; self[i] = self[j]; self[j] = t
                        s = name[i]; name[i] = name[j]; name[j] = s
                    }
            for (i = 1; i <= n; ++i)
                printf "  %-26s %9.3f %8.1f%% %9.3f\n", name[i], total[i], 100.0 * total[i] / frame, self[i]
            printf "  %-26s %9.3f %8.1f%%\n", "sum of phases", covered, 100.0 * covered / frame
            printf "  %-26s %9.3f %8.1f%%\n", "outside the phases", frame - covered, 100.0 * (frame - covered) / frame
        }' "$tsv"
    printf '\n  %s\n' "GPU passes, their own clock: the sum is GPU work, not the frame time"
    printf '  %-26s %9s %9s\n' "pass" "gpu ms" "% frame"
    awk -F'\t' -v frame="$frame" '
        $1 == "zone" && $3 == "gpu" {
            printf "  %-26s %9.3f %8.1f%%\n", $2, $6, 100.0 * $6 / frame
            busy += $6
        }
        END { printf "  %-26s %9.3f %8.1f%%\n", "gpu busy (sum of passes)", busy, 100.0 * busy / frame }' "$tsv"
    if grep -q '^counter' "$tsv"; then
        printf '\n  %s\n' "counts per frame, work and not time: draws, triangles, descriptor sets"
        printf '  %-26s %9s %9s\n' "counter" "mean" "max"
        awk -F'\t' '$1 == "counter" { printf "  %-26s %9.0f %9.0f\n", $2, $3, $4 }' "$tsv"
    fi
    # Self time is where the work actually sits; the root is left out (it is the line above).
    printf '\n  %s\n' "hottest self time, children subtracted: which function to open"
    printf '  %-26s %9s %9s %9s\n' "scope" "self ms" "% frame" "total ms"
    awk -F'\t' '$1 == "zone" && $3 == "cpu" && $4 > 0 { printf "%s\t%.4f\t%.1f\t%.4f\n", $2, $5, $7, $6 }' "$tsv" |
        sort -k2 -nr | head -6 |
        while IFS=$'\t' read -r name self share total; do
            printf '  %-26s %9.4f %8s%% %9s\n' "$name" "$self" "$share" "$total"
        done
done <"$summary"

# --- baseline ------------------------------------------------------------------------------
# The baseline stores the mean frame per scene. `# bench summary v2` marks the column order: an
# older file has p50 in that column, and comparing mean against p50 would invent a regression.
baseline="$ROOT/logs/bench-baseline.tsv"
if (( save_baseline )); then
    { printf '# bench summary v2\n'; cat "$summary"; } >"$baseline"
    printf '\n%s\n' "baseline saved to $(rel "$baseline")"
elif [[ -f "$baseline" ]]; then
    if grep -q '^# bench summary v2' "$baseline"; then
        printf '\n%s\n' "== against baseline ($(rel "$baseline")) =="
        awk -F'\t' '
            FNR == NR { if ($0 !~ /^#/) old[$1] = $3; next }
            {
                if ($1 in old && old[$1] > 0) {
                    delta = ($3 - old[$1]) / old[$1] * 100.0
                    printf "%-22s mean %7.2f -> %7.2f ms  %+6.1f%%%s\n", $1, old[$1], $3, delta,
                        (delta > 5.0 ? "  SLOWER" : (delta < -5.0 ? "  faster" : ""))
                } else {
                    printf "%-22s mean %7.2f ms (no baseline)\n", $1, $3
                }
            }' "$baseline" "$summary"
    else
        printf '\n%s\n' "baseline in $(rel "$baseline") is from an older format (p50, no fps columns):"
        printf '%s\n' "  rerun with --save to replace it"
    fi
fi

# --- video result ---------------------------------------------------------------------------
if [[ -n "$video_pid" ]]; then
    # ffmpeg ждёт на fifo, пока появится писатель. Если прогон не записал ни кадра, закрываем
    # fifo пустой записью: ffmpeg получает EOF и выходит, а не висит до конца сессии.
    if kill -0 "$video_pid" 2>/dev/null; then
        printf '' >"$video_fifo" 2>/dev/null || true
    fi
    video_status=0
    wait "$video_pid" || video_status=$?
    if [[ -s "$video_out" ]]; then
        printf '\n%s\n' "video: $(rel "$video_out") ($(du -h "$video_out" | cut -f1), $frames frames at 60 fps)"
    else
        printf '\n%s\n' "video: nothing written to $(rel "$video_out") (ffmpeg exit $video_status)"
    fi
    rm -f "$video_fifo"
fi

printf '\n%s\n' "captures:"
cut -f1,12 "$summary" | while IFS=$'\t' read -r label capture; do
    printf '  %-30s %s\n' "$label" "$capture"
done
printf '%s\n' "full report: tools/prof-report.sh <capture>"
