options gen2
options relaxed_assign = false

//! Script lifecycle: [on_attach] is queued until the barrier that applied the fields, runs
//! once per real attach, and [on_detach] runs before the fields are gone, on Detach and on
//! Destroy. An attach made by an event handler is queued inside a pass and starts on the next
//! barrier.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

var g_failures : int
var g_log : array<string>

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

def private ClearLog() {
    clear(g_log)
}

[Event]
struct Started {}

[Event]
struct SpawnRequest {}

[Script]
struct Alpha {
    value : int = 10

    [on_attach]
    def OnAttach() {
        g_log |> push("alpha attach {entity.value}")
        entity.value := entity.value + 1
        emit(entity.eid, Started())
    }

    [on_detach]
    def OnDetach() {
        g_log |> push("alpha detach {entity.value}")
    }

    [on(Started)]
    def OnStarted(ev : Started) {
        g_log |> push("alpha started")
    }
}

[Script]
struct Beta {
    value : int = 20

    [on_attach]
    def OnAttach() {
        g_log |> push("beta attach {entity.value}")
    }

    [on_detach]
    def OnDetach() {
        g_log |> push("beta detach {entity.value}")
    }
}

[Script]
struct Spawner {
    [on(SpawnRequest)]
    def OnSpawn(ev : SpawnRequest) {
        let e = Spawn()
        AttachAlpha(e)
    }
}

[export]
def main() : int {
    Ecs::ecs_reset()

    // ---- on_attach waits for the fields, then on_attach's event is delivered in the same
    // barrier (the lifecycle hook runs before the event hook) ----
    let eid = Spawn()
    EcsSet(eid, Alpha__value(value = 41))
    AttachAlpha(eid)
    Check(empty(g_log), "on_attach waits for the barrier")
    Ecs::ecs_barrier()
    Check(length(g_log) == 2 && g_log[0] == "alpha attach 41" && g_log[1] == "alpha started",
          "on_attach sees the field and its event is delivered at the same barrier")
    var value = EcsGet(eid, type<Alpha__value>)
    Check(value.value == 42, "on_attach can write the fields")

    // ---- a script loaded from a document block sees the block's values: Load attaches first
    // and writes the fields, both are applied by the barrier before on_attach runs ----
    let loaded = Spawn()
    ClearLog()
    LoadAlpha(loaded, Alpha__Data(value = 77))
    Ecs::ecs_barrier()
    Check(length(g_log) == 2 && g_log[0] == "alpha attach 77" && g_log[1] == "alpha started",
          "on_attach sees the values Load wrote")
    var loaded_value = EcsGet(loaded, type<Alpha__value>)
    Check(loaded_value.value == 78, "the loaded script start can write its field")

    // ---- a second Attach is an ensure, not a second start ----
    ClearLog()
    AttachAlpha(eid)
    Ecs::ecs_barrier()
    Check(empty(g_log), "a second attach does not re-run on_attach")

    // ---- another script attached later starts on its own ----
    ClearLog()
    AttachBeta(eid)
    Ecs::ecs_barrier()
    Check(length(g_log) == 1 && g_log[0] == "beta attach 20", "a later attach starts its own script")

    // ---- detach: before the fields are gone, exactly once ----
    ClearLog()
    DetachAlpha(eid)
    Check(length(g_log) == 1 && g_log[0] == "alpha detach 42", "on_detach sees the fields")
    Check(!EcsHas(eid, type<Alpha__value>), "detach removes the fields")
    Ecs::ecs_barrier()
    Check(length(g_log) == 1, "detach does not re-run on_attach")
    DetachAlpha(eid)
    Check(length(g_log) == 1, "a second detach is a no-op")

    // ---- destroy: every script tears down in reverse attach order ----
    let doomed = Spawn()
    AttachAlpha(doomed)
    AttachBeta(doomed)
    Ecs::ecs_barrier()
    ClearLog()
    Ecs::Destroy(doomed)
    Check(length(g_log) == 2 && g_log[0] == "beta detach 20" && g_log[1] == "alpha detach 11",
          "destroy runs on_detach in reverse attach order")
    Check(!EcsIsAlive(doomed), "destroy removes the entity")

    // ---- a snapshot carries the attach order, so a restored script still tears down and
    // still receives its events ----
    let restored = Spawn()
    AttachAlpha(restored)
    Ecs::ecs_barrier()
    ClearLog()
    var snap <- Ecs::ecs_snapshot()
    Ecs::ecs_reset()
    Ecs::ecs_restore(snap)
    Check(length(Ecs::ScriptsOn(restored)) == 1, "a snapshot restores the script attach order")
    emit(restored, Started())
    Ecs::ecs_barrier()
    Check(length(g_log) == 1 && g_log[0] == "alpha started", "a restored script still receives events")
    ClearLog()
    DetachAlpha(restored)
    Check(length(g_log) == 1 && g_log[0] == "alpha detach 11", "a restored script still runs on_detach")

    // ---- an attach from an event handler is inside a pass: the fields are queued, so the
    // start waits for the next barrier ----
    let spawner = Spawn()
    AttachSpawner(spawner)
    Ecs::ecs_barrier()
    ClearLog()
    emit(spawner, SpawnRequest())
    Ecs::ecs_barrier()
    Check(empty(g_log), "an attach from a handler waits for the next barrier")
    Ecs::ecs_barrier()
    Check(length(g_log) == 2 && g_log[0] == "alpha attach 10" && g_log[1] == "alpha started",
          "the queued fields exist before on_attach runs")

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
