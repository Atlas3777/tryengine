options gen2
options relaxed_assign = false

module MaterialDocument shared public

//! Material document shared by the material panel and the Asset Browser. One writer for the
//! ConfigFormat file keeps a material created from the browser identical to one created by
//! the panel: fields come from the shader reflection schema, defaults from the same table.

require tryengine/content/ConfigFormat
require tryengine/content/ConfigFormatBoost
require strings
require math

struct public MaterialConfig {
    name     : string
    shader   : uint64
    params   : table<string; StructField?>
    textures : table<string; StructField?>
}

struct public MaterialParam {
    name       : string
    value_type : string
    kind       : string
    binding    : uint
    offset     : uint
    size       : uint
    //! `[color]` on the shader field: a u8x4 (or u8x3) parameter is drawn as a colour picker.
    color      : bool
    //! `[range(min, max)]` on the shader field: authoring bounds for a float/int widget.
    has_min    : bool
    has_max    : bool
    min_value  : float
    max_value  : float
    //! Slider curve from the shader's third `[range]` argument; 1 is linear.
    curve      : float
}

def public GetField(var obj : table<string; StructField?>&; key : string) : StructField? {
    if (!key_exists(obj, key)) {
        return null
    }
    unsafe {
        return obj[key]
    }
}

def private GetFieldConst(let obj : table<string; StructField?>&; key : string) : StructField const? {
    unsafe {
        return obj?[key] ?? null
    }
}

def private GetString(let obj : table<string; StructField?>&; key : string; fallback : string) : string {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _string) {
        return field.value as _string
    }
    return fallback
}

def private GetUInt64(let obj : table<string; StructField?>&; key : string; fallback : uint64) : uint64 {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _uint64) {
        return field.value as _uint64
    }
    return fallback
}

def private GetFloat(let obj : table<string; StructField?>&; key : string; fallback : float) : float {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null) {
        if (field.value is _float) { return field.value as _float }
        if (field.value is _double) { return float(field.value as _double) }
    }
    return fallback
}

def private GetUInt(let obj : table<string; StructField?>&; key : string; fallback : uint) : uint {
    let field : StructField const? = GetFieldConst(obj, key)
    if (field != null && field.value is _uint) {
        return field.value as _uint
    }
    return fallback
}

def public ParseMaterial(text : string; var out : MaterialConfig&; var error : string&) : bool {
    error = ""
    var root <- read_config(text, error)
    if (length(error) > 0 || root == null) {
        return false
    }
    if (!(root.value is _object)) {
        error = "root is not an object"
        return false
    }

    var obj <- root.value as _object
    out.name = GetString(obj, "name", "")
    out.shader = GetUInt64(obj, "shader", 0ul)
    clear(out.params)
    clear(out.textures)

    // Две группы полей материала: uniform-параметры и сэмплируемые текстуры.
    var params = GetField(obj, "params")
    if (params != null && params.value is _object) {
        out.params <- params.value as _object
    }
    var textures = GetField(obj, "textures")
    if (textures != null && textures.value is _object) {
        out.textures <- textures.value as _object
    }
    return true
}

def public WriteMaterial(var m : MaterialConfig&) : string {
    var root : table<string; StructField?>
    var name_field = CF(m.name)
    if (name_field != null) {
        name_field.name = "name"
        root["name"] = name_field
    }
    var shader_field = CF(m.shader)
    if (shader_field != null) {
        shader_field.name = "shader"
        root["shader"] = shader_field
    }

    // CF для таблицы забирает её по move. Без промежуточной копии WriteMaterial
    // опустошал бы material.params/material.textures, и следующий кадр создавал бы
    // поля заново через EnsureParam — с дефолтными значениями.
    if (length(m.params) > 0) {
        var params_copy : table<string; StructField?>
        params_copy := m.params
        var params_cf = CF(params_copy)
        if (params_cf != null) {
            params_cf.name = "params"
            params_cf.typeName = "Params"
            root["params"] = params_cf
        }
    }
    if (length(m.textures) > 0) {
        var textures_copy : table<string; StructField?>
        textures_copy := m.textures
        var textures_cf = CF(textures_copy)
        if (textures_cf != null) {
            textures_cf.name = "textures"
            textures_cf.typeName = "Textures"
            root["textures"] = textures_cf
        }
    }
    return write_config(CF(root))
}

def public ParseSchemaText(text : string; var out : array<MaterialParam>&; var attributes : uint&) : bool {
    clear(out)
    attributes = 0u
    if (empty(text)) {
        return false
    }

    var error = ""
    var root <- read_config(text, error)
    if (length(error) > 0 || root == null || !(root.value is _object)) {
        return false
    }

    var obj <- root.value as _object
    attributes = GetUInt(obj, "attributes", 0u)

    var params = GetField(obj, "params")
    if (params == null || !(params.value is _array)) {
        return false
    }

    for (elem in params.value as _array) {
        if (elem == null || !(elem.value is _object)) {
            continue
        }
        assume item = elem.value as _object

        var p : MaterialParam
        p.name = GetString(item, "name", "")
        p.value_type = GetString(item, "type", "")
        p.kind = GetString(item, "kind", "")
        p.binding = GetUInt(item, "binding", 0u)
        p.offset = GetUInt(item, "offset", 0u)
        p.size = GetUInt(item, "size", 0u)
        p.color = GetUInt(item, "color", 0u) != 0u
        p.has_min = GetField(item, "min") != null
        p.has_max = GetField(item, "max") != null
        p.min_value = GetFloat(item, "min", 0.0f)
        p.max_value = GetFloat(item, "max", 0.0f)
        p.curve = GetFloat(item, "curve", 1.0f)
        if (!p.name.empty()) {
            out |> push(p)
        }
    }
    return true
}

def public NewValue(type_name : string) : ConfigValue {
    if (type_name == "f32") {
        return <- ConfigValue(_float = 0.0f)
    } elif (type_name == "i32") {
        return <- ConfigValue(_int = 0)
    } elif (type_name == "u32") {
        return <- ConfigValue(_uint = 0u)
    } elif (type_name == "i64") {
        return <- ConfigValue(_int64 = 0l)
    } elif (type_name == "u64") {
        return <- ConfigValue(_uint64 = 0ul)
    } elif (type_name == "f32x2") {
        return <- ConfigValue(_float2 = float2(0.0f))
    } elif (type_name == "f32x3") {
        return <- ConfigValue(_float3 = float3(0.0f))
    } elif (type_name == "f32x4") {
        return <- ConfigValue(_float4 = float4(0.0f))
    } elif (type_name == "i32x2") {
        return <- ConfigValue(_int2 = int2(0))
    } elif (type_name == "i32x3") {
        return <- ConfigValue(_int3 = int3(0))
    } elif (type_name == "i32x4") {
        return <- ConfigValue(_int4 = int4(0))
    } elif (type_name == "u32x2") {
        return <- ConfigValue(_uint2 = uint2(0u))
    } elif (type_name == "u32x3") {
        return <- ConfigValue(_uint3 = uint3(0u))
    } elif (type_name == "u32x4") {
        return <- ConfigValue(_uint4 = uint4(0u))
    } elif (type_name == "u8x3") {
        return <- ConfigValue(_ubyte3 = ubyte3(255, 255, 255))
    } elif (type_name == "u8x4") {
        // A colour starts opaque white: that is what an unset tint means for both a material
        // albedo and a light colour.
        return <- ConfigValue(_ubyte4 = ubyte4(255, 255, 255, 255))
    } elif (type_name == "f32m3x3") {
        return <- ConfigValue(_float3x3 = float3x3())
    } elif (type_name == "f32m3x4") {
        return <- ConfigValue(_float3x4 = float3x4())
    } elif (type_name == "f32m4x4") {
        return <- ConfigValue(_float4x4 = float4x4())
    } elif (type_name == "texture") {
        return <- ConfigValue(_uint64 = 0ul)
    }
    return <- ConfigValue(_float = 0.0f)
}

def public EnsureParamIn(var target : table<string; StructField?>&; p : MaterialParam) {
    if (key_exists(target, p.name)) {
        return
    }
    var new_value <- NewValue(p.value_type)
    target[p.name] = new StructField(name = p.name, typeName = p.value_type, value <- new_value)
}

//! Writes a fresh material document for a shader from its reflection schema.
def public CreateMaterialText(name : string; shader_guid : uint64; schema_text : string) : string {
    var created : MaterialConfig
    created.name = name
    created.shader = shader_guid
    var schema : array<MaterialParam>
    var attributes = 0u
    if (ParseSchemaText(schema_text, schema, attributes)) {
        for (p in schema) {
            if (p.kind == "texture") {
                EnsureParamIn(created.textures, p)
            } else {
                EnsureParamIn(created.params, p)
            }
        }
    }
    return WriteMaterial(created)
}
