# Бенчмарк кадра

`tools/bench.sh` отвечает на вопрос «сколько fps и насколько плавно будет у игрока».
Отдельное приложение `bench/` (цель `bench`, бинарник `<build>/bin/bench`) собирает те же
системы, что `game_client`, но скрипт читает **с диска**: пак и `script_pak` не нужны, правка
`tools/bench/EntryPoint.das` действует со следующего прогона.

## Быстрый старт

```bash
tools/bench.sh                               # 20 с как у игрока: бассейн, тела, 24 источника, солнце с лучом тени
tools/bench.sh --quick                       # 3 с, проверить, что живой
tools/bench.sh --lights 10 --shadows false   # без теней, десять источников
tools/bench.sh --offscreen                   # без композитора: цена кадра, а не окна
tools/bench.sh --sweep lights=0,10,24        # один прогон на значение ручки
tools/bench.sh --terrain                     # runtime-террейн из Ebathmap вместо бассейна
tools/bench.sh --terrain --offscreen --sweep terrain_cells=32,64,128
```

Сборку скрипт делает сам (`--no-build` — пропустить); руками —
`tools/agent/build.sh bench --release`. Запускать из корня репозитория: `bench` открывает
`project.das_project`, `editor/assets` и `logs/` по относительным путям.

## Запуск из агента

Агент гоняет тот же `tools/bench.sh`, но не из своей bash-песочницы: там нет `/dev/dri`, и
Vulkan падает в llvmpipe. Для этого в профиле DSH стоит второй MCP-сервер — `tryengine-bench`
из бандла `tools/agent/dsh-mcp-tryengine` (`bench-mcp.py`). Это процесс хоста, вне песочницы:
он видит GPU и рабочий стол.

```
mcp__tryengine-bench__run  args = ["--size", "1920x1080", "--offscreen"]
mcp__tryengine-bench__run  args = "--quick"
mcp__tryengine-bench__run  args = ["--repeats", "3", "--save"], timeout_s = 300
```

`args` — флаги `bench.sh` (массив или одна строка, как в шелле), `timeout_s` — предел на
прогон (по умолчанию 900). Ответ — тот же отчёт целиком плюс шапка:

```
$ tools/bench.sh --size 1920x1080 --offscreen
machine: /dev/dri card0 card1 renderD128 renderD129 (NVIDIA GeForce RTX 3050 Laptop GPU)
exit: 0  wall: 25.8 s
```

Строка `machine:` — проверка, что прогон был на железе: из песочницы там честно написано
`no /dev/dri — this process is sandboxed, the numbers are llvmpipe`. Ответ длиннее 60 КБ
обрезается сверху — хвост со сводкой сохраняется всегда.

## Что в кадре

Сцена одна и собирается в коде (`tools/bench/BenchWorld.das`) из артефактов `editor/assets`:
земля, бассейн 8×8 м с четырьмя стенками, кольцо точечных источников, солнце. В бассейн каждый
шаг симуляции падает кубик или шар (по чётности номера), пока тел не станет `--bodies` — куча
растёт, утрамбовывается и переваливает через край. Сцен не бывает: что на экране, задают ручки,
и отчёт печатает это строкой `scene:`.

По умолчанию прогон идёт **в реальном времени, как у игрока**:

- vsync выключен, кадры не ограничены, `--seconds` — настенные секунды: 20 с = 20 с прогона;
- физика на своём фиксированном шаге 1/60: `BeginFixedFrame` → `while (NextFixedStep()) Step()` →
  `EndFixedFrame`, поэтому шагов на кадр столько, сколько даёт реальная дельта (на 350 fps это
  0.17, то есть один тик на шесть кадров — как в игре);
- поза рендера интерполируется по `Physics::FixedAlpha()`: кадр рисует состояние между двумя
  последними шагами, поэтому 60 Гц симуляция выглядит гладко на 350 Гц экране.

Сцена — функция **шагов симуляции**, а не времени кадра: расписание спавна, путь камеры и форма
кучи на шаге N одинаковы на любой машине, поэтому прогоны сравнимы, хотя число кадров разное.

## Ручки

| флаг | переменная | дефолт | что делает |
| --- | --- | --- | --- |
| `--seconds S` | `TRY_BENCH_SECONDS` | `20` | окно замера, настенные секунды (в реальном времени) |
| `--warmup S` | `TRY_BENCH_WARMUP_S` | `2` | прогрев до окна: кэши, осевшая куча |
| `--lights N` | `TRY_BENCH_LIGHTS` | `24` | точечные источники по кольцу; `0` — без них |
| `--shadows V` | `TRY_BENCH_SHADOWS` | `true` | теневые лучи солнца (`true`/`false`/`1`/`0`) |
| `--sun V` | `TRY_BENCH_SUN` | `true` | солнце; `false` — только ambient неба |
| `--spawn N` | `TRY_BENCH_SPAWN` | `1` | тел за шаг; `0` — пустой бассейн |
| `--bodies N` | `TRY_BENCH_BODIES` | `600` | потолок тел |
| `--basin M` | `TRY_BENCH_BASIN` | `4` | половина стороны бассейна, метры |
| `--terrain` | `TRY_BENCH_TERRAIN` | `false` | runtime-террейн (`Terrain` + чанки) вместо бассейна; тела не спавнятся |
| `--terrain-size M` | `TRY_BENCH_TERRAIN_SIZE` | `200` | сторона квадрата террейна, метры |
| `--terrain-chunk M` | `TRY_BENCH_TERRAIN_CHUNK` | `10` | сторона чанка, метры |
| `--terrain-cells N` | `TRY_BENCH_TERRAIN_CELLS` | `128` | квадов на сторону чанка в LOD 0 |
| `--terrain-lods N` | `TRY_BENCH_TERRAIN_LODS` | `6` | число ступеней LOD |
| `--terrain-near M` | `TRY_BENCH_TERRAIN_NEAR` | `15` | расстояние, на котором действует LOD 0 |
| `--terrain-skirt M` | `TRY_BENCH_TERRAIN_SKIRT` | `0.5` | глубина юбки между уровнями |
| `--terrain-snow-depth M` | `TRY_BENCH_TERRAIN_SNOW_DEPTH` | `0` | средняя толщина снега, метры; `0` — без компонента `TerrainSnow` |
| `--terrain-snow-wind-x V` / `-y V` | `TRY_BENCH_TERRAIN_SNOW_WIND_X/Y` | `1` / `0` | господствующий ветер в мире |
| `--terrain-snow-strength V` | `TRY_BENCH_TERRAIN_SNOW_STRENGTH` | `1` | сила ветрового рельефа: 0 — ровный слой, 2 — предельные наносы |
| `--terrain-snow-generated V` | `TRY_BENCH_TERRAIN_SNOW_GENERATED` | `0` | вырастить самоорганизующееся поле барханов поверх аналитического покрова |
| `--terrain-snow-seed N` | `TRY_BENCH_TERRAIN_SNOW_SEED` | `1` | seed поля барханов |
| `--camera M` | `TRY_BENCH_CAMERA` | `orbit` | `orbit` — камера по спирали, `fixed` — стоит |
| `--size WxH` | `TRY_BENCH_SIZE` | `1280x720` | разрешение окна и картинки |
| `--offscreen` | `TRY_BENCH_OFFSCREEN` | `0` | без swapchain: кадр не ждёт композитора |
| `--fullscreen` | `TRY_BENCH_FULLSCREEN` | `0` | окно без рамок |
| `--show` / `--hide` | `TRY_BENCH_SHOW` | показ | видно ли окно |
| `--frames N` | `TRY_BENCH_FRAMES` | `0` | `> 0` — фиксированный режим, окно в кадрах |
| `--steps N` | `TRY_BENCH_STEPS` | `1` | шагов на кадр в фиксированном режиме |
| `--repeats N` | — | `1` | прогонов на конфигурацию, берётся медиана |
| `--sweep k=v1,v2` | — | — | по прогону на значение ручки, `k` — суффикс переменной |
| `--save` | — | — | сохранить базу для сравнения (`logs/bench-baseline.tsv`) |
| `--video out.mp4` | — | — | клип измеренных кадров (сам включает `--offscreen` и фиксированный режим) |
| `--quick` | — | — | `--seconds 3` |

Сценарии, на которые ручки рассчитаны:

```bash
tools/bench.sh --lights 0 --shadows false          # чистый рендер геометрии
tools/bench.sh --sweep lights=0,10,24 --offscreen  # цена источника
tools/bench.sh --sweep shadows=false,true --offscreen  # цена теней
tools/bench.sh --terrain --offscreen --camera fixed     # стоимость статичной отрисовки террейна
tools/bench.sh --terrain --sweep terrain_cells=32,64,128 --offscreen  # цена плотности сетки
```

`--terrain` кладёт в сцену один `Terrain` с `game/assets/heightmaps/Ebathmap.png` и
материалом Default. Замер начинается только после `Terrain::IsSettled`, то есть все чанки уже
построены; `--camera fixed` меряет чистую отрисовку, `orbit` — перестройку LOD при движении
камеры. В отчёте стоимость CPU-части видна отдельными зонами `Terrain.Update`,
`Terrain.Geometry` и `Terrain.Upload`; GPU-цена террейна в этом сценарии — почти весь
`Opaque` (другой геометрии в сцене нет). Снег теперь опционален и живёт в отдельном
компоненте `TerrainSnow`: `--terrain-snow-depth 0` (по умолчанию) оставляет голый heightmap,
а положительная глубина добавляет компонент; `--terrain-snow-wind-*` и
`--terrain-snow-strength` меняют ветровые волны и наносы, `--terrain-snow-generated 1`
добавляет поле самоорганизующихся барханов (seed — `--terrain-snow-seed`), а
`--terrain-lods 1` с большим `--terrain-near` убирает LOD-швы, чтобы оценивать сам снежный
рельеф.

## Фиксированный режим

`--frames N` (и `--video`) переключают цикл: **один шаг симуляции на кадр**, окно считается в
кадрах, камера идёт от номера кадра. Экран при этом идёт ускоренно (на 350 fps — в шесть раз), и
fps оттуда — не игроцкий. Зато работа каждого прогона на любой машине одинаковая — это режим для
A/B-регрессий, кадр-лога и видео.

## Что печатает отчёт

```
== benchmark ==
settings    20 s of wall clock + 2 s warmup, 1920x1080, camera orbit
frame       offscreen 1920x1080, no swapchain: the frame cost is GPU + CPU work, not the monitor
note        real time: physics steps at 60 Hz whatever the frame rate, frames are unlimited,
            the window is wall clock — this is what a player gets with vsync off
scene                   frames  fps mean  1% low 0.1% low |  ms mean     p95     p99     max |  s run  s all
mixed                     6932     346.6   262.6     204.0 |    2.885   3.432   3.609   5.426 |  20.00   25.5

== where the frame goes ==
-- bench (frame mean 2.885 ms)
   scene: basin 8 m wide, 1 body per step up to 600, balls and cubes, 24 point lights, sun with ray-query shadows
  phase (child of root)       total ms   % frame   self ms
  Render                         2.588     89.7%     0.024
  GameUpdate                     0.280      9.7%     0.002
  ...
  sum of phases                  2.880     99.8%
  outside the phases             0.005      0.2%
  gpu pass                      gpu ms   % frame
  Opaque                         2.685     93.1%
  ...
  gpu busy (sum of passes)       2.865     99.3%
  hottest self time            self ms   % frame  total ms
  Render.WaitFence              1.4773     51.2%    1.4773
  ...
```

| колонка | что значит |
| --- | --- |
| `frames` | сколько кадров машина успела за окно (в реальном времени — следствие скорости) |
| `fps mean` | `frames / время окна` — то, что игрок назвал бы «у меня N fps» |
| `1% low` / `0.1% low` | fps по среднему худших 1% и 0.1% кадров; именно они показывают рывки, которые `mean` прячет |
| `ms mean` | средний кадр; относительно него считаются все проценты ниже |
| `p95` / `p99` / `max` | перцентили кадра и худший кадр |
| `s run` | сколько реально заняли измеренные кадры (должно совпасть с `--seconds`) |
| `s all` | весь процесс: загрузка артефактов, компиляция скрипта, прогон, выход |

`where the frame goes` — две разные вещи:

- **фазы**: прямые дети корня кадра, их `total ms` складываются с `outside the phases` (время
  самого цикла между фазами) ровно в 100% `frame mean`. Это ответ «на что ушёл кадр»;
- **hottest self time**: время функции без детей, проценты намеренно пересекаются (вложенная
  зона сидит внутри родителя). Это ответ «что открыть в профайлере».

`gpu pass` — отдельные часы (таймстемпы GPU), с CPU-процентами не складываются. Если
`gpu busy` близко к 100% кадра, упор в GPU, и CPU в это время ждёт (`Render.WaitFence`); если
`gpu busy` много меньше кадра, упор в CPU или в презентацию.

У солнца два пути, и они разные строки отчёта. **По умолчанию — луч**: тень считается
`RayQuery` в `Standard.slang`, её цена лежит в `Opaque`, а сборка TLAS — в `RT.Tlas`
(структура refit'ится, полный build бывает только при смене списка инстансов). С `--csm true`
тень — это depth-only пасс `CSM`
(четыре слоя `D32_SFLOAT` по 2048², три каскада по умолчанию) плюс 3x3 PCF в материале:
цена карты видна в строке `CSM`, цена выборки в материале — в `Opaque`. Отсюда
`--sweep csm=false,true` изолирует сравнение луча и карт, а `--sweep shadows=false,true` —
наличие тени вообще.

## Сравнение прогонов

```bash
tools/bench.sh --repeats 3 --save          # медиана трёх, база в logs/bench-baseline.tsv
tools/bench.sh                             # печатает дельту среднего кадра к базе
tools/bench.sh --sweep lights=0,10,24      # таблица по значениям одной ручки
```

База хранит средний кадр на конфигурацию и помечена `# bench summary v2`: старый файл
сравнивался по p50 и не подходит — отчёт об этом скажет и попросит перезаписать.

## Кадр-лог и профайлер

Каждый прогон оставляет `logs/profiler-<дата>.tryprof` — путь печатается в конце. Его
открывает панель **Profiler** в редакторе (`Load latest`) и разбирает
`tools/prof-report.sh <capture>` (у него есть `--tsv` для машинного сравнения). Профайлер
включает скрипт сам, после прогрева, поэтому загрузка сцены в кадр-лог не попадает.

## Видео

```bash
tools/bench.sh --video logs/bench.mp4            # 20 с по одному шагу на кадр
tools/bench.sh --video logs/pool.mp4 --seconds 10
```

Кадры замера уходят по fifo прямо в ffmpeg (BGRA8, без промежуточных файлов). Запись стоит
readback и работу кодера, поэтому числа берутся из прогона без неё.

## Снимок кадра

```bash
tools/bench.sh --shot logs/frame.ppm --size 1920x1080 --camera fixed --frames 300 --warmup 0.5
ffmpeg -i logs/frame.ppm logs/frame.png   # конвертация без потерь
```

`--shot out.ppm` пишет **последний измеренный кадр** без кодировщика: PPM из выгрузки BGRA8,
пиксель в пиксель то, что нарисовал движок. `--video` для судейства о картинке не годится:
mpeg4 4:2:0 сглаживает ровно те края, про которые вопрос.

Правило снимка — **нативное разрешение, без апскейла, фиксированный кадр**:

- `--shot` включает `--offscreen` (композитор отдаёт окно, а не кадр) и снимает
  `TRY_UPSCALER`, если апскейл не попросили явно: кадр из 1280x720, растянутый DLSS или
  билинейкой, — это ответ «как выглядит апскейл», а не «как выглядит кадр». Явный
  `--upscaler` рядом с `--shot` апскейл возвращает;
- `--frames` + `--camera fixed` делают снимок воспроизводимым: в реальном времени «последний
  кадр» у двух прогонов — разные кадры сцены, и A/B по картинке сравнивает сцену, а не
  рендер;
- размер — `1920x1080` (`--size`), как и любой замер производительности.

## Требования и грабли

- **Нужен настоящий GPU.** В песочнице агента нет `/dev/dri`, Vulkan падает в llvmpipe, а
  llvmpipe на этой машине нестабилен: прогон может упасть в `lp_rast_shade_quads_mask_sample`.
  Числа оттуда — дым-тест, не замер. Агент поэтому гоняет прогон через MCP
  `tryengine-bench` (см. «Запуск из агента»).
- **Режим презентации** печатается строкой `Vulkan present mode: ...`. `fifo` ждёт vblank, и
  тогда кадр равен 1/герцовке монитора, а не работе; `mailbox` не блокирует, и цикл обгоняет
  монитор (это и есть «vsync выключен, кадры максимальные»). Подменить для проверки —
  `TRY_PRESENT_MODE=immediate|mailbox|fifo`.
- **`s run` меньше `s all`** на загрузку, компиляцию скрипта и выход — это не потерянные кадры.
- **Строка `machine:` называет адаптер.** `(NVIDIA GeForce RTX 3050 Laptop GPU)` — это 3050;
  без имени в скобках `nvidia-smi` не ответил, и нельзя поручиться, что прогон шёл на ней:
  `Vulkan device:` в `logs/engine-*.log` называет адаптер, который выбрал движок. На этой
  машине так и случилось: userspace-библиотеки NVIDIA 620.85 против загруженного модуля ядра
  620.73, `NVML: Driver/library version mismatch` — Vulkan видит только Intel UHD, и 24
  лампы в 1080p дают ~30 fps вместо сотен на 3050.
  Если `s run` разошёлся с `--seconds` больше чем на кадр, значит окно посчитано неверно.
- **`max` шумит**: один прогон может поймать системный хитч. Смотреть `1% low`, и `--repeats`
  для сравнений.
- **`--steps` в реальном времени не действует** — шаги берутся из часов; скрипт об этом
  предупредит.
