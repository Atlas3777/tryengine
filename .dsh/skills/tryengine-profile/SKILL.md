---
name: tryengine-profile
description: 'Профилирование tryengine: модель кадра, как добавить замер в C++ и daslang, запись и чтение кадр-лога (tools/prof-report.sh), бенчмарк через tryengine-bench MCP и когда замер — отдельный шаг.'
---

# tryengine: профилирование

Читай, когда просят «посмотреть производительность», добавляешь заметную по стоимости
функцию или разбираешь чужой кадр-лог.

## Модель

- `Profiler` — синглтон в `engine/core/Profiler.hpp`; `steady_clock`, вложенный стек на
  поток, наружу токен `uint64`. Кадр задаёт профайлер:
  `TRY_PROFILE_BEGIN_FRAME(name)` / `TRY_PROFILE_END_FRAME()`; у корня `start_ms == 0`,
  его длительность — время кадра.
- Событие: `scope`, `start_ms`, `duration_ms`, `parent`, `depth`, `kind` (cpu/gpu). Агрегаты
  по зонам — сумма по кадрам и `calls/min/max`; история не обрезается до `Reset()`.
- GPU-пассы `RenderGraph::Execute` оборачивает сам (имя `IRenderPass::Name()`); свою
  CPU-зону вокруг пасса не ставь.
- В daslang — `tryengine/core/Profiling`: `[profile]` на функции (оборачивает тело, ранний
  `return` закрывает по `defer`) или ручная пара `ProfileBegin`/`ProfileEnd`.
  Аннотации одной строкой через запятую: `[export, profile]`.

## Куда ставить

Называй зону по фазе (`Physics.Step`, `Assets.ImportGlTF`, `Render.Graph`), а не по строке
кода: одинаковое имя в разных местах суммируется. Не оборачивай уже названные ожидания и
GPU-пассы; в горячем цикле на сотни тысяч вызовов мерь снаружи и дели. Дерево рабочего
кадра: `EditorApp::Run`/`GameApp::Run` → `Input.PollEvents`, `Async.Pull`,
`EngineUpdate`, `EditorUpdate`/`GameUpdate`, `Async.Submit`, `Render` (`WaitFence`,
`Acquire`, `Graph`, `Submit`, `Present`). Внутри `Render.Graph` — панели редактора.

`TRY_PROFILE_ENABLED=0` убирает замеры на этапе компиляции.

## Запись и чтение

- `TRY_PROFILE_CAPTURE=1 ./build-release/bin/editor` (10–20 с, потом закрыть);
  `game_client` пишет всегда, `TRY_PROFILE_CAPTURE=0` выключает.
- `tools/prof-report.sh` читает свежий `logs/*.tryprof` тем же `Profiler::ImportLog`, что и
  редактор: duration/перцентили кадра, зоны по total и **self**, самые долгие кадры с
  содержимым.
- Порядок разбора: `self` корня (неинструментированный код — добавь зону и повтори);
  ожидания `Render.WaitFence/Acquire/Present` (это очередь презентации, оптимизировать
  код бессмысленно); `slowest frames` (self кадра — виновник, max зоны — худший вызов);
  в редакторе `DrawEditor` + панели + ImGui — значимая доля кадра.
- В панели Profiler: `Record` — память, `Save to logs` — выгрузить, `Capture to file` —
  поток в `logs/` (`.tryprof` + `.txt` со статусом раз в секунду), `Open latest`. Закрывай
  панель, когда не смотришь: она показывает собственную цену. Навигация — слайдер окна,
  зум `Ctrl`+колесо, контекстное меню зоны/кадра.
- Запись идёт с задержкой `kProfilerCaptureDelayFrames`, хвост дописывается на `StopCapture`;
  `Export` пишет только память, `Capture` — оба файла на ходу. Кадр-лог в µs, вызов короче
  микросекунды округляется в 0.

## Бенчмарк

`tools/bench.sh` (приложение `bench`) компилирует `tools/bench/EntryPoint.das` с диска,
загружает сцену редактора (`--scene PATH`, по умолчанию `game/content/bench.scene`) через
`Loader`/`Scene::Load` и крутит её кадровый цикл. Окно замера открывает компонент
`Benchmark` (`tools/bench/BenchRunner.das`), повешенный на сущность сцены: его `[on_attach]`
стартует замер, поля `seconds`/`warmup_s`/`frames`/`warmup_frames`/`steps`/`capture_mb` —
дефолты сцены, CLI (`--seconds`, `--frames`, `--sweep`, `--repeats`, `--save`, `--offscreen`,
`--video`, `--shot`, `--upscaler`, `--ray-trace`) их переопределяет. Полный список и
семантика — `tools/bench/README.md`, не копируй его сюда.

- Реальный режим (`--seconds`) — как у игрока: vsync выключен, физика фиксированным клоком,
  поза интерполируется; `--frames N` — фиксированный шаг на кадр для A/B, кадр-лога и
  `--video`. A/B сравнивай только в фиксированном режиме.
- `--shot` — нативный PPM последнего кадра без апскейла; `--video` — mp4 (ffmpeg, crf20,
  может мылить). Смотреть картинку — через `--shot`, переводить в PNG без потерь.
- Отчёт: средний fps, 1%/0.1% low, p95/p99/max, разбор кадра по фазам (сумма 100%), топ
  зон по self. Презентация (`fifo`) может упираться в vblank: средний кадр = 1/герцовке
  монитора, это не работа GPU. `--offscreen` убирает acquire/present.
- `--save` пишет базу `logs/bench-baseline.tsv`; следующий прогон сравнивает с ней. Формат
  `bench summary v2`.
- **GPU есть только у MCP `tryengine-bench`**: bash-песочница без `/dev/dri` даёт llvmpipe,
  её цифры не сравнивают. Запуск — инструмент `run` с `args` как флаги `bench.sh`; сервер
  живёт в `tools/agent/dsh-mcp-tryengine`, видит GPU и рабочий стол. Правка `bench.sh`
  применяется сразу, правка сервера — после перезапуска бандла.

## Отдельный шаг

Профилирование — не часть реализации. Агент заканчивает фичу и говорит, где стоят зоны и
что записывать; человек запускает GUI-прогон/бенчмарк и присылает вывод; агент разбирает и
предлагает следующий шаг. Не запускай GUI-редактор сам и не приписывай профилирование к
«готово»: результат фичи не зависит от того, успел ли кто-то посмотреть числа.

## Грабли

- llvmpipe: ~110 fps и `ImGUI` в 60% кадра — структура дерева показательна, абсолютные
  значения нет.
- GPU-время не сравнивай с CPU: у GPU-строк `start` — от первого таймстемпа кадра; смотри
  `duration`.
- Повтор структуры кадра пишется записью `Repeat`; `Export` ≠ `Capture`.
- `uint64` в daslang печатается в hex — приводи к `int64`/`int` для UI.
- Панель строит дерево по `parent`; GPU-пассы на корне, UI-панели под `Render.Graph`.
