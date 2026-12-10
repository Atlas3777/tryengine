options gen2
options relaxed_assign = false

module Schedule shared public

//! Fixed-step timers and value tweens.
//!
//! `Tick(dt)` is the one place that advances both, and the fixed loop calls it once per tick.
//!
//! A timer is an entity with a POD `Timer` and a `(TimerOf, owner)` pair, so `Destroy(owner)`
//! cascades and the world snapshot carries it. When it elapses it enqueues the event type it
//! was started with; the owner's script handles that event with `[on(Event)]`. The hash is
//! compile-time, so the reaction survives a hot reload where a captured lambda would not.
//!
//! A tween is an entity with a typed value component and a `(TweenOf, owner)` pair, so an
//! owner has any number of them and `id` tells them apart. A registered ticker walks the
//! column: one contiguous pass for any number of instances, no per-tick event.

require math
require daslib/ast_boost
require daslib/macro_boost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

// ---------------------------------------------------------------- timers

//! One-shot (`repeat = false`) or repeating timer. The owner is the pair target.
[Component(transient)]
struct Timer {
    remaining : float
    interval  : float
    event     : uint64
    repeat    : bool
}

//! Owner of a timer. Destroying the owner destroys the timer with it.
[Relationship(on_delete_target = "delete")]
struct TimerOf {}

def private StartTimer(owner : Entity; seconds : float; event : uint64; repeat : bool) : EntityId {
    let eid = Spawn()
    EcsSet(eid, Timer(remaining = seconds, interval = seconds, event = event, repeat = repeat))
    AddPair(eid, TimerOf(), owner)
    return eid
}

def private TimersOf(owner : Entity; event : uint64; anyEvent : bool) : array<Entity> {
    var found : array<Entity>
    Ecs::ForEachPairTo(owner) $(src, rel) {
        if (rel != Ecs::ecs_hash(type<TimerOf>)) {
            return
        }
        var t : Timer
        if (!EcsTryGet(src, type<Timer>, t)) {
            return
        }
        if (anyEvent || t.event == event) {
            found |> push(src)
        }
    }
    return <- found
}

//! Fires the event type `t` on `owner` after `seconds`; replaces a timer of the same type.
def public After(owner : Entity; seconds : float; t : type<auto(TT)>) : EntityId {
    Cancel(owner, type<TT>)
    return StartTimer(owner, seconds, Ecs::ecs_hash(type<TT>), false)
}

//! Fires the event type `t` on `owner` every `seconds`; replaces a timer of the same type.
def public Every(owner : Entity; seconds : float; t : type<auto(TT)>) : EntityId {
    Cancel(owner, type<TT>)
    return StartTimer(owner, seconds, Ecs::ecs_hash(type<TT>), true)
}

//! Cancels the timer that fires event type `t` on `owner`.
def public Cancel(owner : Entity; t : type<auto(TT)>) {
    let timers <- TimersOf(owner, Ecs::ecs_hash(type<TT>), false)
    for (eid in timers) {
        Ecs::Destroy(eid)
    }
}

//! Cancels every timer on `owner`.
def public CancelAll(owner : Entity) {
    let timers <- TimersOf(owner, 0ul, true)
    for (eid in timers) {
        Ecs::Destroy(eid)
    }
    var tweens : array<Entity>
    Ecs::ForEachPairTo(owner) $(src, rel) {
        if (rel == Ecs::ecs_hash(type<TweenOf>)) {
            tweens |> push(src)
        }
    }
    for (eid in tweens) {
        Ecs::Destroy(eid)
    }
}

def private TickTimers(dt : float) {
    if (dt <= 0.0f) {
        return
    }
    query() $(eid : EntityId; var t : Timer; of : Pair(type<TimerOf>)) {
        if (!Ecs::IsAlive(of.target)) {
            Ecs::Destroy(eid)
        } else {
            t.remaining -= dt
            var fired = 0
            while (t.remaining <= 0.0f && fired < 8) {
                unsafe {
                    Ecs::EnqueueEvent(t.event, of.target, null, 0)
                }
                fired += 1
                if (!t.repeat) {
                    Ecs::Destroy(eid)
                    break
                }
                t.remaining += t.interval
                if (t.interval <= 0.0f) {
                    break
                }
            }
        }
    }
}

// ---------------------------------------------------------------- curves and tickers

let public kTweenLinear : int = 0
let public kTweenEaseIn : int = 1
let public kTweenEaseOut : int = 2
let public kTweenEaseInOut : int = 3
let public kTweenSmoothstep : int = 4

def public Ease(curve : int; t : float) : float {
    if (curve == kTweenEaseIn) {
        return t * t
    }
    if (curve == kTweenEaseOut) {
        let u = 1.0f - t
        return 1.0f - u * u
    }
    if (curve == kTweenEaseInOut) {
        if (t < 0.5f) {
            return 2.0f * t * t
        }
        let u = 1.0f - t
        return 1.0f - 2.0f * u * u
    }
    if (curve == kTweenSmoothstep) {
        return t * t * (3.0f - 2.0f * t)
    }
    return t
}

def public Raw(tw : float; duration : float) : float {
    var raw = 1.0f
    if (duration > 0.0f) {
        raw = tw / duration
    }
    return clamp(raw, 0.0f, 1.0f)
}

def public Lerp(a : float; b : float; t : float) : float {
    return a + (b - a) * t
}

def public Lerp(a : float2; b : float2; t : float) : float2 {
    return a + (b - a) * t
}

def public Lerp(a : float3; b : float3; t : float) : float3 {
    return a + (b - a) * t
}

var private g_tweeners : array<lambda<(dt : float) : void>>

//! Called from the generated [init] of a [Tweened] type.
def public RegisterTweener(fn : lambda<(dt : float) : void>) {
    g_tweeners |> push(fn)
}

//! Advances every timer and every registered tween. Call it once per fixed tick, before the
//! systems that consume the result.
def public Tick(dt : float) {
    if (dt <= 0.0f) {
        return
    }
    TickTimers(dt)
    for (f in g_tweeners) {
        f |> invoke(dt)
    }
}

// ---------------------------------------------------------------- tween entities

//! One running tween. Lives on the tween entity, next to the typed value component, so an
//! owner can have any number of tweens: `id` tells them apart.
[Component(transient)]
struct TweenInfo {
    id   : int
    done : bool
}

//! Owner of a tween. Destroying the owner destroys the tween with it.
[Relationship(on_delete_target = "delete")]
struct TweenOf {}

//! Tween entity with this id on `owner`, or ECS_NULL_ENTITY.
def public FindTween(owner : Entity; id : int) : EntityId {
    var found = ECS_NULL_ENTITY
    Ecs::ForEachPairTo(owner) $(src, rel) {
        if (rel != Ecs::ecs_hash(type<TweenOf>)) {
            return
        }
        var info : TweenInfo
        if (!EcsTryGet(src, type<TweenInfo>, info)) {
            return
        }
        if (info.id == id) {
            found = src
        }
    }
    return found
}

//! Reuses the tween entity of `owner`/`id` or spawns one. Reuse is the pool: a prop that
//! tweens every second keeps the same entity and archetype row.
def public EnsureTween(owner : Entity; id : int) : EntityId {
    let found = FindTween(owner, id)
    if (found != ECS_NULL_ENTITY && Ecs::IsAlive(found)) {
        EcsSet(found, TweenInfo(id = id, done = false))
        return found
    }
    let eid = Spawn()
    EcsSet(eid, TweenInfo(id = id))
    AddPair(eid, TweenOf(), owner)
    return eid
}

//! Cancels the tween with this id on `owner`.
def public Cancel(owner : Entity; id : int) {
    var found : array<Entity>
    Ecs::ForEachPairTo(owner) $(src, rel) {
        if (rel != Ecs::ecs_hash(type<TweenOf>)) {
            return
        }
        var info : TweenInfo
        if (!EcsTryGet(src, type<TweenInfo>, info)) {
            return
        }
        if (info.id == id) {
            found |> push(src)
        }
    }
    for (eid in found) {
        Ecs::Destroy(eid)
    }
}

// ---------------------------------------------------------------- generic tween

//! Turns a one-field struct into a tween component: `value` is the current value, and the
//! macro adds `from`, `to`, `duration`, `elapsed`, `curve`, a ticker that writes `value`, and
//! `Start<Name>(owner, from, to, seconds)`. `Lerp(a, b, t)` must exist for the value type; the
//! generated call is the compile-time check.
//!
//!     [Tweened, Component(transient)]
//!     struct TweenFloat {
//!         value : float = 0.0f
//!     }
//!
//! A tween is a value holder: the consumer reads `value`. The ticker runs itself from
//! `Schedule::Tick`; the caller only starts it.
[structure_macro(name="Tweened")]
class TweenedMacro : AstStructureAnnotation {
    def override apply(var st : StructurePtr; var group : ModuleGroup; var args : AnnotationArgumentList; var errors : das_string) : bool {
        if (length(st.fields) != 1) {
            errors := "schedule: [Tweened] '{st.name}' needs exactly one value field"
            return false
        }
        let valueName = string(st.fields[0].name)
        let valueType = clone_type(st.fields[0]._type)
        let compName = string(st.name)

        st |> add_structure_field("from", clone_type(valueType), qmacro(default<$t(valueType)>))
        st |> add_structure_field("to", clone_type(valueType), qmacro(default<$t(valueType)>))
        st |> add_structure_field("duration", qmacro_type(type<float>), qmacro(0.0f))
        st |> add_structure_field("elapsed", qmacro_type(type<float>), qmacro(0.0f))
        st |> add_structure_field("curve", qmacro_type(type<int>), qmacro(0))

        let tickName = "__tween_{compName}"
        var fn = qmacro_function(tickName) $(dt : float) : void {
            query() $(eid : Ecs::EntityId; var tw : $t(st); var info : Schedule::TweenInfo;
                      of : Pair(type<Schedule::TweenOf>)) {
                if (!Ecs::IsAlive(of.target)) {
                    Ecs::Destroy(eid)
                } else {
                    if (!info.done) {
                        tw.elapsed += dt
                        let raw = Schedule::Raw(tw.elapsed, tw.duration)
                        tw.$f(valueName) = Lerp(tw.from, tw.to, Schedule::Ease(tw.curve, raw))
                        if (raw >= 1.0f) {
                            info.done = true
                        }
                    }
                }
            }
        }
        fn.flags.generated = true
        fn.body |> force_at(st.at)
        if (!add_function(st._module, fn)) {
            errors := "schedule: can't add generated tween function '{tickName}'"
            return false
        }

        let startName = "Start{compName}"
        var start = qmacro_function(startName) $(owner : Ecs::EntityId; from : $t(valueType); to : $t(valueType);
                                                 seconds : float; curve : int = 0; id : int = 0) : void {
            var tw : $t(st) = default<$t(st)>
            tw.$f(valueName) = from
            tw.from = from
            tw.to = to
            tw.duration = seconds
            tw.elapsed = 0.0f
            tw.curve = curve
            let eid = Schedule::EnsureTween(owner, id)
            EcsSet(eid, tw)
        }
        start.flags.generated = true
        start.body |> force_at(st.at)
        if (!add_function(st._module, start)) {
            errors := "schedule: can't add generated tween starter '{startName}'"
            return false
        }

        var reg = qmacro_function("__tween_reg_{compName}") $() : void {
            Schedule::RegisterTweener(@(dt : float) {
                $c(tickName)(dt)
            })
        }
        reg.flags.generated = true
        reg.flags.init = true
        reg.body |> force_at(st.at)
        if (!add_function(st._module, reg)) {
            errors := "schedule: can't add generated tween registration"
            return false
        }
        return true
    }
}
