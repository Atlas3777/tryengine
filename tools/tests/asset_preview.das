options gen2
options relaxed_assign = false
options gc

require tryeditor/panels/assets/AssetPreview
require TryEditor

require imgui
require imgui_app_headless
require imgui/imgui_boost_runtime
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_boost_v2
require math

//! Asset previews are one widget set per kind, drawn once per frame. This checks the pure
//! fitting math, the source-head read of text previews and renders every kind in a headless
//! ImGui context: a widget call site that renders twice per frame panics, so the render pass
//! is the regression check for the preview layout.
//!
//! The image path stops at guid 0 on purpose: the descriptor bindings need the editor context,
//! which a headless test does not have. `tools/agent/editor-check.sh` and the editor itself
//! cover the loaded-texture path.

var g_ok = true

def private Check(condition : bool; what : string) {
    if (!condition) {
        print("FAIL: {what}\n")
        g_ok = false
    }
}

def private RenderPreview(path : string; ext : string; guid : uint64; frames : int) {
    let ext_key = asset_ext_key(ext)
    for (frame in range(frames)) {
        begin_frame()
        NewFrame()
        window(TEST_PREVIEW_WIN, (text = "asset preview", closable = false, flags = ImGuiWindowFlags.None)) {
            DrawAssetPreview(path, ext_key, guid, uint64(frame + 1), float2(320.0f, 150.0f))
        }
        Render()
        end_of_frame()
    }
}

def private CheckFit() {
    let wide = FitPreviewSize(float2(2048.0f, 1024.0f), float2(200.0f, 150.0f))
    Check(abs(wide.x - 200.0f) < 0.01f && abs(wide.y - 100.0f) < 0.01f,
          "a wide texture fills the width and keeps the aspect")
    let tall = FitPreviewSize(float2(256.0f, 512.0f), float2(200.0f, 150.0f))
    Check(abs(tall.x - 75.0f) < 0.01f && abs(tall.y - 150.0f) < 0.01f,
          "a tall texture fills the height and keeps the aspect")
    let small = FitPreviewSize(float2(64.0f, 64.0f), float2(200.0f, 150.0f))
    Check(abs(small.x - 150.0f) < 0.01f && abs(small.y - 150.0f) < 0.01f,
          "a small texture is enlarged to the box")
    let unknown = FitPreviewSize(float2(0.0f, 0.0f), float2(200.0f, 150.0f))
    Check(unknown.x == 0.0f && unknown.y == 0.0f, "an unknown size has no fit")
}

def private CheckTextHead() {
    let head = ReadAssetTextHead("engine_content/shaders/Standard.slang", 4096)
    Check(!empty(head), "the shader source head is readable")
    let short = ReadAssetTextHead("engine_content/shaders/Standard.slang", 64)
    Check(!empty(short), "a short head keeps the first lines")
    Check(length(short) <= 64, "a short head does not exceed the byte limit")
    Check(empty(ReadAssetTextHead("does/not/exist.slang", 64)), "a missing file has no head")
}

[export]
def main() : int {
    CheckFit()
    CheckTextHead()

    CreateContext(null)
    DisableIniPersistence()
    imgui_headless_init_fonts()
    imgui_headless_set_display_size(420.0f, 320.0f)

    // One kind per frame, repeating a few frames: the preview is a single-instance widget set.
    // The path selects the kind only: at guid 0 nothing is loaded, so the font and mesh cases
    // do not need a real file, exactly like the texture case stops before the descriptor
    // binding above. The scene and prefab fixtures are real and are spawned by scene_spawn.das.
    RenderPreview("tools/tests/fixtures/assets/logo.png", ".png", 0ul, 3)
    RenderPreview("tools/tests/fixtures/assets/preview.ttf", ".ttf", 0ul, 2)
    RenderPreview("tools/tests/fixtures/assets/preview.glb", ".glb", 0ul, 2)
    RenderPreview("engine_content/shaders/Standard.slang", ".slang", 0ul, 3)
    RenderPreview("editor/assets/materials/grid.mat", ".mat", 0ul, 2)
    RenderPreview("tools/tests/fixtures/content/sample.scene", ".scene", 0ul, 2)
    RenderPreview("tools/tests/fixtures/content/sample.prefab", ".prefab", 0ul, 2)
    RenderPreview("README.md", ".md", 0ul, 2)
    DestroyContext(null)

    if (!g_ok) {
        return 1
    }
    print("ASSET PREVIEW OK\n")
    return 0
}
