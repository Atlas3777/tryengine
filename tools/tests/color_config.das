options gen2
options relaxed_assign = false

//! Colours are packed `ubyte4` values, and the config layer treats them as base types:
//! `CF` writes `u8x4 = [r g b a]`, `from_CF` reads the same bytes back, and `read_config`
//! accepts the text. This is what a component field and a material parameter both travel
//! through, so a round-trip failure silently loses a colour on save.

require tryengine/content/ConfigFormat
require tryengine/content/ConfigFormatBoost
require strings

var g_failures = 0

def private Check(condition : bool; what : string) {
    if (!condition) {
        print("FAIL: {what}\n")
        g_failures++
    }
}

struct private Palette {
    tint : ubyte4 = ubyte4(1, 2, 3, 4)
    glow : ubyte3 = ubyte3(5, 6, 7)
}

[export] def main() : int {
    var value <- Palette()
    var node = CF(value)
    let text = write_config(node)

    Check(find(text, "u8x4") >= 0, "ubyte4 is written as u8x4")
    Check(find(text, "u8x3") >= 0, "ubyte3 is written as u8x3")
    Check(find(text, "[1 2 3 4]") >= 0, "channels are decimal bytes")

    var error = ""
    var parsed = read_config(text, error)
    Check(empty(error), "text parses back: {error}")
    Check(parsed != null, "parsed document is present")
    if (parsed != null) {
        var back <- Palette()
        back = from_CF(parsed, type<Palette>)
        Check(back.tint.x == 1 && back.tint.y == 2 && back.tint.z == 3 && back.tint.w == 4, "tint survives")
        Check(back.glow.x == 5 && back.glow.y == 6 && back.glow.z == 7, "glow survives")
    }

    if (g_failures == 0) {
        print("OK: colour config round-trip\n")
    }
    return g_failures == 0 ? 0 : 1
}
