# Бенчмарк кадра

`tools/bench.sh` отвечает на вопрос «сколько fps и насколько плавно будет у игрока».
Отдельное приложение `bench/` (цель `bench`, бинарник `<build>/bin/bench`) собирает те же
системы, что `game_client`, но скрипт читает **с диска**: пак и `script_pak` не нужны, правка
`tools/bench/EntryPoint.das` действует со следующего прогона.

Бенчмарк запускает **реальные сцены**: сцену составляют в редакторе, как обычную, и вешают на
любую её сущность компонент `Benchmark` (`tools/bench/BenchRunner.das`). Его `[on_attach]`
открывает окно замера, а геометрия, свет, камера, физика и остальные скрипты берутся из самой
сцены. Хост загружает документ тем же `Loader`/`Scene::Load`, что игра и редактор, и зовёт
тот же `GameLogic.Update`, что и `GameUpdate`: порядок систем не дублируется в бенчмарке.
Хост не устанавливает input source: движковый ввод без источника инертен, поэтому
`GameLogic.Update` идёт тем же списком систем, но устройства не сэмплируют. Фиксированное
число шагов на кадр задаёт движковый `Physics.SetFixedSteps`, а UI-кадр входит в тот же
`GameLogic.Update`.

## Быстрый старт

1. В редакторе соберите сцену и добавьте ей компонент `Benchmark` (Inspector → Add component).
   Поля компонента: `seconds`, `warmup_s`, `frames`, `warmup_frames`, `steps`, `capture_mb`.
2. Сохраните сцену, например `game/content/bench.scene`.
3. Запустите:

```bash
tools/bench.sh --scene game/content/bench.scene
tools/bench.sh --scene game/content/bench.scene --quick      # 3 с, проверить, что живой
tools/bench.sh --scene game/content/bench.scene --seconds 60 --offscreen
tools/bench.sh --scene game/content/bench.scene --sweep seconds=5,10
```

Без `--scene` берётся `game/content/bench.scene` (или `TRY_BENCH_SCENE`). Сцена без
`Benchmark` не запускается: хост пишет ошибку и выходит. В редакторе Play с этим компонентом
безопасен — без хоста бенчмарка `[on_attach]` ничего не делает.

Сборку скрипт делает сам (`--no-build` — пропустить); руками —
`tools/agent/build.sh bench --release`. Запускать из корня репозитория: `bench` открывает
`project.das_project`, `editor/assets`, `game/content` и `logs/` по относительным путям.
В программу бенчмарка компилируются и игровые скрипты (`game/Game`, `game/GameLogic`), поэтому
в сцене работают любые компоненты и скрипты, которые умеет сохранить редактор. Кадр выполняет
`GameLogic.Update`: система в реальном времени (`steps = 0`) идёт по часам игры,
фиксированный режим (`steps > 0`) — без продвижения настенных часов.

## Запуск из агента

Агент гоняет тот же `tools/bench.sh`, но не из своей bash-песочницы: там нет `/dev/dri`, и
Vulkan падает в llvmpipe. Для этого в профиле DSH стоит второй MCP-сервер — `tryengine-bench`
из бандла `tools/agent/dsh-mcp-tryengine` (`bench-mcp.py`). Это процесс хоста, вне песочницы:
он видит GPU и рабочий стол.

```
mcp__tryengine-bench__run  args = ["--scene", "game/content/bench.scene", "--size", "1920x1080", "--offscreen"]
mcp__tryengine-bench__run  args = "--scene game/content/bench.scene --quick"
mcp__tryengine-bench__run  args = ["--scene", "game/content/bench.scene", "--repeats", "3", "--save"], timeout_s = 300
```

`args` — флаги `bench.sh` (массив или одна строка, как в шелле), `timeout_s` — предел на
прогон (по умолчанию 900). Ответ — тот же отчёт целиком плюс шапка:

```
$ tools/bench.sh --scene game/content/bench.scene --size 1920x1080 --offscreen
machine: /dev/dri card0 card1 renderD128 renderD129 (NVIDIA GeForce RTX 3050 Laptop GPU)
exit: 0  wall: 25.8 s
```

Строка `machine:` — проверка, что прогон был на железе: из песочницы там честно написано
`no /dev/dri — this process is sandboxed, the numbers are llvmpipe`. Ответ длиннее 60 КБ
обрезается сверху — хвост со сводкой сохраняется всегда.

## Что в кадре

Сцена — это документ редактора. Что на экране, задают её сущности и их компоненты: меши,
материалы, источники света, `SceneSettings`, `Sky`, `Terrain`/`TerrainSnow`, `Camera`,
`RigidBody`/коллайдеры, префабы и скрипты. Приложение `bench` поднимает те же системы и
загружает сцену через `Loader`, поэтому кадр бенчмарка — кадр контента, а не собранная в коде
декорация. Отчёт печатает путь сцены строкой `scene:`.

По умолчанию прогон идёт **в реальном времени, как у игрока**:

- vsync выключен, кадры не ограничены, `--seconds` — настенные секунды: 20 с = 20 с прогона;
- физика на своём фиксированном шаге 1/60: `BeginFixedFrame` → `while (NextFixedStep()) Step()` →
  `EndFixedFrame`, поэтому шагов на кадр столько, сколько даёт реальная дельта (на 350 fps это
  0.17, то есть один тик на шесть кадров — как в игре);
- `Schedule::Tick`, физика и `Ecs::DispatchScripts` идут на каждом тике; поза рендера
  интерполируется по `Physics::FixedAlpha()`, поэтому 60 Гц симуляция выглядит гладко на
  350 Гц экране.

Сцена — функция **шагов симуляции**, а не времени кадра: таймеры, скрипты и форма физической
сцены на шаге N одинаковы на любой машине, поэтому прогоны сравнимы, хотя число кадров разное.
Окно замера открывается после `warmup_s`; если в сцене есть `Terrain`, оно ждёт
`Terrain::IsSettled`, то есть все чанки уже построены.

## Ручки

Поля компонента `Benchmark` — значения по умолчанию сцены. Флаги ниже переопределяют их на
один прогон через `TRY_BENCH_*`; без флага остаётся значение из сцены.

| флаг | переменная | дефолт сцены | что делает |
| --- | --- | --- | --- |
| `--scene PATH` | `TRY_BENCH_SCENE` | `game/content/bench.scene` | сцена редактора; путь можно писать как `game/content/x.scene`, `content/x.scene` или `x.scene` |
| `--seconds S` | `TRY_BENCH_SECONDS` | `20` | окно замера, настенные секунды (в реальном времени) |
| `--warmup S` | `TRY_BENCH_WARMUP_S` | `2` | прогрев в секундах до окна (в фиксированном режиме по умолчанию превращается в кадры) |
| `--frames N` | `TRY_BENCH_FRAMES` | `0` | `> 0` — фиксированный режим, окно в кадрах |
| `--warmup-frames N` | `TRY_BENCH_WARMUP` | `60` | кадров прогрева в фиксированном режиме |
| `--steps N` | `TRY_BENCH_STEPS` | `1` | шагов симуляции на кадр в фиксированном режиме |
| — | `TRY_BENCH_CAPTURE_MB` | `64` | бюджет кадр-лога, мегабайты |
| `--size WxH` | `TRY_BENCH_SIZE` | `1280x720` | разрешение окна и картинки |
| `--offscreen` | `TRY_BENCH_OFFSCREEN` | `0` | без swapchain: кадр не ждёт композитора |
| `--fullscreen` | `TRY_BENCH_FULLSCREEN` | `0` | окно без рамок |
| `--show` / `--hide` | `TRY_BENCH_SHOW` | показ | видно ли окно |
| `--repeats N` | — | `1` | прогонов на конфигурацию, берётся медиана |
| `--sweep k=v1,v2` | — | — | по прогону на значение поля: `k` — суффикс `TRY_BENCH_` (`seconds=5,10`) |
| `--save` | — | — | сохранить базу для сравнения (`logs/bench-baseline.tsv`) |
| `--video out.mp4` | — | — | клип измеренных кадров (сам включает `--offscreen` и фиксированный режим) |
| `--quick` | — | — | `--seconds 3` |
| `--upscaler V` | `TRY_UPSCALER` | `off` | `taa`, `dlss-quality`, `dlss-dlaa`, `performance`, … |
| `--dlss-preset V` | `TRY_DLSS_PRESET` | — | `transformer`, `convolutional`, `j`/`k`/`m` |
| `--csm-cascades N` | `TRY_CSM_CASCADES` | — | число каскадов CSM (если сцена включает `csm`) |
| `--csm-distance M` | `TRY_CSM_DISTANCE` | — | дальность теней CSM |
| `--ray-trace` | `TRY_RAY_TRACE` | `0` | референсный трассировщик вместо растрового пути |
| `--no-rt` | `TRY_NO_RT` | `0` | путь без ray tracing |
| `--repeats` / `--save` | — | — | см. «Сравнение прогонов» |

Сценарии, на которые флаги рассчитаны:

```bash
tools/bench.sh --scene game/content/bench.scene --sweep seconds=5,10 --offscreen
tools/bench.sh --scene game/content/bench.scene --upscaler dlss-quality --offscreen
tools/bench.sh --scene game/content/bench.scene --ray-trace --offscreen
tools/bench.sh --scene game/content/bench.scene --frames 1200 --offscreen  # fixed A/B
```

Экспозиция, SSAO, bloom и выбор ray-query/CSM у солнца живут в компонентах сцены
(`SceneSettings`, `DirectionalLight`); меняйте их в редакторе, а не флагами бенчмарка.

## Фиксированный режим

`--frames N` (и `--video`) переключают цикл: **`steps` шагов симуляции на кадр**, окно
считается в кадрах, камера и объекты идут от номера тика. Экран при этом идёт ускоренно (на
350 fps — в шесть раз), и fps оттуда — не игроцкий. Зато работа каждого прогона на любой машине
одинаковая — это режим для A/B-регрессий, кадр-лога и видео.

## Что печатает отчёт

```
== benchmark ==
scene       game/content/bench.scene
settings    seconds=20 warmup_s=2 frames=0 warmup_frames=60 steps=1 capture_mb=64, 1920x1080
frame       offscreen 1920x1080, no swapchain: the frame cost is GPU + CPU work, not the monitor
note        real time: physics steps at 60 Hz whatever the frame rate, frames are unlimited,
            the window is wall clock — this is what a player gets with vsync off
scene                   frames  fps mean  1% low 0.1% low |  ms mean     p95     p99     max |  s run  s all
bench                     6932     346.6   262.6     204.0 |    2.885   3.432   3.609   5.426 |  20.00   25.5

== where the frame goes ==
-- bench (frame mean 2.885 ms)
   scene: game/content/bench.scene
   settings: seconds=20 warmup_s=2 frames=0 warmup_frames=60 steps=1 capture_mb=64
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
| `s all` | весь процесс: загрузка сцены, компиляция скрипта, прогон, выход |

`where the frame goes` — две разные вещи:

- **фазы**: прямые дети корня кадра, их `total ms` складываются с `outside the phases` (время
  самого цикла между фазами) ровно в 100% `frame mean`. Это ответ «на что ушёл кадр»;
- **hottest self time**: время функции без детей, проценты намеренно пересекаются (вложенная
  зона сидит внутри родителя). Это ответ «что открыть в профайлере».

`gpu pass` — отдельные часы (таймстемпы GPU), с CPU-процентами не складываются. Если
`gpu busy` близко к 100% кадра, упор в GPU, и CPU в это время ждёт (`Render.WaitFence`); если
`gpu busy` много меньше кадра, упор в CPU или в презентацию.

Цена теней в сцене зависит от того, что в ней выбрано: луч (`RayQuery` в `Standard.slang`,
сборка TLAS в `RT.Tlas`) или CSM-карты (`SceneSettings.csm`, четыре слоя 2048² плюс
3x3 PCF). Строка `CSM` в отчёте — цена карт; при луче она пуста, а цена запроса лежит в
`Opaque`. `--csm-cascades`/`--csm-distance` двигают уже выбранные карты.

## Сравнение прогонов

```bash
tools/bench.sh --scene game/content/bench.scene --repeats 3 --save   # медиана трёх, база
tools/bench.sh --scene game/content/bench.scene                      # дельта среднего кадра
tools/bench.sh --scene game/content/bench.scene --sweep seconds=5,10 # таблица по значениям
```

База хранит средний кадр на конфигурацию и помечена `# bench summary v2`: старый файл
сравнивался по p50 и не подходит — отчёт об этом скажет и попросит перезаписать.

## Кадр-лог и профайлер

Каждый прогон оставляет `logs/profiler-<дата>.tryprof` — путь печатается в конце. Его
открывает панель **Profiler** в редакторе (`Load latest`) и разбирает
`tools/prof-report.sh <capture>` (у него есть `--tsv` для машинного сравнения). Профайлер
включает скрипт сцены сам, после прогрева, поэтому загрузка сцены в кадр-лог не попадает.

## Видео

```bash
tools/bench.sh --scene game/content/bench.scene --video logs/bench.mp4
tools/bench.sh --scene game/content/bench.scene --video logs/pool.mp4 --seconds 10
```

Кадры замера уходят по fifo прямо в ffmpeg (BGRA8, без промежуточных файлов). Запись стоит
readback и работу кодера, поэтому числа берутся из прогона без неё.

## Снимок кадра

```bash
tools/bench.sh --scene game/content/bench.scene --shot logs/frame.ppm --size 1920x1080 --frames 300
ffmpeg -i logs/frame.ppm logs/frame.png   # конвертация без потерь
```

`--shot out.ppm` пишет **последний измеренный кадр** без кодировщика: PPM из выгрузки BGRA8,
пиксель в пиксель то, что нарисовал движок. `--video` для судейства о картинке не годится:
mpeg4 4:2:0 сглаживает ровно те края, про которые вопрос.

Правило снимка — **нативное разрешение, без апскейла**:

- `--shot` включает `--offscreen` (композитор отдаёт окно, а не кадр) и снимает
  `TRY_UPSCALER`, если апскейл не попросили явно: кадр из 1280x720, растянутый DLSS или
  билинейкой, — это ответ «как выглядит апскейл», а не «как выглядит кадр». Явный
  `--upscaler` рядом с `--shot` апскейл возвращает;
- `--frames` + сцена с неподвижной камерой (или её собственным детерминированным скриптом)
  делают снимок воспроизводимым: в реальном времени «последний кадр» у двух прогонов — разные
  кадры сцены, и A/B по картинке сравнивает сцену, а не рендер;
- размер — `1920x1080` (`--size`), как и любой замер производительности.

## Требования и грабли

- **Нужен проект игры в `game/`.** Как и редактору, `bench` компилирует `game/Game` и
  `game/GameLogic`, чтобы сцена могла использовать любые игровые скрипты и компоненты. Без
  `game/` создайте его из шаблона: `cp -r game.example game`.
- **Нужен настоящий GPU.** В песочнице агента нет `/dev/dri`, Vulkan падает в llvmpipe, а
  llvmpipe на этой машине нестабилен: прогон может упасть в `lp_rast_shade_quads_mask_sample`.
  Числа оттуда — дым-тест, не замер. Агент поэтому гоняет прогон через MCP
  `tryengine-bench` (см. «Запуск из агента»).
- **Сцена должна существовать.** Путь `--scene` разрешается как документ редактора:
  `game/content/x.scene`, `content/x.scene`, `x.scene` или абсолютный путь; файл должен
  иметь рядом `.uid` (его заводит редактор/первый скан). Без компонента `Benchmark` прогон
  сразу завершается ошибкой, без ожидания таймаута.
- **Режим презентации** печатается строкой `Vulkan present mode: ...`. `fifo` ждёт vblank, и
  тогда кадр равен 1/герцовке монитора, а не работе; `mailbox` не блокирует, и цикл обгоняет
  монитор (это и есть «vsync выключен, кадры максимальные»). Подменить для проверки —
  `TRY_PRESENT_MODE=immediate|mailbox|fifo`.
- **`s run` меньше `s all`** на загрузку сцены, компиляцию скрипта и выход — это не потерянные
  кадры.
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
- **Правка сцены и `Benchmark` в редакторе** действует со следующего запуска `bench`; сцена
  бенчмарка не обязана попадать в `script_pak` — `bench` читает и сцену, и скрипты с диска.
