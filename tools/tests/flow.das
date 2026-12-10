options gen2
options relaxed_assign = false

//! Flow: `[flow]` splits a straight-line script method at every `wait` into segments kept in
//! the ECS, so a sequence can be read as ordinary code and still survive a world snapshot.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Schedule
require tryengine/ecs/Tweens
require tryengine/ecs/Flow

let private kTick = 1.0f / 60.0f

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

def private Near(a : float; b : float) : bool {
    let d = a - b
    return d > -0.001f && d < 0.001f
}

[Event]
struct DoorOpened {}

[Event]
struct DoorSlammed {}

[Script]
struct Actor {
    seg : int = 0
    total : float = 0.0f
    offset : float3 = float3(0.0f, 0.0f, 0.0f)

    //! Two waits of different length, with a local on each side of the first one.
    [flow]
    def Sequence(scale : float) {
        let a = scale * 0.5f
        entity.seg := 1
        entity.total := a
        wait(a * 2.0f)
        entity.seg := 2
        let b = a * 2.0f
        wait(b)
        entity.seg := 3
        entity.total := b + a
    }

    //! A POD struct local crosses a wait like any other value.
    [flow]
    def Drift() {
        let start = float3(1.0f, 2.0f, 3.0f)
        entity.offset := start
        wait(0.5f)
        let moved = start + float3(1.0f, 1.0f, 1.0f)
        entity.offset := moved
    }

    //! A wait can be the duration of a tween, which is just a number.
    [flow]
    def Animated() {
        wait(Tween(entity.eid, 0.0f, 1.0f, 0.5f))
        entity.seg := 30
    }

    //! No wait: the whole body is one segment.
    [flow]
    def Short() {
        entity.seg := 100
    }

    //! Starting it twice must rewind, not resume.
    [flow]
    def Restart() {
        entity.seg := 7
        wait(1.0f)
        entity.seg := 8
    }

    //! Two waits on the same event, which must resume at two different segments.
    [flow]
    def AwaitDoor() {
        entity.seg := 11
        wait(Event(type<DoorOpened>))
        entity.seg := 12
        wait(Event(type<DoorOpened>))
        entity.seg := 13
    }

    //! A wait inside a loop body, with the loop head re-evaluated after every resume.
    [flow]
    def Counting(rounds : int) {
        entity.seg := 0
        while (entity.seg < rounds) {
            wait(0.5f)
            entity.seg := entity.seg + 1
        }
        entity.seg := 90
    }

    //! A wait inside a branch: the code after the branch runs in the same tick as the branch.
    [flow]
    def Branchy(flag : bool) {
        entity.seg := 40
        if (flag) {
            wait(0.5f)
            entity.seg := 41
            wait(0.5f)
        }
        entity.seg := 42
    }

    //! `return` ends the flow where it stands.
    [flow]
    def EarlyOut() {
        entity.seg := 51
        wait(0.5f)
        if (entity.seg == 51) {
            return
        }
        entity.seg := 52
    }

    //! `continue` jumps to the loop head, `break` past it.
    [flow]
    def Breaky() {
        entity.seg := 60
        var i = 0
        while (i < 5) {
            i = i + 1
            wait(0.1f)
            if (i == 2) {
                continue
            }
            if (i == 3) {
                break
            }
            entity.seg := 61
        }
        entity.seg := 70
    }

    //! A time wait and an event wait in one body.
    [flow]
    def Mixed() {
        wait(0.5f)
        entity.seg := 21
        wait(Event(type<DoorOpened>))
        entity.seg := 22
    }
}

//! The `[flow]` call needs a bound script handle, the same way any script method does.
def private Bind(eid : Entity) : Actor {
    var a : Actor = default<Actor>
    a.entity = MakeRef(eid, type<Actor>)
    return <- a
}

//! Advances fixed ticks until `seg` reaches `want`, and returns how many it took.
def private TicksToSeg(owner : Entity; want : int; cap : int) : int {
    var ticks = 0
    while (MakeRef(owner, type<Actor>).seg != want && ticks < cap) {
        Schedule::Tick(kTick)
        ticks += 1
    }
    return ticks
}

[export]
def main() : int {
    Ecs::ecs_reset()
    let owner = Spawn()
    Attach(owner, type<Actor>)
    var actor = Bind(owner)

    // The call starts the flow; the first segment runs on the next tick.
    actor.Sequence(1.0f)
    Check(MakeRef(owner, type<Actor>).seg == 0, "starting a flow does not run its first segment")
    Schedule::Tick(kTick)
    Check(MakeRef(owner, type<Actor>).seg == 1, "the first segment runs on the next tick")
    Check(Near(MakeRef(owner, type<Actor>).total, 0.5f), "the first segment ran with its parameter")

    // The first wait is one second.
    let toSecond = TicksToSeg(owner, 2, 200)
    Check(toSecond >= 59 && toSecond <= 61, "the second segment runs after its one-second wait ({toSecond} ticks)")
    Check(Near(MakeRef(owner, type<Actor>).total, 0.5f),
        "a local declared before a wait survives it")

    // The second wait is one second too, and the last segment adds both locals.
    let toThird = TicksToSeg(owner, 3, 200)
    Check(toThird >= 59 && toThird <= 61, "the third segment runs after its own wait ({toThird} ticks)")
    Check(Near(MakeRef(owner, type<Actor>).total, 1.5f),
        "a local from the first segment and one from the second are both live")
    Schedule::Tick(kTick)
    Schedule::Tick(1.0f)
    Check(MakeRef(owner, type<Actor>).seg == 3, "a finished flow stays finished")

    // A body without waits is a single segment.
    let other = Spawn()
    Attach(other, type<Actor>)
    var otherActor = Bind(other)
    otherActor.Short()
    Schedule::Tick(kTick)
    Check(MakeRef(other, type<Actor>).seg == 100, "a body without waits runs in one segment")

    // Starting again rewinds to the first segment instead of resuming.
    otherActor.Restart()
    Schedule::Tick(kTick)
    Check(MakeRef(other, type<Actor>).seg == 7, "restarting a flow reruns its first segment")
    otherActor.Restart()
    Schedule::Tick(kTick)
    Check(MakeRef(other, type<Actor>).seg == 7, "restarting a flow rewinds its wait")
    TicksToSeg(other, 8, 200)
    Check(MakeRef(other, type<Actor>).seg == 8, "a restarted flow reaches its second segment")

    // The state is an ordinary component, so a snapshot carries the segment and the wait.
    let saved = Spawn()
    Attach(saved, type<Actor>)
    var savedActor = Bind(saved)
    savedActor.Restart()
    Schedule::Tick(kTick)
    Check(MakeRef(saved, type<Actor>).seg == 7, "the flow sits in its first segment before the snapshot")
    var snap <- ecs_snapshot()
    TicksToSeg(saved, 8, 200)
    Check(MakeRef(saved, type<Actor>).seg == 8, "the flow runs to its second segment")
    ecs_restore(snap)
    Check(MakeRef(saved, type<Actor>).seg == 7, "ecs_restore rolls the flow back to its first segment")
    TicksToSeg(saved, 8, 200)
    Check(MakeRef(saved, type<Actor>).seg == 8, "the restored flow runs its wait again")

    // A struct local and a tween-based wait: two flows on one entity, each with its own state.
    let third = Spawn()
    Attach(third, type<Actor>)
    var thirdActor = Bind(third)
    thirdActor.Drift()
    thirdActor.Animated()
    Schedule::Tick(kTick)
    Check(Near(MakeRef(third, type<Actor>).offset.x, 1.0f), "a float3 local is set in the first segment")
    TicksToSeg(third, 30, 200)
    Check(MakeRef(third, type<Actor>).seg == 30, "a wait for a tween lasts the tween duration")
    Check(Near(MakeRef(third, type<Actor>).offset.x, 2.0f) && Near(MakeRef(third, type<Actor>).offset.y, 3.0f),
        "a struct local read after a wait keeps its value")

    // An event wait resumes only on the event it asked for, and only once per wait.
    let door = Spawn()
    Attach(door, type<Actor>)
    var doorActor = Bind(door)
    doorActor.AwaitDoor()
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 11, "an event wait runs its segment and suspends")
    Schedule::Tick(1.0f)
    Check(MakeRef(door, type<Actor>).seg == 11, "an event wait ignores time")
    emit(door, DoorSlammed())
    Ecs::ecs_barrier()
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 11, "another event does not wake the flow")
    emit(door, DoorOpened())
    Ecs::ecs_barrier()
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 12, "the awaited event wakes the flow")
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 12, "one event satisfies one wait")
    emit(door, DoorOpened())
    Ecs::ecs_barrier()
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 13, "the second wait on the same event resumes too")
    emit(door, DoorOpened())
    Ecs::ecs_barrier()
    Schedule::Tick(kTick)
    Check(MakeRef(door, type<Actor>).seg == 13, "a finished flow ignores events")

    // Time and event waits live in the same body and switch the ticker between them.
    let mixer = Spawn()
    Attach(mixer, type<Actor>)
    var mixerActor = Bind(mixer)
    mixerActor.Mixed()
    Schedule::Tick(kTick)
    for (i in range(60)) {
        Schedule::Tick(kTick)
    }
    Check(MakeRef(mixer, type<Actor>).seg == 21, "the time wait in a mixed flow is honoured")
    emit(mixer, DoorOpened())
    Ecs::ecs_barrier()
    Schedule::Tick(kTick)
    Check(MakeRef(mixer, type<Actor>).seg == 22, "the event wait in a mixed flow is honoured")

    // A wait inside a while: the body suspends and the loop head re-runs after every resume.
    let looper = Spawn()
    Attach(looper, type<Actor>)
    var looperActor = Bind(looper)
    looperActor.Counting(3)
    let toDone = TicksToSeg(looper, 90, 400)
    Check(toDone >= 88 && toDone <= 100, "a wait inside a while is honoured every round ({toDone} ticks)")

    // A wait inside an if: taken slows the flow down, skipped does not.
    let slow = Spawn()
    Attach(slow, type<Actor>)
    var slowActor = Bind(slow)
    slowActor.Branchy(true)
    Schedule::Tick(kTick)
    Check(MakeRef(slow, type<Actor>).seg == 40, "a branch without a wait runs in the first segment")
    TicksToSeg(slow, 41, 200)
    Check(MakeRef(slow, type<Actor>).seg == 41, "the branch resumes after its wait")
    TicksToSeg(slow, 42, 200)
    Check(MakeRef(slow, type<Actor>).seg == 42, "the code after the branch runs after the last wait")
    let fast = Spawn()
    Attach(fast, type<Actor>)
    var fastActor = Bind(fast)
    fastActor.Branchy(false)
    Schedule::Tick(kTick)
    Check(MakeRef(fast, type<Actor>).seg == 42, "a skipped branch reaches the same code in one tick")

    // A return stops the flow where it stands.
    let early = Spawn()
    Attach(early, type<Actor>)
    var earlyActor = Bind(early)
    earlyActor.EarlyOut()
    Schedule::Tick(kTick)
    for (i in range(100)) {
        Schedule::Tick(kTick)
    }
    Check(MakeRef(early, type<Actor>).seg == 51, "a return ends the flow")

    // break and continue become jumps, not native loop control.
    let breaker = Spawn()
    Attach(breaker, type<Actor>)
    var breakerActor = Bind(breaker)
    breakerActor.Breaky()
    var sawMid = false
    var ticks = 0
    while (MakeRef(breaker, type<Actor>).seg != 70 && ticks < 300) {
        Schedule::Tick(kTick)
        ticks += 1
        if (MakeRef(breaker, type<Actor>).seg == 61) {
            sawMid = true
        }
    }
    Check(sawMid && MakeRef(breaker, type<Actor>).seg == 70, "continue skips a round and break leaves the loop")

    // Destroying the entity takes the flow with it.
    Ecs::Destroy(mixer)
    Check(!Ecs::IsAlive(mixer), "destroying the owner removes the flow state with it")

    if (g_failures == 0) {
        print("flow: all checks passed\n")
        return 0
    }
    print("flow: {g_failures} failure(s)\n")
    return 1
}
