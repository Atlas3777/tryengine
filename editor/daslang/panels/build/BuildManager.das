options gen2
options relaxed_assign = false

module BuildManager shared public

require imgui
require imgui/imgui_containers_builtin
require imgui/imgui_widgets_builtin
require imgui/imgui_file_dialog
require imgui/imgui_boost_v2

require strings
require daslib/async_boost
require daslib/coroutines

require tryengine/core/AsyncTaskManager

require TryEditor
require tryeditor/core/EditorActions
require tryengine/core/Profiling
require tryengine/content/FileReader
require tryeditor/core/EditorWindows

var private build_dir : string
var private build_status : string
var private create_status : string

let private SCRIPT_ENTRY = "./game/scripts/Game.das"

//! Build root chosen in BuildSettings. The bundles window builds into the same folder, so the
//! two panels cannot disagree about where a build goes.
def public CurrentBuildDir() : string {
    return build_dir
}

def private ScriptPakPath() : string {
    if (build_dir.empty()) {
        return ""
    }
    var dir = build_dir
    if (ends_with(dir, "/")) {
        dir = slice(dir, 0, length(dir) - 1)
    }
    return "{dir}/script_pak"
}

def private BuildScripts() : bool {
    let path = ScriptPakPath()
    if (path.empty()) {
        build_status = "First, Choose build dir"
        return false
    }
    if (!BuildScriptPak(SCRIPT_ENTRY, path)) {
        build_status = "Build Error script_pak"
        return false
    }
    build_status = "script_pak: {path}"
    return true
}

def private TestScripts() : bool {
    let path = ScriptPakPath()
    if (path.empty()) {
        build_status = "choose build dir"
        return false
    }
    build_status = "test-compile: {path}"
    StartTask(TestScriptPakTask(path))
    return true
}

[async]
def private TestScriptPakTask(path : string) : void {
    let file_size : uint64 <- await(FileReader::GetFileSize(path))
    if (file_size == 0ul) {
        build_status = "script_pak not found: {path}"
    } else {
        let bytes : array<uint8> <- await(FileReader::ReadFile(path, 0ul, uint(file_size)))
        if (TestCompileScriptPak(bytes)) {
            build_status = "test-compile: OK"
        } else {
            build_status = "test-compile: error (see. log)"
        }
    }
}


// Build steps: bundles and script_pak with a test compile. Create Build runs them in order
// and a failed step stops the build. What gets loaded is decided by `game/bundles`, not by
// this window: there is no scene list here any more.
def private AssetPaksStep(dir : string) : bool {
    CreateBuild(dir)
    build_status = "bundles -> {dir}/bundles"
    return true
}

def private ScriptPakStep() : bool {
    if (!BuildScripts()) {
        return false
    }
    return TestScripts()
}

def private SelectBuildDir(dir : string) {
    build_dir = dir
    build_status = ""
    create_status = ""
}

def private CreateBuildAction() {
    if (build_dir.empty()) {
        create_status = "choose build dir"
        return
    }
    build_status = ""
    create_status = ""

    if (!AssetPaksStep(build_dir)) {
        create_status = "Build: stopped at the bundles step"
        return
    }
    if (!ScriptPakStep()) {
        create_status = "Build: stopped at the script pak step"
        return
    }
    create_status = "Build: OK"
}


[profile]
def DrawBuildManager(){
    EditorWindows::BeforeWindow(BUILD_MAN, "BuildSettings", "Build Settings")
    window(BUILD_MAN, (text = "BuildSettings", closable = true, flags = ImGuiWindowFlags.NoCollapse)) {
        EditorWindows::AfterWindowBegin("Build Settings")
        if (!build_dir.empty()){
            text("{build_dir}");
        }
        text("Build root: bundles/ and script_pak");
        if (button(SELECT_BUILD_DIR, (text = "SELECT BUILD DIR"))){
            open_editor_file_dialog(
                FileDialogConfig(
                    title = "SELECT BUILD DIR",
                    mode = FileDialogMode.pick_dir
                ),
                @(path : string, ctx : string) : void {
                    SelectBuildDir(path)
                })
        }

        if (button(BUILD_CREATE, (text = "Create Build"))) { CreateBuildAction() }
        if (!create_status.empty()) {
            text("{create_status}");
        }

        separator()
        if (button(BUILD_SCRIPTS, (text = "Rebuild Script Pak"))) { BuildScripts() }
        same_line()
        if (button(TEST_SCRIPTS, (text = "Test Compile Scripts"))) { TestScripts() }
        if (!build_status.empty()) {
            text("{build_status}");
        }

    }
}
