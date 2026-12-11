options gen2
options relaxed_assign = false

//! A bundle document is one file read by two sides: the editor window writes it
//! (`tryeditor/panels/build/BundleWindow`) and the build packs it (`BuildSystem`). This checks the half the
//! panel owns — how a kind and a default key follow from a path, what the reader accepts and
//! what it rejects, and that writing and reading back the same document is lossless. The
//! build's own half (dependencies, hoisting, nested prefabs) is only reachable through a
//! packed build, so it is not covered here.

require daslib/fio
require tryeditor/panels/build/BundleWindow

let kUiBundle = "version: u32 = 1\nname: string = \"ui\"\nassets: AssetRef[] = [\n\t\{\n\t\tkey: string = \"ui/body.ttf\"\n\t\tpath: string = \"game/assets/fonts/body.ttf\"\n\t\}\n\t\{\n\t\tkey: string = \"ui/ui.mat\"\n\t\tpath: string = \"game/data/materials/ui.mat\"\n\t\}\n]\n"

let kMainBundle = "version: u32 = 1\nname: string = \"main\"\nrequires: string[] = [\n\t\"ui\"\n]\ndocuments: DocumentRef[] = [\n\t\{\n\t\tkey: string = \"new_scene.scene\"\n\t\tpath: string = \"game/content/new_scene.scene\"\n\t\}\n]\nassets: AssetRef[] = [\n]\n"

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private ParseOrFail(text : string) : BundleDocument {
    var error = ""
    var doc <- BundleWindow::ParseBundleDocument(text, error)
    Check(empty(error), "a document parses ({error})")
    return <- doc
}

def private Rejects(text : string; what : string) {
    var error = ""
    let doc <- BundleWindow::ParseBundleDocument(text, error)
    Check(!empty(error), what)
}

def private CheckKinds() {
    Check(BundleWindow::BundleKindOfPath("game/content/a.scene") == "scene", "a .scene is a document")
    Check(BundleWindow::BundleKindOfPath("game/content/a.prefab") == "prefab", "a .prefab is a document")
    Check(BundleWindow::BundleKindOfPath("game/assets/a.png") == "texture", "a .png is a texture")
    Check(BundleWindow::BundleKindOfPath("game/assets/a.jpg") == "texture", "a .jpg is a texture")
    Check(BundleWindow::BundleKindOfPath("game/assets/a.jpeg") == "texture", "a .jpeg is a texture")
    Check(BundleWindow::BundleKindOfPath("game/assets/a.ttf") == "font", "a .ttf is a font")
    Check(BundleWindow::BundleKindOfPath("game/data/a.mat") == "material", "a .mat is a material")
    Check(BundleWindow::BundleKindOfPath("game/data/a.mesh") == "mesh", "a .mesh is a mesh")
    Check(BundleWindow::BundleKindOfPath("game/shaders/a.slang") == "shader", "a .slang is a shader")
    Check(empty(BundleWindow::BundleKindOfPath("game/assets/readme.md")), "an unknown extension has no kind")
    Check(empty(BundleWindow::BundleKindOfPath("game/assets/a")), "a name without extension has no kind")
}

def private CheckDefaultKeys() {
    Check(BundleWindow::BundleDefaultKey("game/assets/ui/logo.png") == "ui/logo.png",
          "a key is the path inside the storage root")
    Check(BundleWindow::BundleDefaultKey("game/content/new_scene.scene") == "new_scene.scene",
          "a scene key drops the domain")
    Check(BundleWindow::BundleDefaultKey("game/data/materials/ui.mat") == "materials/ui.mat",
          "a material key keeps the folder inside data")
    Check(BundleWindow::BundleDefaultKey("game/shaders/Standard.slang") == "Standard.slang",
          "a shader key drops the domain")
    Check(BundleWindow::BundleDefaultKey("engine_content/assets/x.png") == "x.png",
          "an engine asset key drops both segments")
    Check(BundleWindow::BundleDefaultKey("somewhere/else.bin") == "somewhere/else.bin",
          "a path outside the roots stays as it is")
}

def private CheckParse() {
    let ui <- ParseOrFail(kUiBundle)
    Check(ui.version == 1u, "the version is read")
    Check(ui.name == "ui", "the name is read")
    Check(empty(ui.requires), "a bundle without requires has none")
    Check(empty(ui.documents), "a bundle without documents has none")
    Check(length(ui.assets) == 2, "both assets are read")
    if (length(ui.assets) == 2) {
        Check(ui.assets[0].key == "ui/body.ttf", "the first key is read")
        Check(ui.assets[0].path == "game/assets/fonts/body.ttf", "the first path is read")
        Check(ui.assets[1].key == "ui/ui.mat", "the second key is read")
    }

    let main_doc <- ParseOrFail(kMainBundle)
    Check(main_doc.name == "main", "the name of the second document is read")
    Check(length(main_doc.requires) == 1 && main_doc.requires[0] == "ui", "requires are read in order")
    Check(length(main_doc.documents) == 1, "the document entry is read")
    Check(empty(main_doc.assets), "an empty array stays empty")
    if (length(main_doc.documents) == 1) {
        Check(main_doc.documents[0].key == "new_scene.scene", "the document key is read")
    }
}

// The template project's bundle is what a new game starts from: if the UI material leaves it,
// the UI has nothing to draw and no boot request may add it behind the bundle's back.
def private CheckGameBundle() {
    let text = fread("game.example/bundles/game.bundle")
    Check(!empty(text), "game.example/bundles/game.bundle is readable")

    var error = ""
    let doc <- BundleWindow::ParseBundleDocument(text, error)
    Check(empty(error), "the game bundle parses ({error})")
    if (!empty(error)) {
        return
    }
    Check(doc.name == "game", "the game bundle is named game")

    var has_ui_material = false
    for (asset in doc.assets) {
        if (asset.key == "ui/ui.mat") {
            has_ui_material = true
        }
    }
    Check(has_ui_material, "the game bundle carries the UI material")
}

def private CheckReject() {
    Rejects("", "an empty document is rejected")
    Rejects("name: string = \"x\"\n", "a document without version is rejected")
    Rejects("version: u32 = 2\nname: string = \"x\"\n", "an unknown version is rejected")
    Rejects("version: u32 = 1\n", "a document without a name is rejected")
    Rejects("version: u32 = 1\nname: string = \"x\"\nassets: AssetRef[] = [\n\t\{\n\t\tkey: string = \"k\"\n\t\}\n]\n",
            "an entry without a path is rejected")
    Rejects("version: u32 = 1\nname: string = \"x\"\nassets: string = \"no\"\n",
            "an assets field that is not an array is rejected")
}

def private CheckRoundTrip() {
    let ui <- ParseOrFail(kUiBundle)
    let written = BundleWindow::WriteBundleDocument(ui)
    Check(!empty(written), "a document serializes")
    Check(written == BundleWindow::WriteBundleDocument(ui), "writing twice gives the same text")

    var error = ""
    let back <- BundleWindow::ParseBundleDocument(written, error)
    Check(empty(error), "the written document parses back ({error})")
    if (empty(error)) {
        Check(back.name == ui.name, "the name survives a round trip")
        Check(length(back.assets) == length(ui.assets), "the asset count survives a round trip")
        Check(length(back.documents) == length(ui.documents), "the document count survives a round trip")
        if (length(back.assets) == length(ui.assets)) {
            for (i in range(length(ui.assets))) {
                Check(back.assets[i].key == ui.assets[i].key, "asset key {i} survives a round trip")
                Check(back.assets[i].path == ui.assets[i].path, "asset path {i} survives a round trip")
            }
        }
        Check(BundleWindow::WriteBundleDocument(back) == written, "the round trip is stable")
    }
}

def private CheckProblems() {
    var doc <- BundleDocument(file = "ui", version = 1u, name = "ui")
    Check(empty(BundleWindow::BundleProblem(doc)), "an empty bundle is valid")

    doc.name = "other"
    Check(!empty(BundleWindow::BundleProblem(doc)), "a name that differs from the file is a problem")

    doc.name = "ui"
    var first = BundleEntry(key = "dup.png", path = "game/assets/a.png")
    push(doc.assets, first)
    var second = BundleEntry(key = "dup.png", path = "game/assets/b.png")
    push(doc.assets, second)
    Check(!empty(BundleWindow::BundleProblem(doc)), "a key declared twice is a problem")

    doc.assets[1].key = "unique.png"
    Check(empty(BundleWindow::BundleProblem(doc)), "unique keys are valid")

    doc.assets[1].key = ""
    Check(!empty(BundleWindow::BundleProblem(doc)), "an empty key is a problem")

    doc.assets[1].key = "quoted\"key"
    Check(!empty(BundleWindow::BundleProblem(doc)), "a quote in a key is a problem")
}

[export]
def main() : int {
    CheckKinds()
    CheckDefaultKeys()
    CheckParse()
    CheckGameBundle()

    CheckReject()
    CheckRoundTrip()
    CheckProblems()

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
