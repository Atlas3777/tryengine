options gen2
options relaxed_assign = false
options no_global_variables = false
options indenting = 4
options strict_smart_pointers = true

module ConfigFormat shared public

//! Parser, serialization, and AST value manipulation for custom typed config format.
//! Format syntax rule: `name: TYPE = VALUE`
//!
//! For Array:
//! name: TYPE[] = 
//! {
//!   obj_field_name: TYPE = VALUE  
//! }
//! {...}
//!
//! For struct:
//! name : TYPE = 
//! {
//!    field_name: TYPE = VALUE
//! }

require daslib/strings_boost
require math

variant ConfigValue {
    //! Single config element supporting native daScript types for decs compatibility.
    _object   : table<string; StructField?>   //! Object / Struct instances
    _array    : array<StructField?>          //! Homogeneous array
    _string   : string                       //! string
    _double   : double                       //! f64
    _float    : float                        //! f32
    _int64    : int64                        //! i64
    _int      : int                          //! i32
    _int16    : int16                        //! i16
    _int8     : int8                         //! i8
    _uint64   : uint64                       //! u64
    _uint     : uint                         //! u32
    _uint16   : uint16                       //! u16
    _uint8    : uint8                        //! u8
    _bool     : bool                         //! bool
    _float2   : float2                       //! f32x2
    _float3   : float3                       //! f32x3
    _float4   : float4                       //! f32x4
    _int2     : int2                         //! i32x2
    _int3     : int3                         //! i32x3
    _int4     : int4                         //! i32x4
    _uint2    : uint2                        //! u32x2
    _uint3    : uint3                        //! u32x3
    _uint4    : uint4                        //! u32x4
    _ubyte3   : ubyte3                       //! u8x3 (base type ubyte3)
    _ubyte4   : ubyte4                       //! u8x4 (base type ubyte4)
    _float3x3 : float3x3                     //! f32m3x3
    _float3x4 : float3x4                     //! f32m3x4
    _float4x4 : float4x4                     //! f32m4x4
    _null     : void?                        //! Null
}

struct StructField {
    //! Field declaration containing name, explicit type annotation and value.
    name      : string
    typeName  : string
    value     : ConfigValue
}

struct ConfigReader {
    cursor : int
    line   : int
    row    : int
}

def private make_reader() : ConfigReader {
    var reader : ConfigReader
    reader.line = 1
    reader.row = 1
    return <- reader
}

def private is_eof(reader : ConfigReader; bytes : array<uint8> implicit) : bool => reader.cursor >= length(bytes)

def private peek_char(reader : ConfigReader; bytes : array<uint8> implicit) : int {
    if (reader.cursor >= length(bytes)) {
        return 0
    }
    return int(bytes[reader.cursor])
}

def private get_char(var reader : ConfigReader; bytes : array<uint8> implicit) : int {
    if (reader.cursor >= length(bytes)) {
        return 0
    }
    let ch = int(bytes[reader.cursor])
    reader.cursor++
    if (ch == '\n') {
        reader.line++
        reader.row = 1
    } else {
        reader.row++
    }
    return ch
}

def private skip_whitespace_and_comments(var reader : ConfigReader; bytes : array<uint8> implicit) {
    while (!is_eof(reader, bytes)) {
        let ch = peek_char(reader, bytes)
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
            get_char(reader, bytes)
        } elif (ch == '/') {
            if (reader.cursor + 1 < length(bytes) && bytes[reader.cursor + 1] == '/'u8) {
                get_char(reader, bytes)
                get_char(reader, bytes)
                while (!is_eof(reader, bytes) && peek_char(reader, bytes) != '\n') {
                    get_char(reader, bytes)
                }
            } elif (reader.cursor + 1 < length(bytes) && bytes[reader.cursor + 1] == '*'u8) {
                get_char(reader, bytes)
                get_char(reader, bytes)
                while (!is_eof(reader, bytes)) {
                    let c1 = get_char(reader, bytes)
                    if (c1 == '*' && peek_char(reader, bytes) == '/') {
                        get_char(reader, bytes)
                        break
                    }
                }
            } else {
                break
            }
        } else {
            break
        }
    }
}

def private expect_symbol(var reader : ConfigReader; bytes : array<uint8> implicit; sym : int; var error : string&) : bool {
    skip_whitespace_and_comments(reader, bytes)
    if (is_eof(reader, bytes)) {
        error = "unexpected EOS, expecting symbol `{to_char(sym)}` at {reader.line}:{reader.row}"
        return false
    }
    let ch = peek_char(reader, bytes)
    if (ch != sym) {
        error = "unexpected symbol `{to_char(ch)}`, expecting `{to_char(sym)}` at {reader.line}:{reader.row}"
        return false
    }
    get_char(reader, bytes)
    return true
}

def private read_identifier(var reader : ConfigReader; bytes : array<uint8> implicit; var error : string&) : string {
    skip_whitespace_and_comments(reader, bytes)
    if (is_eof(reader, bytes)) {
        error = "unexpected EOS expecting identifier at {reader.line}:{reader.row}"
        return ""
    }
    var inscope str : array<uint8>
    while (!is_eof(reader, bytes)) {
        let ch = peek_char(reader, bytes)
        if (is_alpha(ch) || is_number(ch) || ch == '_') {
            push(str, uint8(get_char(reader, bytes)))
        } else {
            break
        }
    }
    if (length(str) == 0) {
        error = "expected identifier at {reader.line}:{reader.row}"
        return ""
    }
    return string(str)
}

def private read_quoted_string(var reader : ConfigReader; bytes : array<uint8> implicit; var error : string&) : string {
    skip_whitespace_and_comments(reader, bytes)
    if (!expect_symbol(reader, bytes, '"', error)) {
        return ""
    }
    var inscope str : array<uint8>
    var str_err = false
    while (!is_eof(reader, bytes)) {
        var ch = get_char(reader, bytes)
        if (ch == '"') {
            return string(str)
        }
        if (ch == '\\') {
            if (!is_eof(reader, bytes)) {
                let esc = get_char(reader, bytes)
                if (esc == 'n') { ch = '\n'; }
                elif (esc == 'r') { ch = '\r'; }
                elif (esc == 't') { ch = '\t'; }
                elif (esc == '"') { ch = '"'; }
                elif (esc == '\\') { ch = '\\'; }
                else { ch = esc; }
            } else {
                str_err = true
                break
            }
        }
        push(str, uint8(ch))
    }
    error = str_err ? "string escape sequence exceeds text at {reader.line}:{reader.row}" : "string exceeds text at {reader.line}:{reader.row}"
    return ""
}

def private read_number_token(var reader : ConfigReader; bytes : array<uint8> implicit; var error : string&) : string {
    skip_whitespace_and_comments(reader, bytes)
    if (is_eof(reader, bytes)) {
        error = "unexpected EOS expecting number at {reader.line}:{reader.row}"
        return ""
    }
    var inscope str : array<uint8>
    let first = peek_char(reader, bytes)
    if (first == '-' || first == '+' || is_number(first)) {
        push(str, uint8(get_char(reader, bytes)))
    } else {
        error = "expected number at {reader.line}:{reader.row}"
        return ""
    }
    while (!is_eof(reader, bytes)) {
        let ch = peek_char(reader, bytes)
        if (is_number(ch) || ch == '.' || ch == 'e' || ch == 'E' || ch == '+' || ch == '-') {
            push(str, uint8(get_char(reader, bytes)))
        } else {
            break
        }
    }
    return string(str)
}

def private LooksLikeField(var reader : ConfigReader; bytes : array<uint8> implicit) : bool {
    //! An array element is a field when an identifier is followed by `:` or `=`. `true`/`false`
    //! keep parsing as scalars: nothing follows them but a separator or `]`. The reader walks
    //! the lookahead on the real cursor and puts it back, so no copy of the text is made.
    let saved_cursor = reader.cursor
    let saved_line = reader.line
    let saved_row = reader.row

    skip_whitespace_and_comments(reader, bytes)
    var result = false
    if (!is_eof(reader, bytes)) {
        let first = peek_char(reader, bytes)
        if (is_alpha(first) || first == '_') {
            while (!is_eof(reader, bytes)) {
                let ch = peek_char(reader, bytes)
                if (is_alpha(ch) || is_number(ch) || ch == '_') {
                    get_char(reader, bytes)
                } else {
                    break
                }
            }
            skip_whitespace_and_comments(reader, bytes)
            if (!is_eof(reader, bytes)) {
                let next = peek_char(reader, bytes)
                result = next == ':' || next == '='
            }
        }
    }

    reader.cursor = saved_cursor
    reader.line = saved_line
    reader.row = saved_row
    return result
}

def private parse_value_by_type(var reader : ConfigReader; bytes : array<uint8> implicit; typeName : string; var error : string&) : StructField? {
    skip_whitespace_and_comments(reader, bytes)

    // 1. Массивы
    if (ends_with(typeName, "[]")) {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var arr : array<StructField?>
        let elemType = slice(typeName, 0, length(typeName) - 2)

        while (true) {
            skip_whitespace_and_comments(reader, bytes)
            if (is_eof(reader, bytes)) {
                error = "unexpected EOS in array at {reader.line}:{reader.row}"
                return null
            }
            if (peek_char(reader, bytes) == ']') {
                get_char(reader, bytes)
                break
            }
            // A named entry carries its own type: `Name = { ... }` in a component list. Its name
            // is the registry key the format layer reads, so the element is kept as a field.
            var element : StructField?
            if (LooksLikeField(reader, bytes)) {
                element = parse_field(reader, bytes, error)
            } else {
                element = parse_value_by_type(reader, bytes, elemType, error)
            }
            if (element == null) return null
            push(arr, element)

            skip_whitespace_and_comments(reader, bytes)
            if (peek_char(reader, bytes) == ',') {
                get_char(reader, bytes)
            }
        }
        return new StructField(typeName = typeName, value <- ConfigValue(_array <- arr))
    }

    // 2. Векторы
    if (typeName == "f32x2" || typeName == "f32x3" || typeName == "f32x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var v : float4
        let count = typeName == "f32x2" ? 2 : (typeName == "f32x3" ? 3 : 4)
        for (i in range(count)) {
            let num_str = read_number_token(reader, bytes, error)
            if (!empty(error)) return null
            v[i] = float(num_str)
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null

        if (typeName == "f32x2") return new StructField(typeName = typeName, value <- ConfigValue(_float2 = v.xy))
        if (typeName == "f32x3") return new StructField(typeName = typeName, value <- ConfigValue(_float3 = v.xyz))
        return new StructField(typeName = typeName, value <- ConfigValue(_float4 = v))
    }

    if (typeName == "i32x2" || typeName == "i32x3" || typeName == "i32x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var v : int4
        let count = typeName == "i32x2" ? 2 : (typeName == "i32x3" ? 3 : 4)
        for (i in range(count)) {
            let num_str = read_number_token(reader, bytes, error)
            if (!empty(error)) return null
            v[i] = int(num_str)
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null

        if (typeName == "i32x2") return new StructField(typeName = typeName, value <- ConfigValue(_int2 = v.xy))
        if (typeName == "i32x3") return new StructField(typeName = typeName, value <- ConfigValue(_int3 = v.xyz))
        return new StructField(typeName = typeName, value <- ConfigValue(_int4 = v))
    }

    if (typeName == "u32x2" || typeName == "u32x3" || typeName == "u32x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var v : uint4
        let count = typeName == "u32x2" ? 2 : (typeName == "u32x3" ? 3 : 4)
        for (i in range(count)) {
            let num_str = read_number_token(reader, bytes, error)
            if (!empty(error)) return null
            v[i] = uint(num_str)
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null

        if (typeName == "u32x2") return new StructField(typeName = typeName, value <- ConfigValue(_uint2 = v.xy))
        if (typeName == "u32x3") return new StructField(typeName = typeName, value <- ConfigValue(_uint3 = v.xyz))
        return new StructField(typeName = typeName, value <- ConfigValue(_uint4 = v))
    }

    if (typeName == "u8x3" || typeName == "u8x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var v : ubyte4
        let count = typeName == "u8x3" ? 3 : 4
        for (i in range(count)) {
            let num_str = read_number_token(reader, bytes, error)
            if (!empty(error)) return null
            v[i] = uint8(uint(num_str))
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null

        if (typeName == "u8x3") return new StructField(typeName = typeName, value <- ConfigValue(_ubyte3 = v.xyz))
        return new StructField(typeName = typeName, value <- ConfigValue(_ubyte4 = v))
    }

    // 3. Матрицы
    if (typeName == "f32m3x3") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var mat : float3x3
        for (r in range(3)) {
            for (c in range(3)) {
                let num_str = read_number_token(reader, bytes, error)
                if (!empty(error)) return null
                mat[r][c] = float(num_str)
            }
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_float3x3 = mat))
    }

    if (typeName == "f32m3x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var mat : float3x4
        for (r in range(3)) {
            for (c in range(4)) {
                let num_str = read_number_token(reader, bytes, error)
                if (!empty(error)) return null
                mat[r][c] = float(num_str)
            }
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_float3x4 = mat))
    }

    if (typeName == "f32m4x4") {
        if (!expect_symbol(reader, bytes, '[', error)) return null
        var mat : float4x4
        for (r in range(4)) {
            for (c in range(4)) {
                let num_str = read_number_token(reader, bytes, error)
                if (!empty(error)) return null
                mat[r][c] = float(num_str)
            }
        }
        if (!expect_symbol(reader, bytes, ']', error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_float4x4 = mat))
    }

    // 4. Объекты / Структуры
    if (!is_eof(reader, bytes) && peek_char(reader, bytes) == '{') {
        get_char(reader, bytes)
        var tab : table<string; StructField?>
        while (true) {
            skip_whitespace_and_comments(reader, bytes)
            if (is_eof(reader, bytes)) {
                error = "unexpected EOS in object at {reader.line}:{reader.row}"
                return null
            }
            if (peek_char(reader, bytes) == '}') {
                get_char(reader, bytes)
                break
            }
            var fld = parse_field(reader, bytes, error)
            if (fld == null) return null
            let fldName = fld.name
            tab |> insert(fldName, fld)

            skip_whitespace_and_comments(reader, bytes)
            if (peek_char(reader, bytes) == ',') {
                get_char(reader, bytes)
            }
        }
        return new StructField(typeName = typeName, value <- ConfigValue(_object <- tab))
    }

    // 5. Скаляры
    if (typeName == "string") {
        let s = read_quoted_string(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_string = s))
    }

    if (typeName == "bool") {
        let bname = read_identifier(reader, bytes, error)
        if (!empty(error)) return null
        if (bname == "true") return new StructField(typeName = typeName, value <- ConfigValue(_bool = true))
        if (bname == "false") return new StructField(typeName = typeName, value <- ConfigValue(_bool = false))
        error = "invalid bool value `{bname}` at {reader.line}:{reader.row}"
        return null
    }

    if (typeName == "u64" || typeName == "uint64") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_uint64 = uint64(num_str)))
    }
    if (typeName == "u32" || typeName == "uint") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_uint = uint(num_str)))
    }
    if (typeName == "u16" || typeName == "uint16") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_uint16 = uint16(num_str)))
    }
    if (typeName == "u8" || typeName == "uint8") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_uint8 = uint8(num_str)))
    }

    if (typeName == "i64" || typeName == "int64") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_int64 = int64(num_str)))
    }
    if (typeName == "i32" || typeName == "int") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_int = int(num_str)))
    }
    if (typeName == "i16" || typeName == "int16") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_int16 = int16(num_str)))
    }
    if (typeName == "i8" || typeName == "int8") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_int8 = int8(num_str)))
    }

    if (typeName == "f32" || typeName == "float") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_float = float(num_str)))
    }
    if (typeName == "f64" || typeName == "double") {
        let num_str = read_number_token(reader, bytes, error)
        if (!empty(error)) return null
        return new StructField(typeName = typeName, value <- ConfigValue(_double = double(num_str)))
    }

    // 6. Неизвестное имя типа — это enum: значение пишется меткой без кавычек,
    // `mode: Action = stop`. Только метка: число было бы вторым представлением, которое
    // надо держать в синхроне с именами, а кавычки маскировали бы опечатку в имени типа.
    if (!is_eof(reader, bytes)) {
        let first = peek_char(reader, bytes)
        if (is_alpha(first) || first == '_') {
            let ident = read_identifier(reader, bytes, error)
            if (!empty(error)) return null
            return new StructField(typeName = typeName, value <- ConfigValue(_string = ident))
        }
    }

    error = "unknown type or unexpected value for type `{typeName}` at {reader.line}:{reader.row}"
    return null
}

def private parse_field(var reader : ConfigReader; bytes : array<uint8> implicit; var error : string&) : StructField? {
    skip_whitespace_and_comments(reader, bytes)
    if (is_eof(reader, bytes)) return null
    if (peek_char(reader, bytes) == '}') return null

    let fieldName = read_identifier(reader, bytes, error)
    if (!empty(error)) return null

    skip_whitespace_and_comments(reader, bytes)
    if (peek_char(reader, bytes) == '=') {
        // A field may take its own name as the type when the value is an object: a component,
        // script or relationship entry names the type once instead of duplicating it.
        get_char(reader, bytes)
        skip_whitespace_and_comments(reader, bytes)
        if (peek_char(reader, bytes) != '{') {
            error = "field `{fieldName}` has no type; only an object value can omit it at {reader.line}:{reader.row}"
            return null
        }
        var anonVal = parse_value_by_type(reader, bytes, fieldName, error)
        if (anonVal == null) return null
        return new StructField(name = fieldName, typeName = fieldName, value <- anonVal.value)
    }

    if (!expect_symbol(reader, bytes, ':', error)) return null

    var typeName = read_identifier(reader, bytes, error)
    if (!empty(error)) return null

    skip_whitespace_and_comments(reader, bytes)
    while (!is_eof(reader, bytes) && peek_char(reader, bytes) == '[') {
        get_char(reader, bytes)
        if (!expect_symbol(reader, bytes, ']', error)) return null
        typeName += "[]"
        skip_whitespace_and_comments(reader, bytes)
    }

    if (!expect_symbol(reader, bytes, '=', error)) return null

    var fieldVal = parse_value_by_type(reader, bytes, typeName, error)
    if (fieldVal == null)
        return null

    return new StructField(name = fieldName, typeName = typeName, value <- fieldVal.value)
}

def private read_config_bytes(bytes : array<uint8> implicit; var error : string&) : StructField? {
    error = ""
    var reader <- make_reader()
    var rootObj : table<string; StructField?>

    while (!is_eof(reader, bytes)) {
        skip_whitespace_and_comments(reader, bytes)
        if (is_eof(reader, bytes)) break
        var fld = parse_field(reader, bytes, error)
        if (fld == null) {
            if (!empty(error)) return null
            break
        }
        let fldName = fld.name
        rootObj |> insert(fldName, fld)
    }

    return new StructField(name = "root", typeName = "Object", value <- ConfigValue(_object <- rootObj))
}

def read_config(text : string implicit; var error : string&) : StructField? {
    error = ""
    var result : StructField?
    peek_data(text) $(bytes) {
        result = read_config_bytes(bytes, error)
    }
    return result
}

def read_config(text : array<uint8>; var error : string&) : StructField? {
    return read_config_bytes(text, error)
}
//! A string that can be written without quotes: one identifier. Enum labels are identifiers;
//! anything else keeps its quotes, so a string field typed as something else still round-trips.
def public IsBareConfigIdentifier(text : string) : bool {
    if (empty(text)) {
        return false
    }
    for (i in range(length(text))) {
        let ch = character_at(text, i)
        let ok = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_'
        if (!ok) {
            return false
        }
        if (i == 0 && ch >= '0' && ch <= '9') {
            return false
        }
    }
    return true
}

def private write_quoted(var writer : StringBuilderWriter; text : string) {
    write(writer, "\"")
    for (ch in text) {
        if (ch == '"' || ch == '\\') {
            write_char(writer, '\\')
            write_char(writer, ch)
        } elif (ch == '\n') {
            write_char(writer, '\\')
            write_char(writer, 'n')
        } elif (ch == '\r') {
            write_char(writer, '\\')
            write_char(writer, 'r')
        } elif (ch == '\t') {
            write_char(writer, '\\')
            write_char(writer, 't')
        } else {
            write_char(writer, ch)
        }
    }
    write(writer, "\"")
}

def private write_object_fields(var writer : StringBuilderWriter; obj : table<string; StructField?>;
                                depth : int; sort_keys : bool) {
    if (sort_keys) {
        var inscope names : array<string>
        for (key in keys(obj)) {
            names |> push(clone_string(key))
        }
        sort(names)
        for (name in names) {
            obj |> get(name) $(fldV) {
                write_field(writer, fldV, depth, true)
                write(writer, "\n")
            }
        }
    } else {
        for (fldV in values(obj)) {
            write_field(writer, fldV, depth, false)
            write(writer, "\n")
        }
    }
}

def private write_field(var writer : StringBuilderWriter; field : StructField?; depth : int; sort_keys : bool) {
    if (field == null) return

    write_chars(writer, '\t', depth)
    if (length(field.name) > 0) {
        write(writer, field.name)
        if (!(field.name == field.typeName && field.value is _object)) {
            write(writer, ": ")
            write(writer, field.typeName)
        }
        write(writer, " = ")
    }

    write_value(writer, field, depth, sort_keys)
}

def private write_value(var writer : StringBuilderWriter; field : StructField?; depth : int; sort_keys : bool) {
    assume val = field.value
    if (val is _string) {
        // A string typed as anything but "string" is an enum label (`mode: Action = stop`):
        // it goes out bare, so the file stays readable and the reader gets a label.
        let text = val as _string
        if (field.typeName != "string" && IsBareConfigIdentifier(text)) {
            write(writer, text)
        } else {
            write_quoted(writer, text)
        }
    } elif (val is _double) {
        write(writer, val as _double)
    } elif (val is _float) {
        write(writer, val as _float)
    } elif (val is _int) {
        write(writer, val as _int)
    } elif (val is _int64) {
        write(writer, val as _int64)
    } elif (val is _int16) {
        write(writer, val as _int16)
    } elif (val is _int8) {
        write(writer, int(val as _int8))
    } elif (val is _uint) {
        write(writer, "{val as _uint:d}")
    } elif (val is _uint64) {
        write(writer, "{val as _uint64:d}")
    } elif (val is _uint16) {
        write(writer, "{val as _uint16:d}")
    } elif (val is _uint8) {
        write(writer, "{val as _uint8:d}")
    } elif (val is _bool) {
        write(writer, (val as _bool) ? "true" : "false")
    } elif (val is _float2) {
        let v = val as _float2
        write(writer, "[{v.x} {v.y}]")
    } elif (val is _float3) {
        let v = val as _float3
        write(writer, "[{v.x} {v.y} {v.z}]")
    } elif (val is _float4) {
        let v = val as _float4
        write(writer, "[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _int2) {
        let v = val as _int2
        write(writer, "[{v.x} {v.y}]")
    } elif (val is _int3) {
        let v = val as _int3
        write(writer, "[{v.x} {v.y} {v.z}]")
    } elif (val is _int4) {
        let v = val as _int4
        write(writer, "[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _uint2) {
        let v = val as _uint2
        write(writer, "[{v.x} {v.y}]")
    } elif (val is _uint3) {
        let v = val as _uint3
        write(writer, "[{v.x} {v.y} {v.z}]")
    } elif (val is _uint4) {
        let v = val as _uint4
        write(writer, "[{v.x} {v.y} {v.z} {v.w}]")
    } elif (val is _ubyte3) {
        let v = val as _ubyte3
        write(writer, "[{int(v.x)} {int(v.y)} {int(v.z)}]")
    } elif (val is _ubyte4) {
        let v = val as _ubyte4
        write(writer, "[{int(v.x)} {int(v.y)} {int(v.z)} {int(v.w)}]")
    } elif (val is _float3x3) {
        let m = val as _float3x3
        write(writer, "[{m[0].x} {m[0].y} {m[0].z} {m[1].x} {m[1].y} {m[1].z} {m[2].x} {m[2].y} {m[2].z}]")
    } elif (val is _float3x4) {
        let m = val as _float3x4
        write(writer, "[{m[0].x} {m[0].y} {m[0].z} {m[1].x} {m[1].y} {m[1].z} {m[2].x} {m[2].y} {m[2].z} {m[3].x} {m[3].y} {m[3].z}]")
    } elif (val is _float4x4) {
        let m = val as _float4x4
        write(writer, "[{m[0].x} {m[0].y} {m[0].z} {m[0].w} {m[1].x} {m[1].y} {m[1].z} {m[1].w} {m[2].x} {m[2].y} {m[2].z} {m[2].w} {m[3].x} {m[3].y} {m[3].z} {m[3].w}]")
    } elif (val is _array) {
        assume arr = val as _array
        write(writer, "[\n")
        for (elem in arr) {
            write_field(writer, elem, depth + 1, sort_keys)
            write(writer, "\n")
        }
        write_chars(writer, '\t', depth)
        write(writer, "]")
    } elif (val is _object) {
        assume obj = val as _object
        write(writer, "\{\n")
        write_object_fields(writer, obj, depth + 1, sort_keys)
        write_chars(writer, '\t', depth)
        write(writer, "}")
    }
}


def write_config(val : StructField?) : string {
    return build_string() $(var writer) {
        if (val != null && val.value is _object) {
            assume obj = val.value as _object
            write_object_fields(writer, obj, 0, false)
        }
    }
}

//! Text of one value without its field name and type, at depth 0.
def write_config_value(field : StructField?; sort_keys : bool = true) : string {
    return build_string() $(var writer) {
        if (field != null) {
            write_value(writer, field, 0, sort_keys)
        }
    }
}

//! A quoted config string, with the escapes the reader understands.
def write_config_string(text : string) : string {
    return build_string() $(var writer) {
        write_quoted(writer, text)
    }
}