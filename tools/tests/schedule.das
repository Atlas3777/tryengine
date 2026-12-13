options gen2
options relaxed_assign = false

//! Schedule: one fixed tick advances every timer and every registered tween. A timer fires a
//! typed event on its owner; a `[Tweened]` value is a component whose ticker writes `value`.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Schedule
require tryengine/ecs/Tweens

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

[Event]
struct OneShot {}

[Event]
struct Repeat {}

[Event]
struct Other {}

[Script]
struct Alarm {
    ones : int = 0
    repeats : int = 0
    others : int = 0

    [on(OneShot)]
    def OnOne(ev : OneShot) {
        entity.ones := entity.ones + 1
    }

    [on(Repeat)]
    def OnRepeat(ev : Repeat) {
        entity.repeats := entity.repeats + 1
    }

    [on(Other)]
    def OnOther(ev : Other) {
        entity.others := entity.others + 1
    }
}

// One fixed tick, then the publish step the player loop also does after physics: a timer
// enqueues its event, `DispatchScripts` delivers it.
def private TickAndDispatch(dt : float) {
    Schedule::Tick(dt)
    Ecs::DispatchScripts()
}

[export]
def main() : int {
    Ecs::ecs_reset()
    let owner = Spawn()
    Attach(owner, type<Alarm>)
    var alarm = MakeRef(owner, type<Alarm>)

    // A typed one-shot fires its event at the deadline and leaves nothing behind.
    let oneShot = Schedule::After(owner, 0.5f, type<OneShot>)
    TickAndDispatch(0.25f)
    Check(alarm.ones == 0, "a one-shot does not fire before its deadline")
    TickAndDispatch(0.25f)
    Check(alarm.ones == 1, "a one-shot fires its event at the deadline")
    Check(!Ecs::IsAlive(oneShot), "a one-shot timer entity is destroyed when it fires")

    // A repeating timer fires at every interval until cancelled.
    let repeater = Schedule::Every(owner, 0.5f, type<Repeat>)
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    Check(alarm.repeats == 2, "a repeating timer fires every interval")
    Schedule::Cancel(owner, type<Repeat>)
    Check(!Ecs::IsAlive(repeater), "cancel destroys the timer entity")
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    Check(alarm.repeats == 2, "a cancelled timer stays silent")

    // Different event types are independent timers on one entity.
    Schedule::After(owner, 0.5f, type<OneShot>)
    Schedule::After(owner, 0.5f, type<Other>)
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    Check(alarm.ones == 2 && alarm.others == 1, "one entity runs several typed timers")

    // CancelAll stops both kinds of timer.
    Schedule::Every(owner, 0.5f, type<Repeat>)
    Schedule::After(owner, 0.5f, type<Other>)
    Schedule::CancelAll(owner)
    TickAndDispatch(0.25f)
    TickAndDispatch(0.25f)
    Check(alarm.repeats == 2 && alarm.others == 1, "CancelAll stops every timer")

    // Value tweens: float, int and float3 share one API and run themselves.
    Tween(owner, 0.0f, 90.0f, 1.0f, Schedule::kTweenLinear, 0)
    Tween(owner, float2(0.0f, 0.0f), float2(10.0f, 20.0f), 1.0f, Schedule::kTweenLinear, 1)
    Tween(owner, float3(0.0f, 0.0f, 0.0f), float3(10.0f, 0.0f, 0.0f), 1.0f, Schedule::kTweenLinear, 2)
    TickAndDispatch(0.5f)
    let tf = Schedule::FindTween(owner, 0)
    let ti = Schedule::FindTween(owner, 1)
    let tv = Schedule::FindTween(owner, 2)
    var f : TweenFloat = TweenFloat()
    var i : TweenFloat2 = TweenFloat2()
    var v : TweenFloat3 = TweenFloat3()
    EcsTryGet(tf, type<TweenFloat>, f)
    EcsTryGet(ti, type<TweenFloat2>, i)
    EcsTryGet(tv, type<TweenFloat3>, v)
    Check(f.value > 44.9f && f.value < 45.1f, "a float tween reaches its midpoint")
    Check(i.value.x > 4.9f && i.value.x < 5.1f && i.value.y > 9.9f && i.value.y < 10.1f, "a float2 tween reaches its midpoint")
    Check(v.value.x > 4.9f && v.value.x < 5.1f, "a float3 tween reaches its midpoint")

    TickAndDispatch(0.5f)
    EcsTryGet(tf, type<TweenFloat>, f)
    EcsTryGet(ti, type<TweenFloat2>, i)
    EcsTryGet(tv, type<TweenFloat3>, v)
    Check(f.value > 89.9f && f.value < 90.1f, "a float tween reaches its end")
    Check(i.value.x > 9.9f && i.value.x < 10.1f && i.value.y > 19.9f && i.value.y < 20.1f, "a float2 tween reaches its end")
    Check(v.value.x > 9.9f && v.value.x < 10.1f, "a float3 tween reaches its end")
    var info : Schedule::TweenInfo
    EcsTryGet(tf, type<Schedule::TweenInfo>, info)
    Check(info.done, "a finished tween stays marked done for its consumer")

    // One tween cancels by id without touching the others.
    Schedule::Cancel(owner, 1)
    Check(!Ecs::IsAlive(ti), "cancel by id destroys only that tween")
    Check(Ecs::IsAlive(tv), "cancel by id leaves the other ids alone")

    // Destroying the owner cascades to its timers.
    let timerEid = Schedule::Every(owner, 0.5f, type<Repeat>)
    Ecs::Destroy(owner)
    Check(!Ecs::IsAlive(timerEid), "destroying the owner destroys its timer")

    if (g_failures == 0) {
        print("schedule: all checks passed\n")
        return 0
    }
    print("schedule: {g_failures} failure(s)\n")
    return 1
}
