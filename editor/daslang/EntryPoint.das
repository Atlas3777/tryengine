options gen2

options gc = true
options persistent_heap
options intern_strings
options relaxed_assign = false

require tryengine/core/Engine
require tryengine/ecs/LiveEcs

require tryengine/render/Render
require tryeditor/core/EditorUI
require tryeditor/core/Editor

require tryengine/world/Scene
require tryengine/core/Input
require game/Game
// The Benchmark component is authored in scenes here and started by the bench application.
require bench/BenchRunner
