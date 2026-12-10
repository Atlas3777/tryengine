options gen2
options relaxed_assign = false

module Flow shared public

//! Linear sequences with `wait`, as a method of a `[Script]`.
//!
//!     [Script]
//!     struct Door {
//!         open : bool = false
//!
//!         [flow]
//!         def Open(speed : float) {
//!             Tween(entity.eid, 0.0f, 1.0f, speed)     // ordinary call, runs now
//!             wait(speed)                              // suspend the flow here
//!             entity.open := true                      // a plain script field write
//!         }
//!     }
//!
//!     self.Open(0.5f)                                  // start: an ordinary method call
//!
//! `[flow]` splits the body at every `wait` into blocks of a control flow graph and puts the
//! block index plus what it waits for into a generated component on the script's entity.
//! Locals and the parameters after `self` become fields of that component, which is what lets
//! the body read as straight-line code. The state is an ordinary ECS component, so it survives
//! a hot reload and a world snapshot, and the game decides whether to keep it.
//!
//! `wait` may stand anywhere - inside `if`, inside `while`, next to `break`/`continue`/`return`:
//! the body is lowered to blocks and jumps, exactly like a bytecode routine. Blocks only split
//! where a wait or a branch needs it, and the whole graph runs within one fixed tick until it
//! hits a wait, so a branch costs nothing.
//!
//! A wait is either a number of seconds or an event:
//!
//!     wait(0.5f)                        // time
//!     wait(Event(type<DoorOpened>))      // until the entity gets that event
//!
//! Events belong to scripts and this flow already lives in one, so the wake-up is an `[on]`
//! handler of that same script: nothing new is generated, nothing is attached, and no other
//! entity pays for it.
//!
//! Locals must be POD (numbers, vectors, POD structs); a string or an array is refused because
//! the component lives in archetype bytes. A `wait` or a `return` inside a `for` loop is refused
//! too: a `for` keeps its native iterator, which can not cross a suspend - write `while`
//! instead.
//!
//! `Schedule::Tick` drives every flow: `wait(0.0f)` still yields a fixed tick.

require daslib/ast
require daslib/ast_boost
require daslib/strings_boost
require daslib/templates_boost
require tryengine/ecs/Ecs public
require tryengine/ecs/EcsMacros public
require tryengine/ecs/Schedule public

//! Suspends the enclosing `[flow]` for `seconds`. Outside a `[flow]` function this traps.
[never_inline]
def public wait(seconds : float) : void {
    panic("Flow::wait() is only valid inside a [flow] function")
}

//! Suspends the enclosing `[flow]` until its entity gets event `t`.
[never_inline]
def public wait(ev : uint64) : void {
    panic("Flow::wait() is only valid inside a [flow] function")
}

//! The event to wait for: `wait(Event(type<DoorOpened>))`. The value is the event hash the
//! generated wake-up compares against.
def public Event(t : type<auto(TT)>) : uint64 {
    return Ecs::ecs_hash(type<TT>)
}

//! `Event` is generic, so its call name arrives mangled as `__::Flow`Event`<hash>`; a plain
//! call keeps its own name.
def private FlowCallName(name : string) : string {
    let parts <- split(name, "`")
    if (length(parts) >= 2) {
        return parts[1]
    }
    return name
}

//! True when a value of this type owns daslang GC memory; such a local can not be a field of
//! the flow component, because a component lives in raw archetype bytes.
def private FlowNeedsGc(var t : TypeDeclPtr) : bool {
    if (t == null) {
        return false
    }
    if (t.baseType == Type.tString || t.baseType == Type.tArray || t.baseType == Type.tTable
        || t.baseType == Type.tLambda || t.baseType == Type.tTuple || t.baseType == Type.tVariant) {
        return true
    }
    if ((t.baseType == Type.tFixedArray || t.baseType == Type.tDistinct) && t.firstType != null) {
        return FlowNeedsGc(t.firstType)
    }
    if (t.baseType == Type.tStructure && t.structType != null) {
        for (fld in t.structType.fields) {
            if (fld.flags.classMethod) {
                continue
            }
            if (FlowNeedsGc(fld._type)) {
                return true
            }
        }
    }
    return false
}

//! The event type of `wait(Event(type<T>))`, or null when the argument is something else.
def private FlowEventType(arg : ExpressionPtr) : TypeDeclPtr {
    if (!(arg is ExprCall)) {
        return null
    }
    let call = arg as ExprCall
    if (FlowCallName(string(call.name)) != "Event") {
        return null
    }
    if (length(call.arguments) != 1) {
        return null
    }
    let t = call.arguments[0]
    if (!(t is ExprTypeDecl)) {
        return null
    }
    return (t as ExprTypeDecl)._type
}

//! Read-only totals of the original body; the lowering must account for every one of them.
class private FlowScan : AstVisitor {
    waits : int = 0
    returns : int = 0

    def override preVisitExprCall(expr : ExprCall?) : void {
        if (string(expr.name) == "wait") {
            waits += 1
        }
    }

    def override visitExprReturn(var expr : ExprReturn?) : ExpressionPtr {
        returns += 1
        return expr
    }
}

//! Rewrites every mention of a hoisted variable into a field of the run component, and every
//! mention of `self` into the script handle the generated block binds.
class private FlowHoistVisitor : AstVisitor {
    @do_not_delete vars : array<VariablePtr>
    @do_not_delete names : array<string>
    @do_not_delete selfVar : VariablePtr
    runName : string
    selfName : string

    def override visitExprVar(var expr : ExprVar?) : ExpressionPtr {
        let v = expr.variable
        if (v != null && v == selfVar) {
            var selfRef = qmacro($i(selfName))
            selfRef.at := expr.at
            return selfRef
        }
        if (v != null) {
            for (hoisted, i in vars, count()) {
                if (hoisted == v) {
                    var repl = qmacro($i(runName).$f(names[i]))
                    repl.at := expr.at
                    return repl
                }
            }
        }
        return expr
    }
}

//! The lowering accumulator: blocks of the control flow graph, the hoisted variables, and the
//! first error found.
struct private FlowCfg {
    blocks  : array<ExpressionPtr>
    vars    : array<VariablePtr>
    names   : array<string>
    events  : array<TypeDeclPtr>
    waits   : int = 0
    returns : int = 0
    err     : string
}

def private FlowCfgNew(var cfg : FlowCfg; at : LineInfo) : int {
    var fresh <- new ExprBlock(at = at)
    cfg.blocks |> push(fresh)
    return length(cfg.blocks) - 1
}

def private FlowCfgAdd(var cfg : FlowCfg; id : int; var stmt : ExpressionPtr) {
    var blk = cfg.blocks[id] as ExprBlock
    blk.list |> push(stmt)
}

//! Ends block `id` with an unconditional jump, and keeps the machine running this tick.
def private FlowCfgJump(var cfg : FlowCfg; id : int; runName : string; target : int) {
    var jmp = qmacro_expr() { $i(runName).pc = $v(target) }
    FlowCfgAdd(cfg, id, jmp)
    var go = qmacro_expr() { flow_go = true }
    FlowCfgAdd(cfg, id, go)
}

//! Ends block `id` by parking the flow: the next tick continues at `target`.
def private FlowCfgStop(var cfg : FlowCfg; id : int; runName : string; target : int) {
    var stop = qmacro_expr() { $i(runName).pc = $v(target) }
    FlowCfgAdd(cfg, id, stop)
}

//! Ends block `id` with a two-way jump: `pc = cond ? a : b`.
def private FlowCfgBranch(var cfg : FlowCfg; id : int; runName : string; cond : ExpressionPtr;
                          a : int; b : int) {
    var br = qmacro_expr() { $i(runName).pc = ($e(cond) ? $v(a) : $v(b)) }
    FlowCfgAdd(cfg, id, br)
    var go = qmacro_expr() { flow_go = true }
    FlowCfgAdd(cfg, id, go)
}

//! Field name for a hoisted variable, unique within the flow; suffixes a shadowed name.
def private FlowHoist(var cfg : FlowCfg; var v : VariablePtr) : string {
    for (existing, i in cfg.vars, count()) {
        if (existing == v) {
            return cfg.names[i]
        }
    }
    let base = string(v.name)
    var name = base
    var suffix = 2
    var clash = true
    while (clash) {
        clash = false
        for (other in cfg.names) {
            if (other == name) {
                clash = true
                break
            }
        }
        if (clash) {
            name = "{base}_{suffix}"
            suffix += 1
        }
    }
    cfg.vars |> push(v)
    cfg.names |> push(name)
    return name
}

def private FlowAddEvent(var types : array<TypeDeclPtr>; var t : TypeDeclPtr) {
    let key = describe(t)
    for (existing in types) {
        if (describe(existing) == key) {
            return
        }
    }
    types |> push(t)
}

//! Closes the run of plain statements collected so far (in reverse source order) into a block
//! that falls through to `cont`.
def private FlowFlush(var cfg : FlowCfg; var pending : array<ExpressionPtr>; cont : int;
                      runName : string; at : LineInfo) : int {
    if (empty(pending)) {
        return cont
    }
    let id = FlowCfgNew(cfg, at)
    var i = length(pending) - 1
    while (i >= 0) {
        let s = pending[i]
        var moved = clone_expression(s)
        FlowCfgAdd(cfg, id, moved)
        i -= 1
    }
    pending |> clear
    FlowCfgJump(cfg, id, runName, cont)
    return id
}

//! Hoists every local of the region the lowering will explode into state fields. Runs before
//! the rewrite, because a variable is identified by its `VariablePtr`, and a `for` loop keeps
//! its own iterator and locals.
def private FlowCollect(var cfg : FlowCfg; item : ExpressionPtr) {
    if (item == null) {
        return
    }
    if (item is ExprBlock) {
        if (!empty((item as ExprBlock).arguments)) {
            return
        }
        for (s in (item as ExprBlock).list) {
            FlowCollect(cfg, s)
        }
        return
    }
    if (item is ExprLet) {
        for (v in (item as ExprLet).variables) {
            FlowHoist(cfg, v)
        }
        return
    }
    if (item is ExprIfThenElse) {
        FlowCollect(cfg, (item as ExprIfThenElse).if_true)
        FlowCollect(cfg, (item as ExprIfThenElse).if_false)
        return
    }
    if (item is ExprWhile) {
        FlowCollect(cfg, (item as ExprWhile).body)
        return
    }
}

def private FlowLowerWait(var cfg : FlowCfg; item : ExpressionPtr; next : int; runName : string;
                          at : LineInfo) : int {
    let id = FlowCfgNew(cfg, at)
    let call = item as ExprCall
    if (length(call.arguments) != 1) {
        cfg.err = "wait expects a number or Event(type<T>)"
        return -1
    }
    let what = call.arguments[0]
    if (what._type.baseType == Type.tFloat) {
        var setTime = qmacro_expr() { $i(runName).remaining = $e(what) }
        FlowCfgAdd(cfg, id, setTime)
    } else {
        var evType = FlowEventType(what)
        if (evType == null) {
            cfg.err = "wait expects a number or Event(type<T>)"
            return -1
        }
        var setAwait = qmacro_expr() { $i(runName).awaiting = Ecs::ecs_hash(type<$t(evType)>) }
        FlowCfgAdd(cfg, id, setAwait)
        var clearWoken = qmacro_expr() { $i(runName).woken = false }
        FlowCfgAdd(cfg, id, clearWoken)
        var clearTime = qmacro_expr() { $i(runName).remaining = 0.0f }
        FlowCfgAdd(cfg, id, clearTime)
        FlowAddEvent(cfg.events, evType)
    }
    FlowCfgStop(cfg, id, runName, next)
    cfg.waits += 1
    return id
}

def private FlowLowerIf(var cfg : FlowCfg; item : ExpressionPtr; cont : int;
                        breakTo : int; continueTo : int; runName : string; at : LineInfo) : int {
    let s = item as ExprIfThenElse
    let thenEntry = FlowLowerList(cfg, s.if_true, cont, breakTo, continueTo, runName, at)
    var elseEntry = cont
    if (s.if_false != null) {
        elseEntry = FlowLowerList(cfg, s.if_false, cont, breakTo, continueTo, runName, at)
    }
    let id = FlowCfgNew(cfg, at)
    FlowCfgBranch(cfg, id, runName, s.cond, thenEntry, elseEntry)
    return id
}

def private FlowLowerWhile(var cfg : FlowCfg; item : ExpressionPtr; cont : int;
                           breakTo : int; continueTo : int; runName : string; at : LineInfo) : int {
    let s = item as ExprWhile
    // The condition block is the loop head: the body jumps back to it, `continue` jumps to it,
    // and `break` jumps past it.
    let condId = FlowCfgNew(cfg, at)
    let bodyEntry = FlowLowerList(cfg, s.body, condId, cont, condId, runName, at)
    FlowCfgBranch(cfg, condId, runName, s.cond, bodyEntry, cont)
    return condId
}

//! Lowers one statement list into blocks; returns the entry block. `break`/`continue` resolve
//! against the enclosing lowered loop, `-1` when there is none.
def private FlowLowerList(var cfg : FlowCfg; item : ExpressionPtr; cont : int;
                          breakTo : int; continueTo : int; runName : string; at : LineInfo) : int {
    var items : array<ExpressionPtr>
    if (item is ExprBlock) {
        for (elem in (item as ExprBlock).list) {
            items |> push(elem)
        }
    } elif (item != null) {
        items |> push(clone_expression(item))
    }
    var next = cont
    var pending : array<ExpressionPtr>
    var i = length(items) - 1
    while (i >= 0) {
        let s = items[i]
        if (s is ExprCall && string((s as ExprCall).name) == "wait") {
            next = FlowFlush(cfg, pending, next, runName, at)
            next = FlowLowerWait(cfg, s, next, runName, at)
            if (!empty(cfg.err)) {
                return -1
            }
        } elif (s is ExprIfThenElse) {
            next = FlowFlush(cfg, pending, next, runName, at)
            next = FlowLowerIf(cfg, s, next, breakTo, continueTo, runName, at)
        } elif (s is ExprWhile) {
            next = FlowFlush(cfg, pending, next, runName, at)
            next = FlowLowerWhile(cfg, s, next, breakTo, continueTo, runName, at)
        } elif (s is ExprReturn) {
            next = FlowFlush(cfg, pending, next, runName, at)
            let id = FlowCfgNew(cfg, at)
            FlowCfgStop(cfg, id, runName, -1)
            cfg.returns += 1
            next = id
        } elif (s is ExprBreak || s is ExprContinue) {
            next = FlowFlush(cfg, pending, next, runName, at)
            if (breakTo < 0) {
                cfg.err = "'break'/'continue' outside a loop"
                return -1
            }
            let id = FlowCfgNew(cfg, at)
            FlowCfgJump(cfg, id, runName, s is ExprBreak ? breakTo : continueTo)
            next = id
        } elif (s is ExprBlock && empty((s as ExprBlock).arguments)) {
            next = FlowFlush(cfg, pending, next, runName, at)
            next = FlowLowerList(cfg, s, next, breakTo, continueTo, runName, at)
        } elif (s is ExprLet) {
            // The declaration itself disappears: the variable is a state field, and the
            // initializer runs where the declaration stood.
            for (v in (s as ExprLet).variables) {
                let field = FlowHoist(cfg, v)
                if (v.init != null) {
                    pending |> push <| qmacro_expr() { $i(runName).$f(field) = $e(v.init) }
                }
            }
        } else {
            pending |> push(clone_expression(s))
        }
        i -= 1
    }
    return FlowFlush(cfg, pending, next, runName, at)
}

//! One `[flow]` method. Returns false and fills `errors` on a bad shape.
def private PatchFlow(var func : FunctionPtr; var errors : das_string) : bool {
    let fname = string(func.name)
    var parts <- split(fname, "`")
    if (length(parts) != 2) {
        errors := "flow: '[flow] {fname}' must be a method of a [Script]"
        return false
    }
    let scriptName = parts[0]
    let methodName = parts[1]
    let fullName = "{scriptName}.{methodName}"
    let suffix = "{scriptName}_{methodName}"
    let stateName = "{scriptName}{methodName}State"
    let runName = "run"
    let selfName = "flow_self"

    if (func.result.baseType != Type.tVoid) {
        errors := "flow: '[flow] {fullName}' must not return a value"
        return false
    }
    if (func.body == null || !(func.body is ExprBlock)) {
        errors := "flow: '[flow] {fullName}' needs a body with statements"
        return false
    }
    if (empty(func.arguments)) {
        errors := "flow: '[flow] {fullName}' must be a method"
        return false
    }
    if (compiling_program() |> find_unique_structure("{scriptName}__marker") == null) {
        errors := "flow: '[flow] {fullName}' must be a method of a [Script]"
        return false
    }
    var scriptSt <- compiling_program() |> find_unique_structure(scriptName)
    if (scriptSt == null) {
        errors := "flow: '[flow] {fullName}' can not resolve the script type '{scriptName}'"
        return false
    }
    if (compiling_program() |> find_unique_structure(stateName) != null) {
        errors := "flow: '[flow] {fullName}' collides with the existing type '{stateName}'"
        return false
    }
    var selfArg = func.arguments[0]
    let selfArgName = string(selfArg.name)

    // A method body arrives wrapped in `with (self)`; the statements inside are the real body.
    var body = func.body as ExprBlock
    if (length(body.list) == 1 && body.list[0] is ExprWith) {
        let wrapper = body.list[0] as ExprWith
        if (wrapper.body is ExprBlock) {
            body = wrapper.body as ExprBlock
        }
    }

    // Everything the lowering does not reach (a `for` keeps its native iterator, a lambda its
    // own frame) still has to be accounted for.
    var scan = new FlowScan()
    make_visitor(*scan) $(adapter) {
        visit(func.body, adapter)
    }
    let scannedWaits = scan.waits
    let scannedReturns = scan.returns
    unsafe {
        delete scan
    }

    var cfg <- FlowCfg()
    let at = func.at

    // Parameters after `self` are state: the flow outlives the call that started it.
    var paramAssigns : array<ExpressionPtr>
    for (a, i in func.arguments, count()) {
        if (i == 0) {
            continue
        }
        let aname = string(a.name)
        if (FlowNeedsGc(a._type)) {
            errors := "flow: '[flow] {fullName}' state '{aname}' owns GC memory; flow state lives in archetype bytes, keep it POD"
            return false
        }
        let field = FlowHoist(cfg, a)
        paramAssigns |> push <| qmacro_expr() { $i(runName).$f(field) = $i(aname) }
    }

    // Hoist first: a variable is identified by its `VariablePtr`, so the map must exist before
    // the rewrite, and the rewrite must happen before the lowering clones any statement.
    FlowCollect(cfg, body)
    var visitor = new FlowHoistVisitor(vars := cfg.vars, names := cfg.names, selfVar := selfArg,
        runName := runName, selfName := selfName)
    make_visitor(*visitor) $(adapter) {
        visit(func.body, adapter)
    }
    unsafe {
        delete visitor
    }

    let endId = FlowCfgNew(cfg, at)
    FlowCfgStop(cfg, endId, runName, -1)
    let entryId = FlowLowerList(cfg, body, endId, -1, -1, runName, at)
    if (!empty(cfg.err)) {
        errors := "flow: '[flow] {fullName}' {cfg.err}"
        return false
    }
    if (cfg.waits != scannedWaits) {
        errors := "flow: '[flow] {fullName}' has a wait inside a for loop or a lambda; a native iterator can not cross a suspend, use while"
        return false
    }
    if (cfg.returns != scannedReturns) {
        errors := "flow: '[flow] {fullName}' has a return inside a for loop or a lambda"
        return false
    }

    // The component: block index, what is awaited, then one field per parameter and local.
    var stateSt <- new Structure(name := stateName, at = func.at)
    stateSt.flags.generated = true
    stateSt |> add_structure_field("pc", qmacro_type(type<int>), qmacro(-1))
    stateSt |> add_structure_field("remaining", qmacro_type(type<float>), qmacro(0.0f))
    stateSt |> add_structure_field("awaiting", qmacro_type(type<uint64>), qmacro(0ul))
    stateSt |> add_structure_field("woken", qmacro_type(type<bool>), qmacro(false))
    for (v, i in cfg.vars, count()) {
        var fieldType = clone_type(v._type)
        fieldType.flags.constant = false
        fieldType.flags.ref = false
        if (FlowNeedsGc(fieldType)) {
            errors := "flow: '[flow] {fullName}' state '{cfg.names[i]}' owns GC memory; flow state lives in archetype bytes, keep it POD"
            return false
        }
        stateSt |> add_structure_field(cfg.names[i], fieldType, default<ExpressionPtr>)
    }

    // A block runs only when pc is its id; jumps set pc and keep the machine going, a wait
    // parks it. Dispatch is one chain, and the chain is O(blocks) - flows are small.
    var chain : ExpressionPtr = cfg.blocks[length(cfg.blocks) - 1]
    var k = length(cfg.blocks) - 2
    while (k >= 0) {
        var cond = qmacro($i(runName).pc == $v(k))
        cond.at := func.at
        var node <- new ExprIfThenElse(at = func.at, cond = cond,
            if_true = cfg.blocks[k], if_false = chain)
        chain = node
        k -= 1
    }

    let stepName = "__flow_step_{suffix}"
    let tickName = "__flow_tick_{suffix}"
    let regName = "__flow_reg_{suffix}"

    // One query collects the flows whose wait is over, then the blocks run outside it: a body
    // may spawn, destroy or write components, and nothing of that belongs in a row loop.
    var tickFn <- qmacro_function(tickName) $(dt : float) : void {
        var flow_ready : array<Ecs::Entity>
        query() $(flow_owner : Ecs::Entity; var $i(runName) : $t(stateSt)) {
            if ($i(runName).pc < 0) {
                return
            }
            if ($i(runName).awaiting != 0ul) {
                if (!$i(runName).woken) {
                    return
                }
                $i(runName).woken = false
                $i(runName).awaiting = 0ul
            } else {
                if ($i(runName).remaining > 0.0f) {
                    $i(runName).remaining -= dt
                    if ($i(runName).remaining > 0.0f) {
                        return
                    }
                }
            }
            flow_ready |> push(flow_owner)
        }
        for (flow_e in flow_ready) {
            $c(stepName)(flow_e)
        }
    }

    var stepFn <- qmacro_function(stepName) $(flow_owner : Ecs::Entity) : void {
        var $i(selfName) : $t(scriptSt) = default<$t(scriptSt)>
        $i(selfName).entity = Ecs::MakeRef(flow_owner, type<$t(scriptSt)>)
        var $i(runName) : $t(stateSt) = default<$t(stateSt)>
        if (!Ecs::EcsTryGet(flow_owner, type<$t(stateSt)>, $i(runName))) {
            return
        }
        var flow_go = true
        while (flow_go) {
            flow_go = false
            $e(chain)
        }
        if (Ecs::EcsIsAlive(flow_owner)) {
            Ecs::EcsSet(flow_owner, $i(runName))
        }
    }

    var regFn <- qmacro_function(regName) $() : void {
        Schedule::RegisterTweener(@(dt : float) {
            $c(tickName)(dt)
        })
    }

    var startBody <- qmacro_block() {
        var $i(runName) : $t(stateSt) = default<$t(stateSt)>
        $i(runName).pc = $v(entryId)
        $i(runName).remaining = 0.0f
        $b(paramAssigns)
        Ecs::EcsSet($i(selfArgName).entity.eid, $i(runName))
    }

    var mod = func._module
    if (!add_structure(mod, stateSt)) {
        errors := "flow: can't add the generated state type '{stateName}'"
        return false
    }
    // The wake-up is a handler of the flow's own script: `DispatchEvent` already walks the
    // entity's scripts, so nothing global and nothing extra on the entity is involved.
    for (evType, i in cfg.events, count()) {
        let onName = "__flow_on_{suffix}_{i}"
        var onFn <- qmacro_function(onName) $() : void {
            Ecs::RegisterHandler(Ecs::ecs_hash(type<$t(evType)>),
                Ecs::ecs_hash(type<$t(scriptSt)>), @(eid : Ecs::Entity; _evp : void?) {
                var $i(runName) : $t(stateSt) = default<$t(stateSt)>
                if (!Ecs::EcsTryGet(eid, type<$t(stateSt)>, $i(runName))) {
                    return
                }
                if ($i(runName).awaiting != Ecs::ecs_hash(type<$t(evType)>)) {
                    return
                }
                $i(runName).woken = true
                Ecs::EcsSet(eid, $i(runName))
            })
        }
        onFn.flags.generated = true
        onFn.flags.init = true
        onFn.body |> force_at(func.at)
        if (!add_function(mod, onFn)) {
            errors := "flow: can't add the generated handler '{onName}'"
            return false
        }
    }
    var fns : array<FunctionPtr>
    fns |> push(stepFn)
    fns |> push(tickFn)
    fns |> push(regFn)
    for (fn in fns) {
        fn.flags.generated = true
        fn.body |> force_at(func.at)
    }
    regFn.flags.init = true
    if (!add_function(mod, stepFn)) {
        errors := "flow: can't add the generated step '{stepName}'"
        return false
    }
    if (!add_function(mod, tickFn)) {
        errors := "flow: can't add the generated tick '{tickName}'"
        return false
    }
    if (!add_function(mod, regFn)) {
        errors := "flow: can't add the generated registration '{regName}'"
        return false
    }
    startBody |> force_at(func.at)
    func.body = startBody
    return true
}

//! Turns a script method into a flow: `wait` splits it, the rest runs unchanged. Call the
//! method to start the flow on its own entity.
[function_macro(name="flow")]
class FlowMacro : AstFunctionAnnotation {
    def override patch(var func : FunctionPtr; var group : ModuleGroup; var args : AnnotationArgumentList;
                       var progArgs : AnnotationArgumentList; var errors : das_string;
                       var astChanged : bool&) : bool {
        if (is_in_lint_check()) {
            return true
        }
        // `patch` runs once more for every inference pass; the flow is rewritten once.
        if (find_arg(args, "patched") is tBool) {
            return true
        }
        if (!PatchFlow(func, errors)) {
            return false
        }
        args |> add_annotation_argument("patched", true)
        astChanged = true
        return true
    }
}
