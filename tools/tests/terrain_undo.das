options gen2
options relaxed_assign = false

//! The terrain stroke is one undo operation. The history stores a heightmap record and calls
//! the terrain layer's hook in both directions; this test drives that hook without an engine
//! context, the same way a heightmap patch would be replayed after a save/reimport.

require tryeditor/panels/scene/UndoRedo

var g_calls : int = 0
var g_last_redo : bool = false
var g_last_guid : uint64 = 0ul
var g_last_record : string = ""
var g_failures : int = 0

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def Restore(guid : uint64; path : string; record : string; redo : bool) : bool {
    g_calls++
    g_last_redo = redo
    g_last_guid = guid
    g_last_record = record
    return true
}

[export]
def main() : int {
    UndoRedo::ClearHistory()
    UndoRedo::SetHeightmapRestoreHook(@@Restore)

    Check(!UndoRedo::CanUndo(), "history starts empty")
    let record = "HMP1 4 4 1\n00000001 3f800000 3f000000\n"
    Check(UndoRedo::PushHeightmapEdit(42ul, "game/assets/terrain.png", record, "Sculpt terrain"),
          "a terrain stroke is recorded")
    Check(UndoRedo::CanUndo(), "the stroke can be undone")
    Check(UndoRedo::UndoTitle() == "Sculpt terrain", "the history title names the stroke")
    Check(UndoRedo::HistorySize() == 1, "one stroke is one operation")

    UndoRedo::Undo()
    Check(g_calls == 1 && !g_last_redo, "undo asks for the before half")
    Check(g_last_guid == 42ul, "undo targets the heightmap")
    Check(g_last_record == record, "undo keeps the whole stroke record")
    Check(!UndoRedo::CanUndo() && UndoRedo::CanRedo(), "the cursor moved to redo")

    UndoRedo::Redo()
    Check(g_calls == 2 && g_last_redo, "redo asks for the after half")
    Check(UndoRedo::CanUndo() && !UndoRedo::CanRedo(), "the cursor moved back")

    if (g_failures == 0) {
        print("OK\n")
        return 0
    }
    print("-- {g_failures} check(s) failed --\n")
    return 1
}
