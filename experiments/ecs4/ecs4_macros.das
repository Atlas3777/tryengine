options gen2
options no_aot
options relaxed_assign = false
module ecs4_macros public

//! Script layer for ecs4 on top of the ecs4 typed archetype world.
//!
//! [Component] — a shared component. POD components live in ecs4 archetype columns;
//!               GC-owning ones (string/array/table/...) live in a typed
//!               `table<Entity; T>` side table, which the daslang GC roots natively.
//! [Script]    — every data field becomes its own component `Type__field`; the field is
//!               removed from the struct and the struct keeps only the `entity` handle.
//! [Relationship] — a flecs-style `(Relationship, target)` pair: a synthetic archetype id,
//!               many targets per source, traits and an OnDeleteTarget policy.
//! [on_change] — a script reaction to a component write, coalesced on the barrier.
//! [uses]      — shared-component accessors on a script handle.
//! [on]        — event-handler marker; validates the event type.
//! [reads]/[writes]/[system] — access declarations (stubs) for the future scheduler.

require daslib/ast
require daslib/ast_boost
require daslib/templates_boost
require daslib/typemacro_boost
require daslib/strings_boost
require daslib/macro_boost
require strings
require ecs4 public
require ecs4_doc public

def private add_query_let(var out : array<ExpressionPtr>; name : string; by_ref : bool;
                          var typ : TypeDeclPtr; var init : ExpressionPtr; at : LineInfo) {
    //! Appends `var name : typ` (inferred when `typ == null`) to a generated block.
    var vlet <- new ExprLet(at = at, atInit = at)
    vlet.genFlags.alwaysSafe = true
    var vtype = typ
    if (vtype == null) {
        vtype = new TypeDecl(at = at, baseType = Type.autoinfer)
    }
    if (by_ref) {
        vtype.flags.ref = true
    }
    var vvar <- new Variable(at = at, name := name, _type <- vtype, init <- init,
        flags = VariableFlags.can_shadow | VariableFlags.generated)
    vlet.variables |> push(vvar)
    out |> push(vlet)
}

def private push_query_block(var out : array<ExpressionPtr>; var blk : ExpressionPtr) {
    //! Appends the statements of a qmacro block to `out` in the same scope.
    if (blk is ExprBlock) {
        var b = blk as ExprBlock
        for (s in b.list) {
            out |> push(s)
        }
        return
    }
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

def private FindStructure(name : string) : StructurePtr {
    //! Finds a structure by its mangled/template name, falling back to the last `::` segment.
    var st <- compiling_program() |> find_unique_structure(name)
    if (st != null) return st
    var parts <- split(name, "::")
    if (!empty(parts)) {
        return compiling_program() |> find_unique_structure(parts[length(parts) - 1])
    }
    return null
}

def private AddGenerated(mod : Module?; var fn : FunctionPtr; var errors : das_string) : bool {
    if (!add_function(mod, fn)) {
        errors := "ecs4: can't add generated function {fn.name}"
        return false
    }
    return true
}

def private TableName(name : string) : string {
    return "__ecs4_{name}"
}

def private IsDataField(fld : FieldDeclaration) : bool {
    if (fld.name == "entity") return false
    let t = fld._type.baseType
    return t != Type.tFunction && t != Type.tLambda && t != Type.autoinfer
}

//! True when a value of this type owns daslang GC memory and must not live in raw
//! archetype bytes (the GC would not see it and migration would alias arrays/strings).
def private NeedsGc(var t : TypeDeclPtr) : bool {
    if (t == null) return false
    if (t.baseType == Type.tString || t.baseType == Type.tArray || t.baseType == Type.tTable
        || t.baseType == Type.tLambda || t.baseType == Type.tTuple || t.baseType == Type.tVariant) {
        return true
    }
    if ((t.baseType == Type.tFixedArray || t.baseType == Type.tDistinct) && t.firstType != null) {
        return NeedsGc(t.firstType)
    }
    if (t.baseType == Type.tStructure && t.structType != null) {
        for (fld in t.structType.fields) {
            if (!IsDataField(fld)) continue
            if (NeedsGc(fld._type)) return true
        }
    }
    return false
}

def private StructNeedsGc(var st : StructurePtr) : bool {
    for (fld in st.fields) {
        if (!IsDataField(fld)) continue
        if (NeedsGc(fld._type)) return true
    }
    return false
}

//! A typed side table for a non-POD component; the GC roots it natively.
def private AddTable(var st : StructurePtr; var comp : StructurePtr; var errors : das_string) : string {
    let tableName = TableName(string(comp.name))
    var typ = qmacro_type(type<table<ecs4::Entity; $t(comp)>>)
    if (!add_global_var(st._module, tableName, typ, st.at, true)) {
        errors := "ecs4: can't add storage table {tableName}"
        return ""
    }
    return tableName
}

def private AddAccessStringFunction(mod : Module?; at : LineInfo; fnName : string; names : string; var errors : das_string) : bool {
    //! Stub access declaration: returns the comma-separated component names it was given.
    var fn = qmacro_function(fnName) $() : string {
        return $v(names)
    }
    fn.flags.generated = true
    fn.body |> force_at(at)
    return AddGenerated(mod, fn, errors)
}

//! Adds a one-field component struct `Type__field` for a script field.
def private MakeFieldComponent(var st : StructurePtr; fieldName : string; var fieldType : TypeDeclPtr) : StructurePtr {
    var comp <- new Structure(name := "{st.name}__{fieldName}", at = st.at)
    comp.fields |> resize(1)
    comp.fields[0].name := "value"
    comp.fields[0]._type = clone_type(fieldType)
    comp.fields[0].at = st.at
    st._module |> add_structure(comp)
    return <- comp
}

//! Read/write accessors for a per-field script component (wrapper field `value`).
def private AddScriptFieldAccessors(var st : StructurePtr; var comp : StructurePtr; fieldName : string;
                                    var fieldType : TypeDeclPtr; tableName : string; needsGc : bool;
                                    var errors : das_string) : bool {
    if (needsGc) {
        if (fieldType.baseType == Type.tString) {
            var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
                return $i(tableName)[entity.eid].value
            }
            fnRead.result = clone_type(fieldType)
            fnRead.flags.generated = true
            fnRead.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnRead, errors)) return false
        } else {
            var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
                return <- clone($i(tableName)[entity.eid].value)
            }
            fnRead.result = clone_type(fieldType)
            fnRead.flags.generated = true
            fnRead.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnRead, errors)) return false
        }
        var fnWrite = qmacro_function(".`{fieldName}`clone") $(entity : Ref(type<$t(st)>); v : int) : void {
            $i(tableName)[entity.eid].value := v
        }
        fnWrite.arguments[1]._type = clone_type(fieldType)
        fnWrite.flags.generated = true
        fnWrite.body |> force_at(st.at)
        return AddGenerated(st._module, fnWrite, errors)
    }
    var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
        var c : $t(comp)
        unsafe {
            ecs4::ecs4_get_into(type<$t(comp)>, entity.eid, c)
        }
        return c.value
    }
    fnRead.result = clone_type(fieldType)
    fnRead.flags.generated = true
    fnRead.moreFlags.mustInline = true
    fnRead.body |> force_at(st.at)
    if (!AddGenerated(st._module, fnRead, errors)) return false

    var fnWrite = qmacro_function(".`{fieldName}`clone") $(entity : Ref(type<$t(st)>); v : int) : void {
        unsafe {
            var c = default<$t(comp)>
            c.value := v
            ecs4::ecs4_add_any(entity.eid, type<$t(comp)>, addr(c))
        }
    }
    fnWrite.arguments[1]._type = clone_type(fieldType)
    fnWrite.flags.generated = true
    fnWrite.moreFlags.mustInline = true
    fnWrite.body |> force_at(st.at)
    return AddGenerated(st._module, fnWrite, errors)
}

//! Read/write accessors for a shared component; storage depends on GC ownership.
def private AddSharedComponentAccessors(var st : StructurePtr; tableName : string; needsGc : bool; var errors : das_string) : bool {
    for (fld in st.fields) {
        if (!IsDataField(fld)) continue
        let fieldName = string(fld.name)
        if (needsGc) {
            if (fld._type.baseType == Type.tString) {
                var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
                    return $i(tableName)[entity.eid].$f(fieldName)
                }
                fnRead.result = clone_type(fld._type)
                fnRead.flags.generated = true
                fnRead.body |> force_at(st.at)
                if (!AddGenerated(st._module, fnRead, errors)) return false
            } else {
                var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
                    return <- clone($i(tableName)[entity.eid].$f(fieldName))
                }
                fnRead.result = clone_type(fld._type)
                fnRead.flags.generated = true
                fnRead.body |> force_at(st.at)
                if (!AddGenerated(st._module, fnRead, errors)) return false
            }
            var fnWrite = qmacro_function(".`{fieldName}`clone") $(entity : Ref(type<$t(st)>); v : int) : void {
                $i(tableName)[entity.eid].$f(fieldName) := v
            }
            fnWrite.arguments[1]._type = clone_type(fld._type)
            fnWrite.flags.generated = true
            fnWrite.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnWrite, errors)) return false
            continue
        }
        var fnRead = qmacro_function(".`{fieldName}") $(entity : Ref(type<$t(st)>)) : int {
            var c : $t(st)
            unsafe {
                ecs4::ecs4_get_into(type<$t(st)>, entity.eid, c)
            }
            return c.$f(fieldName)
        }
        fnRead.result = clone_type(fld._type)
        fnRead.flags.generated = true
        fnRead.moreFlags.mustInline = true
        fnRead.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnRead, errors)) return false

        var fnWrite = qmacro_function(".`{fieldName}`clone") $(entity : Ref(type<$t(st)>); v : int) : void {
            var c : $t(st)
            unsafe {
                ecs4::ecs4_get_into(type<$t(st)>, entity.eid, c)
                c.$f(fieldName) := v
                ecs4::ecs4_add_any(entity.eid, type<$t(st)>, addr(c))
            }
        }
        fnWrite.arguments[1]._type = clone_type(fld._type)
        fnWrite.flags.generated = true
        fnWrite.moreFlags.mustInline = true
        fnWrite.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnWrite, errors)) return false
    }
    return true
}

[structure_macro(name="Relationship")]
class RelationshipMacro : AstStructureAnnotation {
    //! A flecs-style relationship: `(Relationship, target)` is an archetype id, not a field.
    //! An entity may have many targets of the same relationship; `[Relationship(exclusive)]`
    //! reduces that to one. Traits are compile-time flags, cleanup policy is per type.
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        var exclusive = false
        var transitive = false
        var symmetric = false
        var reflexive = false
        var acyclic = false
        var oneof = false
        var onDelete : uint8 = ecs4::ECS4_ON_DELETE_REMOVE
        for (arg in args) {
            let value = get_annotation_argument_value(arg)
            if (arg.name == "exclusive") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'exclusive' must be a flag"
                    return false
                }
                exclusive = value as tBool
            } elif (arg.name == "transitive") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'transitive' must be a flag"
                    return false
                }
                transitive = value as tBool
            } elif (arg.name == "symmetric") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'symmetric' must be a flag"
                    return false
                }
                symmetric = value as tBool
            } elif (arg.name == "reflexive") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'reflexive' must be a flag"
                    return false
                }
                reflexive = value as tBool
            } elif (arg.name == "acyclic") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'acyclic' must be a flag"
                    return false
                }
                acyclic = value as tBool
            } elif (arg.name == "oneof") {
                if (!(value is tBool)) {
                    errors := "ecs4: [Relationship] 'oneof' must be a flag"
                    return false
                }
                oneof = value as tBool
            } elif (arg.name == "on_delete_target") {
                if (!(value is tString)) {
                    errors := "ecs4: [Relationship] 'on_delete_target' must be \"remove\", \"delete\" or \"panic\""
                    return false
                }
                let policy = string(value as tString)
                if (policy == "remove") {
                    onDelete = ecs4::ECS4_ON_DELETE_REMOVE
                } elif (policy == "delete") {
                    onDelete = ecs4::ECS4_ON_DELETE_DELETE
                } elif (policy == "panic") {
                    onDelete = ecs4::ECS4_ON_DELETE_PANIC
                } else {
                    errors := "ecs4: [Relationship] unknown on_delete_target '{policy}'"
                    return false
                }
            } else {
                errors := "ecs4: [Relationship] unknown trait '{arg.name}'"
                return false
            }
        }
        if (symmetric && acyclic) {
            errors := "ecs4: [Relationship] '{st.name}' cannot be both symmetric and acyclic"
            return false
        }
        if (reflexive && acyclic) {
            errors := "ecs4: [Relationship] '{st.name}' cannot be both reflexive and acyclic"
            return false
        }
        if (StructNeedsGc(st)) {
            errors := "ecs4: [Relationship] '{st.name}' data must be POD; store non-POD state in a component"
            return false
        }

        var isTag = true
        for (fld in st.fields) {
            if (IsDataField(fld)) {
                isTag = false
            }
        }
        if (isTag) {
            // A zero-size tag would alias every row in a zero-stride column.
            st |> add_structure_field("pad", qmacro_type(type<uint8>), qmacro(uint8(0)))
        }
        if (transitive && !isTag) {
            errors := "ecs4: [Relationship] '{st.name}' is transitive, so it must be a tag"
            return false
        }
        if (reflexive && !isTag) {
            errors := "ecs4: [Relationship] '{st.name}' is reflexive, so it must be a tag"
            return false
        }

        let tname = string(st.name)
        var pairSt <- new Structure(name := "{tname}__Pair", at = st.at)
        pairSt.fields |> resize(2)
        pairSt.fields[0].name := "target"
        pairSt.fields[0]._type = qmacro_type(type<ecs4::Entity>)
        pairSt.fields[0].init = qmacro(ecs4::ECS_NULL_ENTITY)
        pairSt.fields[0].at = st.at
        pairSt.fields[1].name := "value"
        pairSt.fields[1]._type = qmacro_type(type<$t(st)>)
        pairSt.fields[1].init = qmacro(default<$t(st)>)
        pairSt.fields[1].at = st.at
        st._module |> add_structure(pairSt)

        var reg : FunctionPtr
        if (isTag) {
            reg = qmacro_function("__ecs4_reg_rel_{tname}") $() : void {
                ecs4::RegisterRelationship(ecs4::ecs4_hash(type<$t(st)>), $v(tname), $v(exclusive), $v(transitive),
                    $v(symmetric), $v(reflexive), $v(acyclic), $v(oneof), $v(onDelete))
                ecs4_doc::RegisterRelationshipDoc(ecs4::ecs4_hash(type<$t(st)>), $v(tname),
                    @(source : int; target : int; var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocRelation? {
                        var r <- new ecs4_doc::EcsDocRelation(source = source, target = target,
                            rel = ecs4::ecs4_hash(type<$t(st)>), name = $v(tname), saved = "")
                        unsafe {
                            r.spawn = @(var t : ecs4::EcsTemplate; s : int; tgt : int) : void {
                                $c("Add{tname}ToTemplate")(t, s, tgt)
                            }
                        }
                        return <- r
                    },
                    @(source : int; target : int; eid : ecs4::Entity;
                      target_eid : ecs4::Entity) : ecs4_doc::EcsDocRelation? {
                        if (!ecs4::HasPair(eid, ecs4::ecs4_hash(type<$t(st)>), target_eid)) return null
                        var r <- new ecs4_doc::EcsDocRelation(source = source, target = target,
                            rel = ecs4::ecs4_hash(type<$t(st)>), name = $v(tname), saved = "")
                        unsafe {
                            r.spawn = @(var t : ecs4::EcsTemplate; s : int; tgt : int) : void {
                                $c("Add{tname}ToTemplate")(t, s, tgt)
                            }
                        }
                        return <- r
                    })
            }
        } else {
            reg = qmacro_function("__ecs4_reg_rel_{tname}") $() : void {
                ecs4::RegisterRelationship(ecs4::ecs4_hash(type<$t(st)>), $v(tname), $v(exclusive), $v(transitive),
                    $v(symmetric), $v(reflexive), $v(acyclic), $v(oneof), $v(onDelete))
                ecs4_doc::RegisterRelationshipDoc(ecs4::ecs4_hash(type<$t(st)>), $v(tname),
                    @(source : int; target : int; var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocRelation? {
                        var value <- default<$t(st)>
                        ecs4_doc::ReadInto(cfg, value)
                        var r <- new ecs4_doc::EcsDocRelation(source = source, target = target,
                            rel = ecs4::ecs4_hash(type<$t(st)>), name = $v(tname), saved = ecs4_doc::WriteCfgText(cfg))
                        unsafe {
                            r.spawn = @(var t : ecs4::EcsTemplate; s : int; tgt : int) : void {
                                $c("Add{tname}ToTemplate")(t, s, tgt, value)
                            }
                        }
                        return <- r
                    },
                    @(source : int; target : int; eid : ecs4::Entity;
                      target_eid : ecs4::Entity) : ecs4_doc::EcsDocRelation? {
                        var value <- default<$t(st)>
                        if (!$c("GetPair")(eid, type<$t(st)>, target_eid, value)) return null
                        var saved = ecs4_doc::WriteValue(value)
                        var r <- new ecs4_doc::EcsDocRelation(source = source, target = target,
                            rel = ecs4::ecs4_hash(type<$t(st)>), name = $v(tname), saved = saved)
                        unsafe {
                            r.spawn = @(var t : ecs4::EcsTemplate; s : int; tgt : int) : void {
                                $c("Add{tname}ToTemplate")(t, s, tgt, value)
                            }
                        }
                        return <- r
                    })
            }
        }
        reg.flags.generated = true
        reg.flags.init = true
        reg.body |> force_at(st.at)
        if (!AddGenerated(st._module, reg, errors)) return false

        var fnAdd = qmacro_function("AddPair") $(eid : ecs4::Entity; r : $t(st); target : ecs4::Entity) : void {
            var v = r
            unsafe {
                ecs4::AddPairValue(eid, ecs4::ecs4_hash(type<$t(st)>), target,
                    int(typeinfo sizeof(type<$t(st)>)), addr(v))
            }
        }
        fnAdd.flags.generated = true
        fnAdd.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnAdd, errors)) return false

        if (isTag) {
            var fnTpl = qmacro_function("Add{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; source : int; target : int) : void {
                unsafe {
                    var v = default<$t(st)>
                    ecs4::AddTemplateRelation(t, source, target, ecs4::ecs4_hash(type<$t(st)>),
                        int(typeinfo sizeof(type<$t(st)>)), addr(v))
                }
            }
            fnTpl.flags.generated = true
            fnTpl.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnTpl, errors)) return false
        } else {
            var fnTpl = qmacro_function("Add{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; source : int; target : int; value : $t(st)) : void {
                unsafe {
                    var v = value
                    ecs4::AddTemplateRelation(t, source, target, ecs4::ecs4_hash(type<$t(st)>),
                        int(typeinfo sizeof(type<$t(st)>)), addr(v))
                }
            }
            fnTpl.flags.generated = true
            fnTpl.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnTpl, errors)) return false
        }

        var fnRemove = qmacro_function("RemovePair") $(eid : ecs4::Entity; r : $t(st); target : ecs4::Entity) : void {
            ecs4::RemovePairValue(eid, ecs4::ecs4_hash(type<$t(st)>), target)
        }
        fnRemove.flags.generated = true
        fnRemove.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnRemove, errors)) return false

        var fnHas = qmacro_function("HasPair") $(eid : ecs4::Entity; r : type<$t(st)>; target : ecs4::Entity) : bool {
            return ecs4::HasPair(eid, ecs4::ecs4_hash(type<$t(st)>), target)
        }
        fnHas.flags.generated = true
        fnHas.moreFlags.mustInline = true
        fnHas.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnHas, errors)) return false

        var fnAny = qmacro_function("HasPairAny") $(eid : ecs4::Entity; r : type<$t(st)>) : bool {
            return ecs4::HasPairAny(eid, ecs4::ecs4_hash(type<$t(st)>))
        }
        fnAny.flags.generated = true
        fnAny.moreFlags.mustInline = true
        fnAny.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnAny, errors)) return false

        var fnTarget = qmacro_function("TargetOf") $(eid : ecs4::Entity; r : type<$t(st)>) : ecs4::Entity {
            return ecs4::TargetOfHash(eid, ecs4::ecs4_hash(type<$t(st)>))
        }
        fnTarget.flags.generated = true
        fnTarget.moreFlags.mustInline = true
        fnTarget.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnTarget, errors)) return false

        var fnTargets = qmacro_function("TargetsOf") $(eid : ecs4::Entity; r : type<$t(st)>) : array<ecs4::Entity> {
            return <- ecs4::TargetsOfHash(eid, ecs4::ecs4_hash(type<$t(st)>))
        }
        fnTargets.flags.generated = true
        fnTargets.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnTargets, errors)) return false

        if (!isTag) {
            var fnGet = qmacro_function("GetPair") $(eid : ecs4::Entity; r : type<$t(st)>; target : ecs4::Entity; var out : $t(st)) : bool {
                var ok = false
                unsafe {
                    ok = ecs4::GetPairValue(eid, ecs4::ecs4_hash(type<$t(st)>), target, addr(out))
                }
                return ok
            }
            fnGet.flags.generated = true
            fnGet.moreFlags.mustInline = true
            fnGet.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnGet, errors)) return false
        }

        if (isTag) {
            var fnEach = qmacro_function("ForEach{tname}") $(target : ecs4::Entity; blk : block<(eid : ecs4::Entity) : void>) : void {
                var hits <- ecs4::ReachableSources(ecs4::ecs4_hash(type<$t(st)>), target)
                for (e in hits) {
                    blk(e)
                }
            }
            fnEach.flags.generated = true
            fnEach.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnEach, errors)) return false

            var fnEachAny = qmacro_function("ForEach{tname}Any") $(blk : block<(eid : ecs4::Entity; target : ecs4::Entity) : void>) : void {
                let rel = ecs4::ecs4_hash(type<$t(st)>)
                var hits : array<ecs4::Entity>
                var targets : array<ecs4::Entity>
                for (ai in ecs4::RelArchetypes(rel)) {
                    var arch & = ecs4::ecs4_archetype(ai)
                    for (id in arch.types) {
                        if (!ecs4::IsPairHash(id) || ecs4::PairRelationship(id) != rel) continue
                        let tgt = ecs4::PairTarget(id)
                        let ci = ecs4::ecs4_column_index(arch, id)
                        if (ci < 0) continue
                        for (row in range(arch.size)) {
                            hits |> push(ecs4::ecs_entity_of_slot(arch.entities[row]))
                            targets |> push(tgt)
                        }
                    }
                }
                for (i in range(length(hits))) {
                    blk(hits[i], targets[i])
                }
            }
            fnEachAny.flags.generated = true
            fnEachAny.body |> force_at(st.at)
            return AddGenerated(st._module, fnEachAny, errors)
        }

        var fnEach = qmacro_function("ForEach{tname}") $(target : ecs4::Entity; blk : block<(eid : ecs4::Entity; value : $t(st)) : void>) : void {
            let pair = ecs4::PairHash(ecs4::ecs4_hash(type<$t(st)>), target)
            var hits : array<ecs4::Entity>
            var values : array<$t(st)>
            for (ai in ecs4::PairArchetypes(pair)) {
                var arch & = ecs4::ecs4_archetype(ai)
                let ci = ecs4::ecs4_column_index(arch, pair)
                if (ci < 0) continue
                var col & = unsafe(arch.columns[ci])
                for (row in range(arch.size)) {
                    var v : $t(st)
                    unsafe {
                        memcpy(addr(v), addr(col.data[row * col.stride]), col.stride)
                    }
                    hits |> push(ecs4::ecs_entity_of_slot(arch.entities[row]))
                    values |> emplace(v)
                }
            }
            for (i in range(length(hits))) {
                blk(hits[i], values[i])
            }
        }
        fnEach.flags.generated = true
        fnEach.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnEach, errors)) return false

        var fnEachAny = qmacro_function("ForEach{tname}Any") $(blk : block<(eid : ecs4::Entity; target : ecs4::Entity; value : $t(st)) : void>) : void {
            let rel = ecs4::ecs4_hash(type<$t(st)>)
            var hits : array<ecs4::Entity>
            var targets : array<ecs4::Entity>
            var values : array<$t(st)>
            for (ai in ecs4::RelArchetypes(rel)) {
                var arch & = ecs4::ecs4_archetype(ai)
                for (id in arch.types) {
                    if (!ecs4::IsPairHash(id) || ecs4::PairRelationship(id) != rel) continue
                    let tgt = ecs4::PairTarget(id)
                    let ci = ecs4::ecs4_column_index(arch, id)
                    if (ci < 0) continue
                    var col & = unsafe(arch.columns[ci])
                    for (row in range(arch.size)) {
                        var v : $t(st)
                        unsafe {
                            memcpy(addr(v), addr(col.data[row * col.stride]), col.stride)
                        }
                        hits |> push(ecs4::ecs_entity_of_slot(arch.entities[row]))
                        targets |> push(tgt)
                        values |> emplace(v)
                    }
                }
            }
            for (i in range(length(hits))) {
                blk(hits[i], targets[i], values[i])
            }
        }
        fnEachAny.flags.generated = true
        fnEachAny.body |> force_at(st.at)
        return AddGenerated(st._module, fnEachAny, errors)
    }
}

[structure_macro(name="Component")]
class ComponentMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let needsGc = StructNeedsGc(st)
        var instantiate : uint8 = ecs4::ECS4_ON_INSTANTIATE_COPY
        for (arg in args) {
            if (arg.name != "on_instantiate") {
                errors := "ecs4: [Component] unknown argument '{arg.name}'"
                return false
            }
            let value = get_annotation_argument_value(arg)
            if (!(value is tString)) {
                errors := "ecs4: [Component] 'on_instantiate' must be \"copy\", \"inherit\" or \"dont_inherit\""
                return false
            }
            let policy = string(value as tString)
            if (policy == "copy") {
                instantiate = ecs4::ECS4_ON_INSTANTIATE_COPY
            } elif (policy == "inherit") {
                instantiate = ecs4::ECS4_ON_INSTANTIATE_INHERIT
            } elif (policy == "dont_inherit") {
                instantiate = ecs4::ECS4_ON_INSTANTIATE_DONT_INHERIT
            } else {
                errors := "ecs4: [Component] unknown on_instantiate '{policy}'"
                return false
            }
        }
        var tableName = ""
        if (needsGc) {
            tableName = AddTable(st, st, errors)
            if (empty(tableName)) return false
            let delFn = "__ecs4_del_{st.name}"
            var fnDel = qmacro_function(delFn) $(eid : ecs4::Entity) : void {
                $i(tableName) |> erase(eid)
            }
            fnDel.flags.generated = true
            fnDel.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnDel, errors)) return false
            let hasFn = "__ecs4_hasnp_{st.name}"
            var fnHas = qmacro_function(hasFn) $(eid : ecs4::Entity) : bool {
                return key_exists($i(tableName), eid)
            }
            fnHas.flags.generated = true
            fnHas.moreFlags.mustInline = true
            fnHas.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnHas, errors)) return false
            let copyFn = "__ecs4_copynp_{st.name}"
            var fnCopy = qmacro_function(copyFn) $(from : ecs4::Entity; to : ecs4::Entity) : bool {
                if (!key_exists($i(tableName), from)) return false
                unsafe {
                    var src & = $i(tableName)[from]
                    $i(tableName)[to] := src
                }
                return true
            }
            fnCopy.flags.generated = true
            fnCopy.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnCopy, errors)) return false
            var fnReg = qmacro_function("__ecs4_reg_np_{st.name}") $() : void {
                ecs4::RegisterNonPod(ecs4::ecs4_hash(type<$t(st)>),
                    @(eid : ecs4::Entity) {
                        return $c(hasFn)(eid)
                    }, @(eid : ecs4::Entity) {
                        $c(delFn)(eid)
                    }, @(from : ecs4::Entity; to : ecs4::Entity) {
                        return $c(copyFn)(from, to)
                    })
            }
            fnReg.flags.generated = true
            fnReg.flags.init = true
            fnReg.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnReg, errors)) return false
        }
        var fnEnsure : FunctionPtr
        if (needsGc) {
            fnEnsure = qmacro_function("Ensure{st.name}") $(eid : ecs4::Entity) : void {
                if (key_exists($i(tableName), eid)) return
                $i(tableName)[eid] := default<$t(st)>
            }
        } else {
            fnEnsure = qmacro_function("Ensure{st.name}") $(eid : ecs4::Entity) : void {
                if (unsafe(ecs4::ecs4_has_any(type<$t(st)>, eid))) return
                unsafe {
                    var c <- default<$t(st)>
                    ecs4::ecs4_add_any(eid, type<$t(st)>, addr(c))
                }
            }
        }
        fnEnsure.flags.generated = true
        fnEnsure.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnEnsure, errors)) return false

        // Template helpers: `[Component]` owns both directions, so a spawn plan needs no
        // separate template macro. `Add` captures the value, `Capture` reads it back.
        if (needsGc) {
            var fnAddTpl = qmacro_function("Add{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; idx : int; value : $t(st)) : void {
                unsafe {
                    var captured <- default<$t(st)>
                    captured := value
                    (*t.nodes[idx]).components |> push(@(eid : ecs4::Entity) : void {
                        $i(tableName)[eid] := captured
                    })
                }
            }
            fnAddTpl.flags.generated = true
            fnAddTpl.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnAddTpl, errors)) return false

            var fnCap = qmacro_function("Capture{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; idx : int; eid : ecs4::Entity) : void {
                if (!key_exists($i(tableName), eid)) return
                var value <- default<$t(st)>
                value := $i(tableName)[eid]
                $c("Add{st.name}ToTemplate")(t, idx, value)
            }
            fnCap.flags.generated = true
            fnCap.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnCap, errors)) return false
        } else {
            var fnAddTpl = qmacro_function("Add{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; idx : int; value : $t(st)) : void {
                unsafe {
                    (*t.nodes[idx]).components |> push(@(eid : ecs4::Entity) : void {
                        unsafe {
                            var v = value
                            ecs4::ecs4_add_any(eid, type<$t(st)>, addr(v))
                        }
                    })
                }
            }
            fnAddTpl.flags.generated = true
            fnAddTpl.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnAddTpl, errors)) return false

            var fnCap = qmacro_function("Capture{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; idx : int; eid : ecs4::Entity) : void {
                var value : $t(st)
                unsafe {
                    ecs4::ecs4_get_into(type<$t(st)>, eid, value)
                }
                $c("Add{st.name}ToTemplate")(t, idx, value)
            }
            fnCap.flags.generated = true
            fnCap.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnCap, errors)) return false
        }

        // Document IO: `read` decodes one config value, `snapshot` captures a live entity.
        // Both keep the typed value in the spawn closure, so the document layer never sees
        // the component type. The value text is produced eagerly and never re-read.
        var fnDocRead : FunctionPtr
        var fnDocCapture : FunctionPtr
        if (needsGc) {
            fnDocRead = qmacro_function("__ecs4_doc_read_{st.name}") $(var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocValue? {
                var value <- default<$t(st)>
                ecs4_doc::ReadInto(cfg, value)
                var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                    name = $v(string(st.name)), saved = ecs4_doc::WriteCfgText(cfg))
                unsafe {
                    v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                        $c("Add{st.name}ToTemplate")(t, idx, value)
                    }
                }
                return <- v
            }
            fnDocCapture = qmacro_function("__ecs4_doc_capture_{st.name}") $(eid : ecs4::Entity) : ecs4_doc::EcsDocValue? {
                if (!key_exists($i(tableName), eid)) return null
                var value <- default<$t(st)>
                value := $i(tableName)[eid]
                var saved = ecs4_doc::WriteValue(value)
                var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                    name = $v(string(st.name)), saved = saved)
                unsafe {
                    v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                        $c("Add{st.name}ToTemplate")(t, idx, value)
                    }
                }
                return <- v
            }
        } else {
            fnDocRead = qmacro_function("__ecs4_doc_read_{st.name}") $(var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocValue? {
                var value <- default<$t(st)>
                ecs4_doc::ReadInto(cfg, value)
                var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                    name = $v(string(st.name)), saved = ecs4_doc::WriteCfgText(cfg))
                unsafe {
                    v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                        $c("Add{st.name}ToTemplate")(t, idx, value)
                    }
                }
                return <- v
            }
            fnDocCapture = qmacro_function("__ecs4_doc_capture_{st.name}") $(eid : ecs4::Entity) : ecs4_doc::EcsDocValue? {
                if (!unsafe(ecs4::ecs4_has_any(type<$t(st)>, eid))) return null
                var value : $t(st)
                unsafe {
                    ecs4::ecs4_get_into(type<$t(st)>, eid, value)
                }
                var saved = ecs4_doc::WriteValue(value)
                var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                    name = $v(string(st.name)), saved = saved)
                unsafe {
                    v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                        $c("Add{st.name}ToTemplate")(t, idx, value)
                    }
                }
                return <- v
            }
        }
        fnDocRead.flags.generated = true
        fnDocRead.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDocRead, errors)) return false
        fnDocCapture.flags.generated = true
        fnDocCapture.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDocCapture, errors)) return false

        var fnReg = qmacro_function("__ecs4_reg_instantiate_{st.name}") $() : void {
            ecs4::RegisterOnInstantiate(ecs4::ecs4_hash(type<$t(st)>), $v(instantiate))
            ecs4::RegisterComponentCapture(ecs4::ecs4_hash(type<$t(st)>),
                @(var t : ecs4::EcsTemplate; idx : int; eid : ecs4::Entity) {
                    $c("Capture{st.name}ToTemplate")(t, idx, eid)
                })
            ecs4_doc::RegisterComponentDoc(ecs4::ecs4_hash(type<$t(st)>), $v(string(st.name)),
                @(var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocValue? {
                    return <- $c("__ecs4_doc_read_{st.name}")(cfg)
                },
                @(eid : ecs4::Entity) : ecs4_doc::EcsDocValue? {
                    return <- $c("__ecs4_doc_capture_{st.name}")(eid)
                })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnReg, errors)) return false
        return AddSharedComponentAccessors(st, tableName, needsGc, errors)
    }
}

[structure_macro(name="Event")]
class EventMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        if (StructNeedsGc(st)) {
            errors := "ecs4: [Event] '{st.name}' must be POD; the queue copies event bytes"
            return false
        }
        var fnEmit = qmacro_function("emit") $(eid : ecs4::Entity; ev : $t(st)) : void {
            var v = ev
            unsafe {
                ecs4::EnqueueEvent(ecs4::ecs4_hash(type<$t(st)>), eid, addr(v),
                    int(typeinfo sizeof(type<$t(st)>)))
            }
        }
        fnEmit.flags.generated = true
        fnEmit.moreFlags.mustInline = true
        fnEmit.body |> force_at(st.at)
        return AddGenerated(st._module, fnEmit, errors)
    }
}

[structure_macro(name="uses")]
class UsesMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        var attachStmts : array<ExpressionPtr>
        for (arg in args) {
            let value = get_annotation_argument_value(arg)
            if (!(value is tString)) {
                errors := "ecs4: [uses] argument '{arg.name}' must be a type name"
                return false
            }
            let typeName = string(value as tString)
            var compSt <- compiling_program() |> find_unique_structure(typeName)
            if (compSt == null) {
                errors := "ecs4: [uses] '{arg.name}' refers to unknown type '{typeName}'"
                return false
            }
            var fnAcc = qmacro_function(".`{arg.name}") $(entity : Ref(type<$t(st)>)) : Ref(type<$t(compSt)>) {
                return MakeRef(entity.eid, type<$t(compSt)>)
            }
            fnAcc.flags.generated = true
            fnAcc.body |> force_at(st.at)
            if (!AddGenerated(st._module, fnAcc, errors)) return false

            let ensureName = "Ensure{compSt.name}"
            attachStmts |> push(qmacro($c(ensureName)(eid)))
        }

        let usesName = "__ecs4_uses_{st.name}"
        var fnUses = qmacro_function(usesName) $(eid : ecs4::Entity) : void {
            $b(attachStmts)
        }
        fnUses.flags.generated = true
        fnUses.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnUses, errors)) return false

        var fnReg = qmacro_function("__ecs4_reguses_{st.name}") $() : void {
            ecs4::RegisterScriptUses(ecs4::ecs4_hash(type<$t(st)>), @(eid : ecs4::Entity) {
                $c(usesName)(eid)
            })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(st.at)
        return AddGenerated(st._module, fnReg, errors)
    }
}

[function_macro(name="on")]
class OnMacro : AstFunctionAnnotation {
    def override apply(var func : FunctionPtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let fname = string(func.name)
        var parts <- split(fname, "`")
        if (length(parts) != 2) {
            errors := "ecs4: [on] expects a script method, got '{fname}'"
            return false
        }
        let scriptName = parts[0]
        let methodName = parts[1]
        var scriptSt <- compiling_program() |> find_unique_structure(scriptName)
        if (scriptSt == null) {
            errors := "ecs4: [on] script type '{scriptName}' not found"
            return false
        }
        for (a in args) {
            let value = get_annotation_argument_value(a)
            let eventName = value is tString ? string(value as tString) : string(a.name)
            var eventSt <- compiling_program() |> find_unique_structure(eventName)
            if (eventSt == null) {
                errors := "ecs4: [on] '{fname}' refers to unknown event type '{eventName}'"
                return false
            }

            let hname = "__ecs4_on_{scriptName}_{methodName}"
            var fn = qmacro_function(hname) $(eid : ecs4::Entity; evp : void?) : void {
                if (evp == null) return
                var evp2 = unsafe(reinterpret<$t(eventSt)?>(evp))
                var ev = *evp2
                var s = default<$t(scriptSt)>
                s.entity = MakeRef(eid, type<$t(scriptSt)>)
                $c(fname)(s, ev)
            }
            fn.flags.generated = true
            fn.body |> force_at(func.at)
            if (!AddGenerated(compiling_module(), fn, errors)) return false

            var fnReg = qmacro_function("__ecs4_reg_on_{scriptName}_{methodName}") $() : void {
                ecs4::RegisterHandler(ecs4::ecs4_hash(type<$t(eventSt)>),
                    ecs4::ecs4_hash(type<$t(scriptSt)>), @(eid : ecs4::Entity; evp : void?) {
                    $c(hname)(eid, evp)
                })
            }
            fnReg.flags.generated = true
            fnReg.flags.init = true
            fnReg.body |> force_at(func.at)
            return AddGenerated(compiling_module(), fnReg, errors)
        }
        errors := "ecs4: [on] '{fname}' declares no event type"
        return false
    }
}

[function_macro(name="on_change")]
class OnChangeMacro : AstFunctionAnnotation {
    def override apply(var func : FunctionPtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let fname = string(func.name)
        var parts <- split(fname, "`")
        if (length(parts) != 2) {
            errors := "ecs4: [on_change] expects a script method, got '{fname}'"
            return false
        }
        let scriptName = parts[0]
        let methodName = parts[1]
        var scriptSt <- compiling_program() |> find_unique_structure(scriptName)
        if (scriptSt == null) {
            errors := "ecs4: [on_change] script type '{scriptName}' not found"
            return false
        }
        if (length(args) != 1) {
            errors := "ecs4: [on_change] expects one component type"
            return false
        }
        let first = get_annotation_argument_value(args[0])
        let compName = first is tString ? string(first as tString) : string(args[0].name)
        var compSt <- compiling_program() |> find_unique_structure(compName)
        if (compSt == null) {
            errors := "ecs4: [on_change] '{fname}' refers to unknown component '{compName}'"
            return false
        }
        if (StructNeedsGc(compSt)) {
            errors := "ecs4: [on_change] '{compName}' is non-POD; change tracking is POD-only for now"
            return false
        }

        let hname = "__ecs4_onchange_{scriptName}_{methodName}"
        var fn = qmacro_function(hname) $(eid : ecs4::Entity) : void {
            var c : $t(compSt)
            unsafe {
                ecs4::ecs4_get_into(type<$t(compSt)>, eid, c)
            }
            var s = default<$t(scriptSt)>
            s.entity = MakeRef(eid, type<$t(scriptSt)>)
            $c(fname)(s, c)
        }
        fn.flags.generated = true
        fn.body |> force_at(func.at)
        if (!AddGenerated(compiling_module(), fn, errors)) return false

        var fnReg = qmacro_function("__ecs4_reg_onchange_{scriptName}_{methodName}") $() : void {
            ecs4::RegisterComponentHandler(ecs4::ecs4_hash(type<$t(compSt)>),
                ecs4::ecs4_hash(type<$t(scriptSt)>), @(eid : ecs4::Entity) {
                    $c(hname)(eid)
                })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(func.at)
        return AddGenerated(compiling_module(), fnReg, errors)
    }
}

[function_macro(name="on_pair")]
class OnPairMacro : AstFunctionAnnotation {
    def override apply(var func : FunctionPtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let fname = string(func.name)
        var parts <- split(fname, "`")
        if (length(parts) != 2) {
            errors := "ecs4: [on_pair] expects a script method, got '{fname}'"
            return false
        }
        let scriptName = parts[0]
        let methodName = parts[1]
        var scriptSt <- compiling_program() |> find_unique_structure(scriptName)
        if (scriptSt == null) {
            errors := "ecs4: [on_pair] script type '{scriptName}' not found"
            return false
        }
        if (length(args) != 2) {
            errors := "ecs4: [on_pair] expects (Relationship, added|removed)"
            return false
        }
        let first = get_annotation_argument_value(args[0])
        let relName = first is tString ? string(first as tString) : string(args[0].name)
        var relSt <- compiling_program() |> find_unique_structure(relName)
        if (relSt == null) {
            errors := "ecs4: [on_pair] '{fname}' refers to unknown relationship '{relName}'"
            return false
        }
        let mode = string(args[1].name)
        var added = true
        if (mode == "added" || mode == "add") {
            added = true
        } elif (mode == "removed" || mode == "remove") {
            added = false
        } else {
            errors := "ecs4: [on_pair] second argument must be added or removed, got '{mode}'"
            return false
        }

        let hname = "__ecs4_onpair_{scriptName}_{methodName}"
        var fn = qmacro_function(hname) $(eid : ecs4::Entity; evp : void?) : void {
            if (evp == null) return
            var evp2 = unsafe(reinterpret<ecs4::PairEvent?>(evp))
            var ev = *evp2
            var s = default<$t(scriptSt)>
            s.entity = MakeRef(eid, type<$t(scriptSt)>)
            $c(fname)(s, ev)
        }
        fn.flags.generated = true
        fn.body |> force_at(func.at)
        if (!AddGenerated(compiling_module(), fn, errors)) return false

        var fnReg = qmacro_function("__ecs4_reg_onpair_{scriptName}_{methodName}") $() : void {
            ecs4::RegisterPairHandler(ecs4::ecs4_hash(type<$t(relSt)>), $v(added),
                ecs4::ecs4_hash(type<$t(scriptSt)>), @(eid : ecs4::Entity; evp : void?) {
                    $c(hname)(eid, evp)
                })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(func.at)
        return AddGenerated(compiling_module(), fnReg, errors)
    }
}

[structure_macro(name="Script")]
class ScriptMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        var fieldsToRemove : array<int>
        var comps : array<StructurePtr>
        var tables : array<string>
        var gcFlags : array<bool>
        var setFns : array<string>
        var delFns : array<string>
        var inits : array<ExpressionPtr>
        var origNames : array<string>
        var fieldTypes : array<TypeDeclPtr>
        for (idx in range(length(st.fields))) {
            let ft = st.fields[idx]._type.baseType
            if (st.fields[idx].name == "entity" || ft == Type.tFunction || ft == Type.tLambda || ft == Type.autoinfer) continue
            let fieldName = string(st.fields[idx].name)
            var ftype = clone_type(st.fields[idx]._type)
            let needsGc = NeedsGc(ftype)
            var comp = MakeFieldComponent(st, fieldName, ftype)
            var tableName = ""
            var setFn = ""
            var delFn = ""
            if (needsGc) {
                tableName = AddTable(st, comp, errors)
                if (empty(tableName)) return false
                setFn = "__ecs4_set_{comp.name}"
                delFn = "__ecs4_del_{comp.name}"
                var fnSet = qmacro_function(setFn) $(eid : ecs4::Entity; value : int) : void {
                    $i(tableName)[eid].value := value
                }
                fnSet.arguments[1]._type = clone_type(ftype)
                fnSet.flags.generated = true
                fnSet.body |> force_at(st.at)
                if (!AddGenerated(st._module, fnSet, errors)) return false
                var fnDel = qmacro_function(delFn) $(eid : ecs4::Entity) : void {
                    $i(tableName) |> erase(eid)
                }
                fnDel.flags.generated = true
                fnDel.body |> force_at(st.at)
                if (!AddGenerated(st._module, fnDel, errors)) return false
            }
            if (!AddScriptFieldAccessors(st, comp, fieldName, ftype, tableName, needsGc, errors)) return false
            var initExpr : ExpressionPtr
            if (st.fields[idx].init != null) {
                initExpr = clone_expression(st.fields[idx].init)
            } else {
                initExpr = qmacro(default<$t(ftype)>)
            }
            comps |> push(comp)
            tables |> push(tableName)
            gcFlags |> push(needsGc)
            setFns |> push(setFn)
            delFns |> push(delFn)
            inits |> push(initExpr)
            origNames |> push(fieldName)
            fieldTypes |> push(clone_type(ftype))
            fieldsToRemove |> push(idx)
        }
        // The document payload: the original fields, not the generated components. A script
        // block is saved as `script Door { open: true, locked: false }`, so the data struct
        // must keep the authoring names.
        var dataSt <- new Structure(name := "{st.name}__Data", at = st.at)
        if (empty(origNames)) {
            dataSt.fields |> resize(1)
            dataSt.fields[0].name := "pad"
            dataSt.fields[0]._type = qmacro_type(type<uint8>)
            dataSt.fields[0].init = qmacro(uint8(0))
            dataSt.fields[0].at = st.at
        } else {
            for (i in range(length(origNames))) {
                let fi = length(dataSt.fields)
                dataSt.fields |> resize(fi + 1)
                dataSt.fields[fi].name := origNames[i]
                dataSt.fields[fi]._type = clone_type(fieldTypes[i])
                dataSt.fields[fi].at = st.at
            }
        }
        st._module |> add_structure(dataSt)

        for (k in range(length(fieldsToRemove))) {
            let idx = fieldsToRemove[length(fieldsToRemove) - 1 - k]
            st.fields |> erase(idx)
        }

        var hasEntity = false
        for (f in st.fields) {
            if (f.name == "entity") {
                hasEntity = true
            }
        }
        if (!hasEntity) {
            st |> add_structure_field("entity", qmacro_type(type<Ref(type<$t(st)>)>), default<ExpressionPtr>)
        }

        // Marker component: lets Destroy find attached scripts and detach them first.
        var marker <- new Structure(name := "{st.name}__marker", at = st.at)
        marker.fields |> resize(1)
        marker.fields[0].name := "pad"
        marker.fields[0]._type = qmacro_type(type<uint8>)
        marker.fields[0].at = st.at
        st._module |> add_structure(marker)

        var fieldNames : array<string>
        for (comp in comps) {
            fieldNames |> push(string(comp.name))
        }
        if (!AddAccessStringFunction(st._module, st.at, "{st.name}Fields", join(fieldNames, ","), errors)) return false

        var attachStmts : array<ExpressionPtr>
        for (comp, tableName, needsGc, setFn, init in comps, tables, gcFlags, setFns, inits) {
            if (needsGc) {
                var setIfMissing = qmacro_block() {
                    if (!key_exists($i(tableName), eid)) {
                        $c(setFn)(eid, $e(init))
                    }
                }
                attachStmts |> push(setIfMissing)
            } else {
                var addIfMissing = qmacro_block() {
                    if (!unsafe(ecs4::ecs4_has_any(type<$t(comp)>, eid))
                        && ecs4::OnInstantiatePolicy(ecs4::ecs4_hash(type<$t(comp)>))
                            != ecs4::ECS4_ON_INSTANTIATE_INHERIT) {
                        unsafe {
                            var c <- default<$t(comp)>
                            c.value := $e(init)
                            ecs4::ecs4_add_any(eid, type<$t(comp)>, addr(c))
                        }
                    }
                }
                attachStmts |> push(addIfMissing)
            }
        }
        attachStmts |> push(qmacro_block() {
            unsafe {
                var m = default<$t(marker)>
                ecs4::ecs4_add_any(eid, type<$t(marker)>, addr(m))
            }
        })
        attachStmts |> push(qmacro(ecs4::AttachScriptUses(eid, ecs4::ecs4_hash(type<$t(st)>))))
        attachStmts |> push(qmacro(ecs4::RegisterAttached(eid, ecs4::ecs4_hash(type<$t(st)>))))
        var fnAttach = qmacro_function("Attach{st.name}") $(eid : ecs4::Entity) : void {
            $b(attachStmts)
        }
        fnAttach.flags.generated = true
        fnAttach.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnAttach, errors)) return false

        var detachStmts : array<ExpressionPtr>
        detachStmts |> push(qmacro(ecs4::UnregisterAttached(eid, ecs4::ecs4_hash(type<$t(st)>))))
        detachStmts |> push(qmacro_block() {
            unsafe {
                ecs4::ecs4_remove_any(eid, type<$t(marker)>)
            }
        })
        for (comp, tableName, needsGc, delFn in comps, tables, gcFlags, delFns) {
            if (needsGc) {
                detachStmts |> push(qmacro($c(delFn)(eid)))
            } else {
                detachStmts |> push(qmacro_block() {
                    unsafe {
                        ecs4::ecs4_remove_any(eid, type<$t(comp)>)
                    }
                })
            }
        }
        var fnDetach = qmacro_function("Detach{st.name}") $(eid : ecs4::Entity) : void {
            $b(detachStmts)
        }
        fnDetach.flags.generated = true
        fnDetach.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDetach, errors)) return false

        // Typed composition: `Attach(eid, type<Door>)`, `Detach`, `HasScript` overloads let
        // generic code attach scripts without knowing the generated `AttachDoor` name.
        var fnAttachTyped = qmacro_function("Attach") $(eid : ecs4::Entity; t : type<$t(st)>) : void {
            $c("Attach{st.name}")(eid)
        }
        fnAttachTyped.flags.generated = true
        fnAttachTyped.moreFlags.mustInline = true
        fnAttachTyped.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnAttachTyped, errors)) return false

        var fnDetachTyped = qmacro_function("Detach") $(eid : ecs4::Entity; t : type<$t(st)>) : void {
            $c("Detach{st.name}")(eid)
        }
        fnDetachTyped.flags.generated = true
        fnDetachTyped.moreFlags.mustInline = true
        fnDetachTyped.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDetachTyped, errors)) return false

        var fnHasTyped = qmacro_function("HasScript") $(eid : ecs4::Entity; t : type<$t(st)>) : bool {
            return ecs4::HasScript(eid, ecs4::ecs4_hash(type<$t(st)>))
        }
        fnHasTyped.flags.generated = true
        fnHasTyped.moreFlags.mustInline = true
        fnHasTyped.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnHasTyped, errors)) return false

        // Script block: Save reads the fields into `<Script>__Data`, Load attaches the script
        // and writes the block back. The document layer stores the data struct, not the
        // generated `Script__field` components.
        var saveStmts : array<ExpressionPtr>
        var loadStmts : array<ExpressionPtr>
        for (i in range(length(origNames))) {
            let fieldName = origNames[i]
            saveStmts |> push(qmacro_block() {
                d.$f(fieldName) := s.$f(fieldName);
            })
            if (gcFlags[i]) {
                // A non-POD getter returns a clone, so `s.field := value` would write into
                // that temporary. The generated setter writes the side table directly.
                loadStmts |> push(qmacro_block() {
                    $c(setFns[i])(eid, clone(d.$f(fieldName)));
                })
            } else {
                loadStmts |> push(qmacro_block() {
                    s.$f(fieldName) := d.$f(fieldName);
                })
            }
        }
        var fnSave = qmacro_function("Save{st.name}") $(eid : ecs4::Entity) : int {
            var d <- default<$t(dataSt)>
            var s = ecs4::MakeRef(eid, type<$t(st)>)
            $b(saveStmts)
            return <- d
        }
        fnSave.result = qmacro_type(type<$t(dataSt)>)
        fnSave.flags.generated = true
        fnSave.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnSave, errors)) return false

        var fnLoad = qmacro_function("Load{st.name}") $(eid : ecs4::Entity; d : $t(dataSt)) : void {
            $c("Attach{st.name}")(eid)
            var s = ecs4::MakeRef(eid, type<$t(st)>)
            $b(loadStmts)
        }
        fnLoad.flags.generated = true
        fnLoad.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnLoad, errors)) return false

        var fnAddTpl = qmacro_function("Add{st.name}ToTemplate") $(var t : ecs4::EcsTemplate; idx : int; data : $t(dataSt)) : void {
            var captured <- default<$t(dataSt)>
            captured := data
            unsafe {
                (*t.nodes[idx]).scripts |> push(@(eid : ecs4::Entity) : void {
                    $c("Load{st.name}")(eid, captured)
                })
            }
        }
        fnAddTpl.flags.generated = true
        fnAddTpl.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnAddTpl, errors)) return false

        // Document IO: the block payload (`<Script>__Data`) is what a document stores, so a
        // document never sees the generated `Script__field` components or the marker.
        var fnDocRead = qmacro_function("__ecs4_doc_read_{st.name}") $(var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocValue? {
            var data <- default<$t(dataSt)>
            ecs4_doc::ReadInto(cfg, data)
            var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                name = $v(string(st.name)), saved = ecs4_doc::WriteCfgText(cfg))
            unsafe {
                v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                    $c("Add{st.name}ToTemplate")(t, idx, data)
                }
            }
            return <- v
        }
        fnDocRead.flags.generated = true
        fnDocRead.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDocRead, errors)) return false

        var fnDocCapture = qmacro_function("__ecs4_doc_capture_{st.name}") $(eid : ecs4::Entity) : ecs4_doc::EcsDocValue? {
            if (!ecs4::HasScript(eid, ecs4::ecs4_hash(type<$t(st)>))) return null
            var data <- $c("Save{st.name}")(eid)
            var saved = ecs4_doc::WriteValue(data)
            var v <- new ecs4_doc::EcsDocValue(hash = ecs4::ecs4_hash(type<$t(st)>),
                name = $v(string(st.name)), saved = saved)
            unsafe {
                v.spawn = @(var t : ecs4::EcsTemplate; idx : int) : void {
                    $c("Add{st.name}ToTemplate")(t, idx, data)
                }
            }
            return <- v
        }
        fnDocCapture.flags.generated = true
        fnDocCapture.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnDocCapture, errors)) return false

        // Destroy path: erase side tables only; ecs4_destroy removes the whole row in one
        // operation, so POD fields must not be removed one by one here.
        var cleanupStmts : array<ExpressionPtr>
        for (comp, tableName, needsGc, delFn in comps, tables, gcFlags, delFns) {
            if (needsGc) {
                cleanupStmts |> push(qmacro($c(delFn)(eid)))
            }
        }
        var fnCleanup = qmacro_function("Cleanup{st.name}") $(eid : ecs4::Entity) : void {
            $b(cleanupStmts)
        }
        fnCleanup.flags.generated = true
        fnCleanup.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnCleanup, errors)) return false

        var copyStmts : array<ExpressionPtr>
        for (comp, tableName, needsGc in comps, tables, gcFlags) {
            if (!needsGc) continue
            copyStmts |> push(qmacro_block() {
                if (key_exists($i(tableName), from)) {
                    unsafe {
                        var src & = $i(tableName)[from]
                        $i(tableName)[to] := src
                    }
                }
            })
        }
        var fnCopy = qmacro_function("Copy{st.name}") $(from : ecs4::Entity; to : ecs4::Entity) : void {
            $b(copyStmts)
        }
        fnCopy.flags.generated = true
        fnCopy.body |> force_at(st.at)
        if (!AddGenerated(st._module, fnCopy, errors)) return false
        var fnReg = qmacro_function("__ecs4_reg_{st.name}") $() : void {
            ecs4::RegisterScript(ecs4::ecs4_hash(type<$t(st)>),
                ecs4::ecs4_hash(type<$t(marker)>), @(eid : ecs4::Entity) {
                    $c("Attach{st.name}")(eid)
                }, @(eid : ecs4::Entity) {
                    $c("Detach{st.name}")(eid)
                }, @(eid : ecs4::Entity) {
                    $c("Cleanup{st.name}")(eid)
                }, @(from : ecs4::Entity; to : ecs4::Entity) {
                    $c("Copy{st.name}")(from, to)
                }, @(var t : ecs4::EcsTemplate; idx : int; eid : ecs4::Entity) {
                    var payload <- $c("Save{st.name}")(eid)
                    $c("Add{st.name}ToTemplate")(t, idx, payload)
                }, $v(string(st.name)), ecs4::ecs4_hash(type<$t(dataSt)>))
            ecs4_doc::RegisterScriptDoc(ecs4::ecs4_hash(type<$t(st)>), $v(string(st.name)),
                @(var cfg : ConfigFormat::StructField?) : ecs4_doc::EcsDocValue? {
                    return <- $c("__ecs4_doc_read_{st.name}")(cfg)
                },
                @(eid : ecs4::Entity) : ecs4_doc::EcsDocValue? {
                    return <- $c("__ecs4_doc_capture_{st.name}")(eid)
                })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(st.at)
        return AddGenerated(st._module, fnReg, errors)
    }
}

def private AddDeclaredAccess(var st : StructurePtr; var args : AnnotationArgumentList; suffix : string; var errors : das_string) : bool {
    var names : array<string>
    for (arg in args) {
        var compSt <- compiling_program() |> find_unique_structure(string(arg.name))
        if (compSt == null) {
            errors := "ecs4: [{suffix}] '{arg.name}' refers to unknown type"
            return false
        }
        names |> push(string(arg.name))
    }
    return AddAccessStringFunction(st._module, st.at, "{st.name}{suffix}", join(names, ","), errors)
}

[structure_macro(name="reads")]
class ReadsMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        return AddDeclaredAccess(st, args, "Reads", errors)
    }
}

[structure_macro(name="writes")]
class WritesMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        return AddDeclaredAccess(st, args, "Writes", errors)
    }
}

//! Stub: access is declared explicitly as comma-separated names. The scheduler and
//! inference from `var` parameters are later steps.
[function_macro(name="system")]
class SystemMacro : AstFunctionAnnotation {
    def override apply(var func : FunctionPtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        let name = string(func.name)
        let readsArg = find_arg(args, "reads")
        let writesArg = find_arg(args, "writes")
        let reads = readsArg is tString ? string(readsArg as tString) : ""
        let writes = writesArg is tString ? string(writesArg as tString) : ""
        for (spec in [reads, writes]) {
            if (empty(spec)) continue
            for (part in split(spec, ",")) {
                var compSt <- compiling_program() |> find_unique_structure(part)
                if (compSt == null) {
                    errors := "ecs4: [system] '{func.name}' refers to unknown component '{part}'"
                    return false
                }
            }
        }
        let phaseArg = find_arg(args, "phase")
        let phase = phaseArg is tString ? string(phaseArg as tString) : "fixed"
        let afterArg = find_arg(args, "after")
        let after = afterArg is tString ? string(afterArg as tString) : ""
        let beforeArg = find_arg(args, "before")
        let before = beforeArg is tString ? string(beforeArg as tString) : ""
        let mod = compiling_module()
        if (!AddAccessStringFunction(mod, func.at, "{name}Reads", reads, errors)) return false
        if (!AddAccessStringFunction(mod, func.at, "{name}Writes", writes, errors)) return false

        if (empty(func.arguments)) {
            var fnReg = qmacro_function("__ecs4_reg_system_{name}") $() : void {
                ecs4::RegisterSystem($v(name), $v(phase), $v(after), $v(before), $v(reads), $v(writes), @() {
                    $c(name)()
                })
            }
            fnReg.flags.generated = true
            fnReg.flags.init = true
            fnReg.body |> force_at(func.at)
            return AddGenerated(mod, fnReg, errors)
        }

        // Typed system arguments are an implicit query. The original function stays the body;
        // a generated no-arg wrapper builds the query and calls it per row.
        var eidArg : VariablePtr
        var comps : array<VariablePtr>
        var scriptArgs : array<VariablePtr>
        var scriptMarkers : array<StructurePtr>
        var pairArg : VariablePtr
        var pairSt : StructurePtr
        for (a in func.arguments) {
            let aname = string(a.name)
            if (aname == "eid" || a._type.baseType == Type.tDistinct) {
                if (eidArg != null) {
                    errors := "ecs4: [system] '{name}' has more than one entity argument"
                    return false
                }
                eidArg = a
                continue
            }
            let st = a._type.structType
            if (st == null) {
                errors := "ecs4: [system] '{name}' argument '{aname}' must be a component, script or Pair(type<R>)"
                return false
            }
            let sname = string(st.name)
            if (starts_with(sname, "Pair<") || ends_with(sname, "__Pair")) {
                if (pairArg != null) {
                    errors := "ecs4: [system] '{name}' supports one Pair argument"
                    return false
                }
                var inner = ""
                if (starts_with(sname, "Pair<")) {
                    inner = slice(sname, 5, length(sname) - 1)
                } else {
                    inner = slice(sname, 0, length(sname) - 6)
                }
                pairSt = FindStructure(inner)
                if (pairSt == null) {
                    errors := "ecs4: [system] '{name}' cannot resolve pair relationship '{inner}'"
                    return false
                }
                pairArg = a
            } else {
                var markerSt <- FindStructure("{sname}__marker")
                if (markerSt != null) {
                    scriptArgs |> push(a)
                    scriptMarkers |> push(markerSt)
                } else {
                    if (NeedsGc(a._type)) {
                        errors := "ecs4: [system] '{name}' non-POD component '{aname}' is not queryable"
                        return false
                    }
                    comps |> push(a)
                }
            }
        }
        if (length(comps) + length(scriptArgs) > 4) {
            errors := "ecs4: [system] '{name}' has more than four component/marker terms"
            return false
        }

        let suffix = "{func.at.line}_{func.at.column}"
        let qname = "sys_q_{suffix}"
        let rowsName = "sys_rows_{suffix}"
        let rowName = "sys_row_{suffix}"
        let scopeName = "sys_scope_{suffix}"

        var all : array<ExpressionPtr>
        add_query_let(all, qname, false, qmacro_type(type<ecs4::Query>), null, func.at)
        for (a in comps) {
            all |> push(qmacro(ecs4::QueryWith($i(qname), type<$t(a._type.structType)>)))
        }
        for (m in scriptMarkers) {
            all |> push(qmacro(ecs4::QueryWithHash($i(qname), ecs4::ecs4_hash(type<$t(m)>))))
        }
        if (pairSt != null) {
            all |> push(qmacro(ecs4::QueryPair($i(qname), type<$t(pairSt)>)))
        }

        var body : array<ExpressionPtr>
        if (eidArg != null) {
            var etype = clone_type(eidArg._type)
            etype.flags.constant = false
            etype.flags.ref = false
            add_query_let(body, string(eidArg.name), false, etype, qmacro($i(rowName).eid), eidArg.at)
        }
        for (a in scriptArgs) {
            var stype = clone_type(a._type)
            stype.flags.constant = false
            stype.flags.ref = false
            let sname = string(a.name)
            add_query_let(body, sname, false, stype, null, a.at)
            var setEntity = qmacro_block() {
                $i(sname).entity = MakeRef($i(rowName).eid, type<$t(a._type.structType)>)
            }
            push_query_block(body, setEntity)
        }
        for (a, ci in comps, count()) {
            let aname = string(a.name)
            let archName = "sys_arch_{suffix}_{ci}"
            let colName = "sys_col_{suffix}_{ci}"
            let viewName = "sys_view_{suffix}_{ci}"
            let hashExpr = qmacro(ecs4::ecs4_hash(type<$t(a._type.structType)>))
            var setupView = qmacro_block() {
                var $i(archName) & = ecs4::ecs4_archetype($i(rowName).arch)
                let $i(colName) = ecs4::ecs4_column_index($i(archName), $e(hashExpr))
                var $i(viewName) <- unsafe(ecs4::ecs4_view(type<$t(a._type.structType)>,
                    $i(archName).columns[$i(colName)], $i(archName).size))
            }
            push_query_block(body, setupView)
            var ctype = clone_type(a._type)
            ctype.flags.constant = false
            ctype.flags.ref = false
            add_query_let(body, aname, true, ctype, qmacro(unsafe($i(viewName)[$i(rowName).row])), a.at)

            let watchName = "sys_watch_{suffix}_{ci}"
            let oldName = "sys_old_{suffix}_{ci}"
            add_query_let(body, watchName, false, qmacro_type(type<bool>),
                qmacro(ecs4::HasComponentWatchers($e(hashExpr))), a.at)
            add_query_let(body, oldName, false, clone_type(a._type), null, a.at)
            let guardName = "sys_guard_{suffix}_{ci}"
            var watchStmt = qmacro_block() {
                var inscope $i(guardName) <- unsafe(ecs4::WatchComponent($i(rowName).eid,
                    $e(hashExpr), unsafe(addr($i(oldName))), unsafe(addr($i(aname))),
                    int(typeinfo sizeof(type<$t(a._type.structType)>)), $i(watchName)))
            }
            push_query_block(body, watchStmt)
        }
        if (pairArg != null) {
            let pname = string(pairArg.name)
            var ptype = clone_type(pairArg._type)
            ptype.flags.constant = false
            ptype.flags.ref = false
            add_query_let(body, pname, false, ptype, null, pairArg.at)
            var setTarget = qmacro_block() {
                $i(pname).target = $i(rowName).target
            }
            push_query_block(body, setTarget)
            body |> push(qmacro(ecs4::QueryRowGetPair($i(rowName), type<$t(pairSt)>, $i(pname).value)))
        }

        var bodyCall <- new ExprCall(at = func.at, name := name)
        for (a in func.arguments) {
            var argExpr = qmacro($i(string(a.name)))
            bodyCall.arguments |> emplace_new <| argExpr
        }
        body |> push(bodyCall)
        if (pairArg != null) {
            let pname = string(pairArg.name)
            body |> push(qmacro(ecs4::QueryRowSetPair($i(rowName), type<$t(pairSt)>, $i(pname).value)))
        }

        var loopBlk = qmacro_block() {
            var inscope $i(scopeName) <- ecs4::BeginQueryScope()
            var $i(rowsName) <- ecs4::QueryRows($i(qname))
            for ($i(rowName) in $i(rowsName)) {
                $b(body)
            }
        }
        push_query_block(all, loopBlk)
        var fnWrapper = qmacro_function("__ecs4_sys_{name}") $() : void {
            $b(all)
        }
        fnWrapper.flags.generated = true
        fnWrapper.body |> force_at(func.at)
        if (!AddGenerated(mod, fnWrapper, errors)) return false

        var fnReg = qmacro_function("__ecs4_reg_system_{name}") $() : void {
            ecs4::RegisterSystem($v(name), $v(phase), $v(after), $v(before), $v(reads), $v(writes), @() {
                $c("__ecs4_sys_{name}")()
            })
        }
        fnReg.flags.generated = true
        fnReg.flags.init = true
        fnReg.body |> force_at(func.at)
        return AddGenerated(mod, fnReg, errors)
    }
}

[call_macro(name="query")]
class QueryMacro : AstCallMacro {
    def override visit(prog : ProgramPtr; mod : Module?; var expr : ExprCallMacro?) : ExpressionPtr {
        macro_verify(length(expr.arguments) >= 1 && length(expr.arguments) <= 2, prog, expr.at,
            "expecting query() $(...) or query(target) $(...)")
        var targetArg : ExpressionPtr
        var blockArg : ExpressionPtr
        for (arg in expr.arguments) {
            if (arg is ExprMakeBlock) {
                blockArg = arg
            } else {
                targetArg = arg
            }
        }
        macro_verify(blockArg != null && blockArg is ExprMakeBlock, prog, expr.at, "expecting query() $(...)")
        var mblk = blockArg as ExprMakeBlock
        macro_verify(mblk._block is ExprBlock, prog, expr.at, "query: the argument is not a block")
        var qblk = mblk._block as ExprBlock
        macro_verify(empty(qblk.finalList), prog, expr.at, "query: `finally` is not supported")

        let suffix = "{expr.at.line}_{expr.at.column}"
        let qname = "qs_q_{suffix}"
        let rowsName = "qs_rows_{suffix}"
        let rowName = "qs_row_{suffix}"

        var eidArg : VariablePtr
        var comps : array<VariablePtr>
        var scriptArgs : array<VariablePtr>
        var scriptMarkers : array<StructurePtr>
        var pairArg : VariablePtr
        var pairSt : StructurePtr
        for (a in qblk.arguments) {
            let aname = string(a.name)
            if (aname == "eid" || a._type.baseType == Type.tDistinct) {
                if (eidArg != null) {
                    macro_error(prog, a.at, "query: only one entity argument is supported")
                    return null
                }
                eidArg = a
                continue
            }
            let st = a._type.structType
            if (st == null) {
                macro_error(prog, a.at, "query: argument '{aname}' must be a component or Pair(type<R>)")
                return null
            }
            let sname = string(st.name)
            if (starts_with(sname, "Pair<")) {
                if (pairArg != null) {
                    macro_error(prog, a.at, "query: only one Pair term is supported")
                    return null
                }
                let inner = slice(sname, 5, length(sname) - 1)
                pairSt = FindStructure(inner)
                if (pairSt == null) {
                    macro_error(prog, a.at, "query: can't resolve pair relationship '{inner}'")
                    return null
                }
                pairArg = a
            } else {
                var markerSt <- FindStructure("{sname}__marker")
                if (markerSt != null) {
                    scriptArgs |> push(a)
                    scriptMarkers |> push(markerSt)
                } else {
                    if (NeedsGc(a._type)) {
                        macro_error(prog, a.at, "query: non-POD component '{aname}' is not queryable")
                        return null
                    }
                    comps |> push(a)
                }
            }
        }

        if (length(comps) + length(scriptArgs) > 4) {
            macro_error(prog, expr.at, "query: at most four component/marker terms are supported")
            return null
        }

        var all : array<ExpressionPtr>
        add_query_let(all, qname, false, qmacro_type(type<ecs4::Query>), null, expr.at)
        for (a in comps) {
            all |> push(qmacro(ecs4::QueryWith($i(qname), type<$t(a._type.structType)>)))
        }
        for (m in scriptMarkers) {
            all |> push(qmacro(ecs4::QueryWithHash($i(qname), ecs4::ecs4_hash(type<$t(m)>))))
        }
        if (pairSt != null) {
            if (targetArg != null) {
                all |> push(qmacro(ecs4::QueryPair($i(qname), type<$t(pairSt)>, $e(targetArg))))
            } else {
                all |> push(qmacro(ecs4::QueryPair($i(qname), type<$t(pairSt)>)))
            }
        } elif (targetArg != null) {
            macro_error(prog, expr.at, "query: a target argument requires a Pair term")
            return null
        }

        var body : array<ExpressionPtr>
        if (eidArg != null) {
            var etype = clone_type(eidArg._type)
            etype.flags.constant = false
            etype.flags.ref = false
            add_query_let(body, string(eidArg.name), false, etype, qmacro($i(rowName).eid), eidArg.at)
        }
        for (a, si in scriptArgs, count()) {
            let sname = string(a.name)
            var stype = clone_type(a._type)
            stype.flags.constant = false
            stype.flags.ref = false
            add_query_let(body, sname, false, stype, null, a.at)
            var setEntity = qmacro_block() {
                $i(sname).entity = MakeRef($i(rowName).eid, type<$t(a._type.structType)>)
            }
            push_query_block(body, setEntity)
        }
        for (a, ci in comps, count()) {
            let aname = string(a.name)
            let archName = "qs_arch_{suffix}_{ci}"
            let colName = "qs_col_{suffix}_{ci}"
            let viewName = "qs_view_{suffix}_{ci}"
            let hashExpr = qmacro(ecs4::ecs4_hash(type<$t(a._type.structType)>))
            var setupView = qmacro_block() {
                var $i(archName) & = ecs4::ecs4_archetype($i(rowName).arch)
                let $i(colName) = ecs4::ecs4_column_index($i(archName), $e(hashExpr))
                var $i(viewName) <- unsafe(ecs4::ecs4_view(type<$t(a._type.structType)>,
                    $i(archName).columns[$i(colName)], $i(archName).size))
            }
            push_query_block(body, setupView)
            var ctype = clone_type(a._type)
            ctype.flags.constant = false
            ctype.flags.ref = false
            add_query_let(body, aname, true, ctype,
                qmacro(unsafe($i(viewName)[$i(rowName).row])), a.at)

            let watchName = "qs_watch_{suffix}_{ci}"
            let oldName = "qs_old_{suffix}_{ci}"
            add_query_let(body, watchName, false, qmacro_type(type<bool>),
                qmacro(ecs4::HasComponentWatchers($e(hashExpr))), a.at)
            add_query_let(body, oldName, false, clone_type(a._type), null, a.at)
            let guardName = "qs_guard_{suffix}_{ci}"
            var watchStmt = qmacro_block() {
                var inscope $i(guardName) <- unsafe(ecs4::WatchComponent($i(rowName).eid,
                    $e(hashExpr), unsafe(addr($i(oldName))), unsafe(addr($i(aname))),
                    int(typeinfo sizeof(type<$t(a._type.structType)>)), $i(watchName)))
            }
            push_query_block(body, watchStmt)
        }
        if (pairArg != null) {
            let pname = string(pairArg.name)
            var ptype = clone_type(pairArg._type)
            ptype.flags.constant = false
            ptype.flags.ref = false
            add_query_let(body, pname, false, ptype, null, pairArg.at)
            var setTarget = qmacro_block() {
                $i(pname).target = $i(rowName).target
            }
            push_query_block(body, setTarget)
            body |> push(qmacro(ecs4::QueryRowGetPair($i(rowName), type<$t(pairSt)>, $i(pname).value)))
        }
        for (l in qblk.list) {
            body |> push(clone_expression(l))
        }
        if (pairArg != null) {
            let pname = string(pairArg.name)
            body |> push(qmacro(ecs4::QueryRowSetPair($i(rowName), type<$t(pairSt)>, $i(pname).value)))
        }

        let scopeName = "qs_scope_{suffix}"
        var loopBlk = qmacro_block() {
            var inscope $i(scopeName) <- ecs4::BeginQueryScope()
            var $i(rowsName) <- ecs4::QueryRows($i(qname))
            for ($i(rowName) in $i(rowsName)) {
                $b(body)
            }
        }
        push_query_block(all, loopBlk)
        var res = qmacro_block() {
            $b(all)
        }
        res |> force_at(expr.at)
        res.genFlags.alwaysSafe = true
        if (res is ExprBlock) {
            return res
        }
        return <- move_unquote_block(res)
    }
}
