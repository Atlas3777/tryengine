options gen2
options relaxed_assign = false

require tryengine/content/ConfigFormat
require tryengine/content/ConfigFormatBoost
require strings

//! The material schema that C++ writes (`BuildMaterialSchemaConfig`) has to be readable by
//! the editor's ConfigFormat parser. `attributes` is the shader's mesh-attribute mask; the
//! material picker compares it with the mesh. This is a pure parser check: no GPU, no Slang.
let kSchema = "params: MaterialParam[] = [\n\t\{\n\t\tname: string = \"albedo_map\"\n\t\ttype: string = \"u64\"\n\t\tkind: string = \"texture\"\n\t\tbinding: u32 = 1\n\t\}\n\t\{\n\t\tname: string = \"albedo_color\"\n\t\ttype: string = \"u8x4\"\n\t\tkind: string = \"uniform\"\n\t\tbinding: u32 = 0\n\t\tcolor: u32 = 1\n\t\}\n\t\{\n\t\tname: string = \"transmission\"\n\t\ttype: string = \"f32\"\n\t\tkind: string = \"uniform\"\n\t\tbinding: u32 = 0\n\t\tmin: f32 = 0\n\t\tmax: f32 = 1\n\t\tcurve: f32 = 2\n\t\}\n]\nattributes: u32 = 5\n"

[export]
def main() : int {
    var ok = true

    var error = ""
    var root <- read_config(kSchema, error)
    if (!empty(error) || root == null || !(root.value is _object)) {
        print("FAIL: material schema did not parse: {error}\n")
        return 1
    }

    var object <- root.value as _object
    let params = object?["params"] ?? null
    if (params == null || !(params.value is _array)) {
        print("FAIL: params is not an array\n")
        ok = false
    } else {
        assume elements = params.value as _array
        ok = ok && length(elements) == 3
        if (length(elements) == 3) {
            // `[color]` and `[range]` are extra keys next to the storage type: the editor draws
            // a picker for `color: u32 = 1` and a bounded slider for `min`/`max`.
            let flag = elements[1]?["color"]
            ok = ok && flag != null && (flag.value is _uint) && (flag.value as _uint) == 1u

            let lo = elements[2]?["min"]
            let hi = elements[2]?["max"]
            ok = ok && lo != null && (lo.value is _float) && (lo.value as _float) == 0.0f
            ok = ok && hi != null && (hi.value is _float) && (hi.value as _float) == 1.0f
            let curve = elements[2]?["curve"]
            ok = ok && curve != null && (curve.value is _float) && (curve.value as _float) == 2.0f
        }
    }

    let attributes = object?["attributes"] ?? null
    if (attributes == null || !(attributes.value is _uint)) {
        print("FAIL: attributes is not a u32\n")
        ok = false
    } else {
        let mask = attributes.value as _uint
        ok = ok && mask == 5u
        print("attributes: {mask:d}\n")
    }

    if (!ok) {
        return 1
    }
    return 0
}
