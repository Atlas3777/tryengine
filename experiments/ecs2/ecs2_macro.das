options gen2
options no_aot
options relaxed_assign = false

module ecs2_macro shared private

//! Compile-time side of `ecs2`: the `[ecs_component]` annotation and the `ecs_query` macro.
//!
//! `[ecs_component]` on a struct generates the typed wrappers that are the only way to
//! reach the type-erased column runtime:
//!
//!     ecs_col(type<T>)                   -> EcsColumn&          (hoisted column)
//!     ecs_add(e, v) / ecs_set(e, v)      -> one memcpy + one presence bit
//!     ecs_has(type<T>, e)                -> bool
//!     ecs_get(type<T>, e)                -> T, verify when absent
//!     ecs_get_or(type<T>, e, default)    -> T
//!     ecs_remove(type<T>, e)
//!     ecs_get_at(type<T>, col, e) / ecs_set_at(col, e, v)       (hot loop, no lookup)
//!
//! A type that is not a component has none of these overloads, so `ecs_get(type<Foo>, e)`
//! does not compile: the component set is a compile-time fact, not a string lookup.
//!
//! `ecs_query() $(var pos : Position; vel : Velocity) { ... }` expands to a chunk walk:
//!
//!     var qs_n = ecs2_min(c0.chunks, c1.chunks)
//!     var c0 & = ecs_col(type<Position>);  let v0 <- ecs2_view(type<Position>, c0); ...
//!     while (qs_chunk < qs_n) {
//!         var qs_m = c0.mask[qs_chunk] & c1.mask[qs_chunk]
//!         let qs_base = qs_chunk * 64
//!         while (qs_m != 0ul) { bit = ctz(m); m &= m - 1; e = base + bit
//!             var pos & = unsafe(v0[e]); let vel & = unsafe(v1[e]);  <body> }
//!         qs_chunk = qs_chunk + 1
//!     }
//!
//! No archetype list, no per-entity lookup, no string name, no dispatch, one body.
//!
//! Macro mechanics worth knowing: a `qmacro`/`quote` block must be released with
//! `move_unquote_block`, and `$b(array)` appends its statements at the END of the block it
//! appears in, so every `$b` here is the last statement of its block and the ordering lives
//! in the arrays.

require ecs2/ecs2 public
require daslib/ast
require daslib/ast_boost
require daslib/templates_boost
require daslib/macro_boost
require daslib/strings_boost
require daslib/apply

// ---------------------------------------------------------------- [ecs_component]

[structure_macro(name="ecs_component")]
class EcsComponentMacro : AstStructureAnnotation {
    //! Declares a struct as a component and generates its typed accessors.
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let tname = string(st.name)

        var fnCol = qmacro_function("ecs_col") $(t : type<$t(st)>) : ecs2::EcsColumn& {
            static_assert(typeinfo is_pod(type<$t(st)>),
                "[ecs_component] the component type must be a POD struct: no string, array, table or lambda fields (store an id instead)")
            unsafe {
                return <- ecs2::ecs2_column_of(type<$t(st)>)
            }
        }
        var fnAdd = qmacro_function("ecs_add") $(e : ecs2::Entity; var v : $t(st)) {
            unsafe {
                ecs2::ecs2_add(e, v)
            }
        }
        var fnSet = qmacro_function("ecs_set") $(e : ecs2::Entity; var v : $t(st)) {
            unsafe {
                ecs2::ecs2_add(e, v)
            }
        }
        var fnHas = qmacro_function("ecs_has") $(t : type<$t(st)>; e : ecs2::Entity) : bool {
            unsafe {
                return ecs2::ecs2_has(type<$t(st)>, e)
            }
        }
        var fnGet = qmacro_function("ecs_get") $(t : type<$t(st)>; e : ecs2::Entity) : $t(st) {
            var result : $t(st)
            unsafe {
                ecs2::ecs2_get_into(type<$t(st)>, e, result)
            }
            verify(unsafe(ecs2::ecs2_has(type<$t(st)>, e)), "ecs2: ecs_get on an entity that does not have the component")
            return result
        }
        var fnGetOr = qmacro_function("ecs_get_or") $(t : type<$t(st)>; e : ecs2::Entity; defval : $t(st)) : $t(st) {
            var result : $t(st) = defval
            unsafe {
                ecs2::ecs2_get_into(type<$t(st)>, e, result)
            }
            return result
        }
        var fnRemove = qmacro_function("ecs_remove") $(t : type<$t(st)>; e : ecs2::Entity) {
            unsafe {
                ecs2::ecs2_remove(type<$t(st)>, e)
            }
        }
        var fnGetAt = qmacro_function("ecs_get_at") $(t : type<$t(st)>; var col : ecs2::EcsColumn; e : ecs2::Entity) : $t(st) {
            var result : $t(st)
            unsafe {
                ecs2::ecs2_get_col(type<$t(st)>, col, e, result)
            }
            return result
        }
        var fnSetAt = qmacro_function("ecs_set_at") $(var col : ecs2::EcsColumn; e : ecs2::Entity; var v : $t(st)) {
            unsafe {
                ecs2::ecs2_set_col(col, v, e)
            }
        }


        let mod = compiling_module()
        for (fn in [fnCol, fnAdd, fnSet, fnHas, fnGet, fnGetOr, fnRemove, fnGetAt, fnSetAt]) {
            fn.at = st.at
            if (!(mod |> add_function(fn))) {
                errors := "ecs2: failed to generate accessors for component '{tname}'"
                return false
            }
        }
        return true
    }
}

// ---------------------------------------------------------------- AST helpers

def private add_let(var out : array<ExpressionPtr>; name : string; by_ref : bool; var typ : TypeDeclPtr;
                    var init : ExpressionPtr; at : LineInfo) {
    //! Appends a declaration. `typ == null` means inferred; `by_ref` makes it a reference.
    var vlet <- new ExprLet(at = at, atInit = at)
    vlet.genFlags.alwaysSafe = true
    var vtype = typ
    if (vtype == null) {
        vtype = new TypeDecl(at = at, baseType = Type.autoinfer)
        if (by_ref) {
            vtype.flags.ref = true
        }
    }
    var vvar <- new Variable(at = at, name := name, _type <- vtype, init <- init,
        flags = VariableFlags.can_shadow | VariableFlags.generated)
    vlet.variables |> push(vvar)
    out |> push(vlet)
}

def private add_let_value(var out : array<ExpressionPtr>; name : string; var init : ExpressionPtr; at : LineInfo) {
    //! Appends a plain (non-reference) `let name = init`.
    var vlet <- new ExprLet(at = at, atInit = at)
    vlet.genFlags.alwaysSafe = true
    var vtype <- new TypeDecl(at = at, baseType = Type.autoinfer)
    var vvar <- new Variable(at = at, name := name, _type <- vtype, init <- init,
        flags = VariableFlags.can_shadow | VariableFlags.generated)
    vlet.variables |> push(vvar)
    out |> push(vlet)
}

def private push_block(var out : array<ExpressionPtr>; var blk : ExpressionPtr) {
    //! Unquotes a `qmacro` block and appends its statements to `out` (flattened, same scope).
    var unq = move_unquote_block(blk)
    if (unq is ExprBlock) {
        var b = unq as ExprBlock
        for (s in b.list) {
            out |> push(s)
        }
    } else {
        out |> push(unq)
    }
}

// ---------------------------------------------------------------- ecs_query

[call_macro(name="ecs_query")]
class EcsQueryMacro : AstCallMacro {
    def override visit(prog : ProgramPtr; mod : Module?; var expr : ExprCallMacro?) : ExpressionPtr {
        macro_verify(length(expr.arguments) == 1, prog, expr.at, "expecting ecs_query() $(...)")
        macro_verify(expr.arguments[0] is ExprMakeBlock, prog, expr.at, "expecting ecs_query() $(...)")
        var mblk = expr.arguments[0] as ExprMakeBlock
        macro_verify(mblk._block is ExprBlock, prog, expr.at, "ecs_query: the argument is not a block")
        var qblk = mblk._block as ExprBlock
        macro_verify(!empty(qblk.arguments), prog, expr.at, "ecs_query() $(...) needs at least one component argument")
        macro_verify(empty(qblk.finalList), prog, expr.at, "ecs_query: `finally` is not supported in a query block")

        var all : array<ExpressionPtr>
        var bodyStmts : array<ExpressionPtr>
        var bindStmts : array<ExpressionPtr>
        var chunkBody : array<ExpressionPtr>
        var minStmts : array<ExpressionPtr>
        var firstMask : ExpressionPtr
        var nInit : ExpressionPtr

        for (a, ai in qblk.arguments, count()) {
            let cname = "qs_c{ai}"
            let vname = "qs_view{ai}"
            macro_verify(a._type.isStructure, prog, a.at,
                "ecs_query: argument '{a.name}' is not a struct component; components are POD structs")
            var ty = clone_type(a._type)
            ty.flags.constant = false
            ty.flags.ref = false

            add_let(all, cname, true, null, qmacro(unsafe(ecs_col(unsafe(type<$t(ty)>)))), a.at)
            add_let(all, vname, false, null, qmacro(unsafe(ecs2::ecs2_view(unsafe(type<$t(ty)>), $i(cname)))), a.at)
            if (ai == 0) {
                firstMask = qmacro($i(cname).mask[qs_chunk])
                nInit = qmacro($i(cname).chunks)
            } else {
                var maskAnd = qmacro() {
                    qs_m = qs_m & $i(cname).mask[qs_chunk]
                }
                push_block(chunkBody, maskAnd)
                var minStmt = qmacro() {
                    if ($i(cname).chunks < qs_n) {
                        qs_n = $i(cname).chunks
                    }
                }
                push_block(minStmts, minStmt)
            }

            var btype = clone_type(a._type)
            btype.flags.ref = true
            btype.flags.constant = a._type.flags.constant
            add_let(bindStmts, string(a.name), true, btype, qmacro(unsafe($i(vname)[qs_e])), a.at)
        }

        var userStmts : array<ExpressionPtr>
        for (l in qblk.list) {
            userStmts |> push(clone_expression(l))
        }
        for (b in bindStmts) {
            bodyStmts |> push(b)
        }
        for (u in userStmts) {
            bodyStmts |> push(u)
        }

        // qs_n is declared after the columns (it reads their chunk counts) and before the loop.
        add_let_value(all, "qs_n", nInit, expr.at)
        for (m in minStmts) {
            all |> push(m)
        }

        // Per-chunk body: the mask (m starts as the first column's word), the base offset, the
        // entity loop, and the chunk advance, in this order.
        var chunkStmts : array<ExpressionPtr>
        var maskDecl : array<ExpressionPtr>
        add_let_value(maskDecl, "qs_m", firstMask, expr.at)
        for (m in maskDecl) {
            chunkStmts |> push(m)
        }
        for (m in chunkBody) {
            chunkStmts |> push(m)
        }
        var baseStmt = qmacro() {
            let qs_base = qs_chunk * ecs2::ECS_CHUNK_SIZE
        }
        push_block(chunkStmts, baseStmt)

        // Full-chunk path: no bit scan, a counted loop the JIT can vectorize. Sparse path:
        // one ctz per present entity. Both paths carry a copy of the bindings and the body.
        var fullStmts : array<ExpressionPtr>
        for (b in bindStmts) {
            fullStmts |> push(clone_expression(b))
        }
        for (u in userStmts) {
            fullStmts |> push(clone_expression(u))
        }
        var innerWhile = qmacro() {
            while (qs_m != 0ul) {
                if (qs_m == 0xFFFF_FFFF_FFFF_FFFFul) {
                    for (qs_bit in range(ecs2::ECS_CHUNK_SIZE)) {
                        let qs_e = qs_base + qs_bit
                        $b(fullStmts)
                    }
                    qs_m = 0ul
                } else {
                    let qs_bit = ecs2::ecs2_ctz(qs_m)
                    qs_m = qs_m & (qs_m - 1ul)
                    let qs_e = qs_base + qs_bit
                    $b(bodyStmts)
                }
            }
        }
        chunkStmts |> push(move_unquote_block(innerWhile))
        var incStmt = qmacro() {
            qs_chunk = qs_chunk + 1
        }
        push_block(chunkStmts, incStmt)

        var chunkLoop = qmacro() {
            var qs_chunk = 0
            while (qs_chunk < qs_n) {
                $b(chunkStmts)
            }
        }
        all |> push(move_unquote_block(chunkLoop))

        var res = qmacro() {
            $b(all)
        }
        res |> force_at(expr.at)
        res.genFlags.alwaysSafe = true
        return <- move_unquote_block(res)
    }
}
