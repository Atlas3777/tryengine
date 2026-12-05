options gen2
options relaxed_assign = false

//! ConfigFormat parser extensions used by the scene/prefab text: a field may take its own
//! name as the type when the value is an object (`Tag = { ... }`), and an array element may be
//! such a named field (`Component[] = [ Tag = { ... } ]`). The lookahead that tells a named
//! entry from a value must not eat `true`/`false` in a bool array, and comments inside the
//! array must be skipped by both paths.

require strings
require tryengine/content/ConfigFormat

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def Root(text : string) : ConfigFormat::StructField? {
    var error : string
    var root <- read_config(text, error)
    if (!empty(error)) {
        print("  parse error: {error}\n")
        return null
    }
    return <- root
}

[export]
def main() : int {
    // A field without a type annotation: the name is the type.
    var root = Root("Tag = \{ value: string = \"x\" \}\n")
    Check(root != null, "a field without a type parses")
    if (root != null) {
        var obj := root.value as _object
        Check(key_exists(obj, "Tag"), "the field keeps its name")
        if (key_exists(obj, "Tag")) {
            var field = obj["Tag"]
            Check(field != null && field.typeName == "Tag", "the field name becomes the type")
        }
    }

    // An array of named entries: the text scene components/scripts use.
    var list = Root("components: Component[] = [\n  Tag = \{ value: string = \"x\" \}\n  BoxCollider = \{ half_extents: f32x3 = [1 2 3] \}\n]\n")
    Check(list != null, "a list of named entries parses")
    if (list != null) {
        var obj := list.value as _object
        var cf = obj["components"]
        Check(cf != null && cf.value is _array, "the list is an array")
        if (cf != null && cf.value is _array) {
            var arr := cf.value as _array
            Check(length(arr) == 2, "the list keeps both entries")
            if (length(arr) == 2) {
                var first = arr[0]
                var second = arr[1]
                Check(first != null && first.name == "Tag", "the first entry is Tag")
                Check(second != null && second.name == "BoxCollider", "the second entry is BoxCollider")
                Check(second != null && second.typeName == "BoxCollider", "the entry type is its name")
            }
        }
    }

    // A bool array must still parse as values: `true` is an identifier, but no `:`/`=` follows.
    var flags = Root("flags: bool[] = [ true // first\n false ]\n")
    Check(flags != null, "a bool array parses")
    if (flags != null) {
        var obj := flags.value as _object
        var cf = obj["flags"]
        if (cf != null && cf.value is _array) {
            var arr := cf.value as _array
            Check(length(arr) == 2, "the bool array keeps both values")
            if (length(arr) == 2) {
                var first = arr[0]
                var second = arr[1]
                Check(first != null && first.value is _bool && (first.value as _bool), "the first bool is true")
                Check(second != null && second.value is _bool && !(second.value as _bool), "the second bool is false")
            }
        } else {
            Check(false, "the bool array is an array")
        }
    }

    // The type may be omitted only for an object value.
    var error : string
    var scalar <- read_config("x = 3\n", error)
    Check(scalar == null && !empty(error), "a scalar cannot omit its type")

    print("-- {g_failures} check(s) failed --\n")
    return g_failures == 0 ? 0 : 1
}
