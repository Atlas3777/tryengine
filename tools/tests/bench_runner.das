options gen2
options relaxed_assign = false

//! Benchmark trigger: a `Benchmark` script in a scene document round-trips its authored fields
//! and starts the run from [on_attach] only when the bench host enabled it. An editor Play
//! session compiles the same script without enabling the host, so the component must stay
//! inert there.

require strings
require tryengine/core/Time
require tryengine/ecs/Ecs
require tryengine/world/Scene
require bench/BenchRunner

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

def private SceneText() : string {
    var text = "version: u32 = 2\n"
    text += "kind: string = \"scene\"\n"
    text += "nodes: Node[] = [\n"
    text += "\t\{\n"
    text += "\t\tcomponents: Component[] = [\n"
    text += "\t\t\tName = \{\n\t\t\t\tvalue: string = \"Bench Trigger\"\n\t\t\t\}\n"
    text += "\t\t]\n"
    text += "\t\tscripts: Script[] = [\n"
    text += "\t\t\tBenchmark = \{\n"
    text += "\t\t\t\tcapture_mb: i32 = 16\n"
    text += "\t\t\t\tframes: i32 = 5\n"
    text += "\t\t\t\tseconds: f32 = 12.5\n"
    text += "\t\t\t\tsteps: i32 = 2\n"
    text += "\t\t\t\twarmup_frames: i32 = 10\n"
    text += "\t\t\t\twarmup_s: f32 = 1.5\n"
    text += "\t\t\t\}\n"
    text += "\t\t]\n"
    text += "\t\}\n"
    text += "]\n"
    text += "relations: Relation[] = []\n"
    return text
}

[export]
def main() : int {
    let text = SceneText()

    // Editor Play: the host never called EnableHost, so the script is present but inert.
    Check(Scene::LoadText(text, "bench", "game/content/bench.scene"), "the scene applies in an editor-like host")
    Check(!BenchRunner::IsAttached(), "the Benchmark script does not start without the bench host")
    Check(BenchRunner::StepsPerFrame() == 0, "an inert trigger reports no fixed-mode steps")

    // Bench app: the host enables the trigger, then the scene load starts the run.
    TimeInit()
    BenchRunner::EnableHost()
    Check(Scene::LoadText(text, "bench", "game/content/bench.scene"), "the scene applies in the bench host")
    Check(BenchRunner::IsAttached(), "the Benchmark script starts from on_attach")
    let description = BenchRunner::Describe()
    Check(find(description, "seconds=12.5") >= 0, "the authored seconds field reaches the run")
    Check(find(description, "frames=5") >= 0, "the authored frames field reaches the run")
    Check(find(description, "steps=2") >= 0, "the authored steps field reaches the run")
    Check(find(description, "capture_mb=16") >= 0, "the authored capture budget reaches the run")
    Check(BenchRunner::StepsPerFrame() == 2, "the fixed mode uses the authored steps per frame")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
