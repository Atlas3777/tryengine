options gen2
options no_aot
options relaxed_assign = false
options gc

//! ecs4 prototype on the ecs4 typed archetype world.
//! A script struct is a handle + methods; its data fields become separate components.
//! Run with the project file: daslang -project project.das_project experiments/ecs4/probe.das

require ecs4
require ecs4_macros

var g_script_order : array<string>
var g_event_order : array<string>
var g_system_order : array<string>
var g_pair_added = 0
var g_change_calls = 0
var g_auto_rows = 0
var g_auto_pair = ecs4::ECS_NULL_ENTITY
var g_barrier_eid = ecs4::ECS_NULL_ENTITY
var g_barrier_seen = 0

[Component]
struct Transform {
    position : float3
    rotation : float3
}

[Component]
struct Health {
    hp : int
    max_hp : int
}

[Component]
struct Inventory {
    items : array<string>
    note  : string
}

[Relationship(exclusive, acyclic, on_delete_target = "delete")]
struct ChildOf {}

[Relationship]
struct Likes {}

[Relationship(transitive)]
struct LocatedIn {}

[Relationship(symmetric)]
struct Allies {}

[Relationship(reflexive)]
struct IsA {}

[Relationship]
struct Owns {
    count : int
}

[Relationship(exclusive, symmetric)]
struct MarriedTo {}

[Event]
struct Interact {
    actor : ecs4::Entity = ecs4::ECS_NULL_ENTITY
}

[Script, uses(trans = Transform, health = Health, inv = Inventory), reads(Transform), writes(Health)]
struct Door {
    open   : bool = false
    locked : bool = true
    title  : string = "door"
    tags   : array<string>

    [on(Interact)]
    def OnInteract(ev : Interact) {
        if (entity.locked) {
            return
        }
        entity.open := true
        entity.trans.position := float3(1.0, 2.0, 3.0)
        entity.health.hp := 42
    }
}

[Script, uses(health = Health)]
struct Weapon {
    cooldown : bool = false
}

[Script]
struct OrderA {
    [on(Interact)]
    def OnInteract(ev : Interact) {
        g_script_order |> push("a")
    }
}

[Script]
struct OrderB {
    [on(Interact)]
    def OnInteract(ev : Interact) {
        g_script_order |> push("b")
    }
}

[Event]
struct EventA {}

[Event]
struct EventB {}

[Script]
struct GlobalOrder {
    [on(EventA)]
    def OnA(ev : EventA) {
        g_event_order |> push("A")
    }

    [on(EventB)]
    def OnB(ev : EventB) {
        g_event_order |> push("B")
    }
}

[Script]
struct PairWatcher {
    [on_pair(ChildOf, added)]
    def OnChildAdded(ev : ecs4::PairEvent) {
        if (ev.source == entity.eid) {
            g_pair_added += 1
        }
    }
}

[Script]
struct ChangeWatcher {
    [on_change(Health)]
    def OnHealth(h : Health) {
        g_change_calls += 1
    }
}

[system(phase = "order_test")]
def OrderSysA() {
    g_system_order |> push("A")
}

[system(phase = "order_test", after = "OrderSysA")]
def OrderSysB() {
    g_system_order |> push("B")
}

[system(phase = "order_test", before = "OrderSysA")]
def OrderSysC() {
    g_system_order |> push("C")
}

[Script]
struct AutoScript {}

[system(phase = "barrier_test")]
def BarrierSystem() {
    query() $(eid : ecs4::Entity; h : Health) {
        if (eid == g_barrier_eid) {
            Destroy(eid)
        }
    }
    query() $(eid : ecs4::Entity; h : Health) {
        if (eid == g_barrier_eid) {
            g_barrier_seen += 1
        }
    }
}

[system(phase = "auto_test", reads = "Health", writes = "Health")]
def AutoSystem(eid : ecs4::Entity; var h : Health; g : AutoScript; p : ChildOf__Pair) {
    g_auto_rows += 1
    if (g.entity.eid != eid) {
        print("FAIL: auto system script handle\n")
    }
    g_auto_pair = p.target
    h.hp := h.hp + 1
}

[system(phase = "fixed", reads = "Transform", writes = "Health")]
def Sense() {
    // System body would call query() $(eid : Entity; t : Transform; h : Health) { ... }.
}

[export]
def main() : int {
    ecs4::ecs_reset()
    let eid = Spawn()
    AttachDoor(eid)

    var entity = MakeRef(eid, type<Door>)
    entity.locked := false
    entity.title := "front door"
    entity.tags := ["a", "b"]
    entity.inv.note := "hello"
    entity.inv.items := ["x", "y"]
    unsafe {
        heap_collect(true)
    }
    emit(eid, Interact())
    FlushEvents()

    if (!entity.open) {
        print("FAIL: open field was not written\n")
        return 1
    }
    if (entity.trans.position != float3(1.0, 2.0, 3.0)) {
        print("FAIL: transform was not written\n")
        return 1
    }
    if (entity.health.hp != 42) {
        print("FAIL: health was not written\n")
        return 1
    }
    if (entity.title != "front door" || length(entity.tags) != 2 || entity.tags[1] != "b") {
        print("FAIL: non-POD script fields\n")
        return 1
    }
    if (entity.inv.note != "hello" || length(entity.inv.items) != 2) {
        print("FAIL: non-POD shared component\n")
        return 1
    }

    // ---- relationships: pairs `(Relationship, target)`, flecs style ----
    let bob = Spawn()
    let apples = Spawn()
    let pears = Spawn()
    AddPair(bob, Likes(), apples)
    AddPair(bob, Likes(), pears)
    if (!HasPair(bob, type<Likes>, apples) || !HasPair(bob, type<Likes>, pears)) {
        print("FAIL: two targets of one relationship\n")
        return 1
    }
    var likeTargets <- TargetsOf(bob, type<Likes>)
    if (length(likeTargets) != 2) {
        print("FAIL: TargetsOf returned {length(likeTargets)}\n")
        return 1
    }
    var likeRows = 0
    ForEachLikesAny() $(src, tgt) {
        if (src == bob) {
            likeRows += 1
        }
    }
    if (likeRows != 2) {
        print("FAIL: ForEachLikesAny rows {likeRows}\n")
        return 1
    }
    var toApple = 0
    ForEachPairTo(apples) $(src, rel) {
        if (src == bob && rel == ecs4::ecs4_hash(type<Likes>)) {
            toApple += 1
        }
    }
    if (toApple != 1) {
        print("FAIL: ForEachPairTo rows {toApple}\n")
        return 1
    }
    RemovePair(bob, Likes(), apples)
    if (HasPair(bob, type<Likes>, apples) || length(TargetsOf(bob, type<Likes>)) != 1) {
        print("FAIL: RemovePair left a target\n")
        return 1
    }

    // Exclusive: a second target replaces the first.
    let parentA = Spawn()
    let parentB = Spawn()
    let child = Spawn()
    AddPair(child, ChildOf(), parentA)
    AddPair(child, ChildOf(), parentB)
    if (TargetOf(child, type<ChildOf>) != parentB) {
        print("FAIL: exclusive relationship did not replace the target\n")
        return 1
    }
    if (length(TargetsOf(child, type<ChildOf>)) != 1) {
        print("FAIL: exclusive relationship kept two targets\n")
        return 1
    }
    var children = 0
    ForEachChildOf(parentB) $(e) {
        children += 1
    }
    if (children != 1) {
        print("FAIL: ForEachChildOf rows {children}\n")
        return 1
    }
    children = 0
    ForEachRelation(type<ChildOf>, parentB) $(e, tgt) {
        children += 1
    }
    if (children != 1) {
        print("FAIL: ForEachRelation rows {children}\n")
        return 1
    }

    // Acyclic: adding the reverse edge would close a cycle.
    if (!ecs4::WouldCycle(ecs4::ecs4_hash(type<ChildOf>), parentB, child)) {
        print("FAIL: WouldCycle missed a child-parent cycle\n")
        return 1
    }

    // OnDeleteTarget = delete: destroying the parent destroys the children.
    let root = Spawn()
    let leaf = Spawn()
    AddPair(leaf, ChildOf(), root)
    Destroy(root)
    if (IsAlive(leaf)) {
        print("FAIL: on_delete_target = delete kept the child alive\n")
        return 1
    }

    // Default OnDeleteTarget = remove: the source survives, the pair does not.
    let apple = Spawn()
    let eater = Spawn()
    AddPair(eater, Likes(), apple)
    Destroy(apple)
    if (!IsAlive(eater) || HasPair(eater, type<Likes>, apple)) {
        print("FAIL: default target cleanup\n")
        return 1
    }

    // Transitive: Manhattan is in New York, New York is in the USA.
    let manhattan = Spawn()
    let newYork = Spawn()
    let usa = Spawn()
    AddPair(manhattan, LocatedIn(), newYork)
    AddPair(newYork, LocatedIn(), usa)
    var reach = 0
    ForEachLocatedIn(usa) $(e) {
        reach += 1
    }
    if (reach != 2) {
        print("FAIL: transitive ForEachLocatedIn rows {reach}\n")
        return 1
    }
    if (length(relations_of(type<LocatedIn>, usa)) != 2) {
        print("FAIL: relations_of did not follow transitivity\n")
        return 1
    }

    // Symmetric: both directions are stored and removed together.
    let alice = Spawn()
    let ally = Spawn()
    AddPair(alice, Allies(), ally)
    if (!HasPair(ally, type<Allies>, alice)) {
        print("FAIL: symmetric relationship did not add the reverse\n")
        return 1
    }
    RemovePair(alice, Allies(), ally)
    if (HasPair(ally, type<Allies>, alice)) {
        print("FAIL: symmetric relationship did not remove the reverse\n")
        return 1
    }

    // Reflexive: `IsA(tree, tree)` holds without a stored pair.
    let oak = Spawn()
    if (!HasPair(oak, type<IsA>, oak)) {
        print("FAIL: reflexive relationship is false on itself\n")
        return 1
    }
    var reflexRows = 0
    ForEachIsA(oak) $(src) {
        if (src == oak) {
            reflexRows += 1
        }
    }
    if (reflexRows != 1) {
        print("FAIL: reflexive ForEachIsA rows {reflexRows}\n")
        return 1
    }

    // Pair data: one POD value per (relationship, target).
    let owner = Spawn()
    let item = Spawn()
    AddPair(owner, Owns(count = 3), item)
    var owned : Owns
    if (!GetPair(owner, type<Owns>, item, owned) || owned.count != 3) {
        print("FAIL: pair data was not stored\n")
        return 1
    }
    var ownedRows = 0
    ForEachOwns(item) $(src, value) {
        if (src == owner && value.count == 3) {
            ownedRows += 1
        }
    }
    if (ownedRows != 1) {
        print("FAIL: ForEachOwns rows {ownedRows}\n")
        return 1
    }
    RemovePair(owner, Owns(), item)
    if (HasPair(owner, type<Owns>, item)) {
        print("FAIL: pair data was not removed\n")
        return 1
    }

    // Exclusive + symmetric: replacing a partner clears the old reverse edge too.
    let husband = Spawn()
    let wifeA = Spawn()
    let wifeB = Spawn()
    AddPair(husband, MarriedTo(), wifeA)
    if (!HasPair(wifeA, type<MarriedTo>, husband)) {
        print("FAIL: exclusive+symmetric reverse edge\n")
        return 1
    }
    AddPair(husband, MarriedTo(), wifeB)
    if (HasPair(wifeA, type<MarriedTo>, husband) || !HasPair(wifeB, type<MarriedTo>, husband)) {
        print("FAIL: exclusive+symmetric did not replace the partner\n")
        return 1
    }
    RemovePair(husband, MarriedTo(), wifeB)
    if (HasPair(wifeB, type<MarriedTo>, husband)) {
        print("FAIL: exclusive+symmetric left the reverse edge\n")
        return 1
    }

    // Pair data survives a migration into another archetype (adding a component).
    let owner2 = Spawn()
    let item2 = Spawn()
    AddPair(owner2, Owns(count = 5), item2)
    unsafe {
        var h = Health(hp = 1, max_hp = 2)
        ecs4::ecs4_add_any(owner2, type<Health>, addr(h))
    }
    var owned2 : Owns
    if (!GetPair(owner2, type<Owns>, item2, owned2) || owned2.count != 5) {
        print("FAIL: pair data was lost on migration\n")
        return 1
    }
    var migratedRows = 0
    ForEachOwnsAny() $(src, tgt, value) {
        if (src == owner2 && tgt == item2 && value.count == 5) {
            migratedRows += 1
        }
    }
    if (migratedRows != 1) {
        print("FAIL: pair query missed the migrated archetype\n")
        return 1
    }

    // Destroying the source removes its pairs from the target's reverse query.
    let gone = Spawn()
    let keeper = Spawn()
    AddPair(gone, Likes(), keeper)
    Destroy(gone)
    var goneRows = 0
    ForEachLikes(keeper) $(src) {
        goneRows += 1
    }
    if (goneRows != 0) {
        print("FAIL: destroyed source left a pair\n")
        return 1
    }

    // Target generation: a reused slot must not match an old pair.
    let dying = Spawn()
    let watcher = Spawn()
    AddPair(watcher, Likes(), dying)
    let dyingIndex = ecs4::ecs_entity_index(dying)
    Destroy(dying)
    let reused = Spawn()
    if (ecs4::ecs_entity_index(reused) == dyingIndex && HasPair(watcher, type<Likes>, reused)) {
        print("FAIL: a reused entity slot matched an old pair\n")
        return 1
    }

    // ---- deferred structural changes: a pass queues, the barrier applies ----
    let doomed = Spawn()
    let stageParent = Spawn()
    let stageChild = Spawn()
    let stageNewParent = Spawn()
    AddPair(stageChild, ChildOf(), stageParent)
    ecs4::ecs_begin_pass()
    Destroy(doomed)
    AddPair(stageChild, ChildOf(), stageNewParent)
    unsafe {
        var h = Health(hp = 3, max_hp = 9)
        ecs4::ecs4_add_any(stageChild, type<Health>, addr(h))
    }
    if (!IsAlive(doomed)) {
        print("FAIL: destroy was immediate during a pass\n")
        return 1
    }
    if (TargetOf(stageChild, type<ChildOf>) != stageParent) {
        print("FAIL: pair add was immediate during a pass\n")
        return 1
    }
    if (unsafe(ecs4::ecs4_has_any(type<Health>, stageChild))) {
        print("FAIL: component add was immediate during a pass\n")
        return 1
    }
    ecs4::ecs_end_pass()
    ecs4::ecs_barrier()
    if (IsAlive(doomed)) {
        print("FAIL: queued destroy was not applied\n")
        return 1
    }
    if (TargetOf(stageChild, type<ChildOf>) != stageNewParent) {
        print("FAIL: queued pair was not applied\n")
        return 1
    }
    if (!unsafe(ecs4::ecs4_has_any(type<Health>, stageChild))) {
        print("FAIL: queued component was not applied\n")
        return 1
    }

    // ---- pair terms in an ordinary query ----
    let qParent = Spawn()
    let qChild = Spawn()
    let qOther = Spawn()
    unsafe {
        var qh = Health(hp = 11, max_hp = 11)
        ecs4::ecs4_add_any(qChild, type<Health>, addr(qh))
    }
    AddPair(qChild, ChildOf(), qParent)
    AddPair(qChild, Owns(count = 4), qOther)
    var queryRows = 0
    query() $(eid : ecs4::Entity; h : Health; childOf : Pair(type<ChildOf>)) {
        if (eid == qChild && childOf.target == qParent && h.hp == 11) {
            queryRows += 1
            h.hp := 12
        }
    }
    if (queryRows != 1) {
        print("FAIL: pair query rows {queryRows}\n")
        return 1
    }
    var qh2 : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, qChild, qh2)
    }
    if (qh2.hp != 12) {
        print("FAIL: query writeback {qh2.hp}\n")
        return 1
    }
    var exactRows = 0
    query(qOther) $(eid : ecs4::Entity; owns : Pair(type<Owns>)) {
        if (eid == qChild && owns.value.count == 4) {
            exactRows += 1
        }
    }
    if (exactRows != 1) {
        print("FAIL: exact pair query rows {exactRows}\n")
        return 1
    }

    // ---- system order: phase -> after/before -> declaration ----
    ecs4::RunSystems("order_test")
    if (length(g_system_order) != 3 || g_system_order[0] != "C" || g_system_order[1] != "A"
        || g_system_order[2] != "B") {
        print("FAIL: system order {g_system_order}\n")
        return 1
    }

    // ---- script attach order, events, pair and change callbacks ----
    let ordered = Spawn()
    AttachOrderB(ordered)
    AttachOrderA(ordered)
    var scriptOrder <- ecs4::ScriptsOn(ordered)
    if (length(scriptOrder) != 2 || scriptOrder[0] != ecs4::ecs4_hash(type<OrderB>)
        || scriptOrder[1] != ecs4::ecs4_hash(type<OrderA>)) {
        print("FAIL: ScriptsOn attach order\n")
        return 1
    }
    emit(ordered, Interact())
    FlushEvents()
    if (length(g_script_order) != 2 || g_script_order[0] != "b" || g_script_order[1] != "a") {
        print("FAIL: event handler order {g_script_order}\n")
        return 1
    }

    let globalOrder = Spawn()
    AttachGlobalOrder(globalOrder)
    emit(globalOrder, EventA())
    emit(globalOrder, EventB())
    FlushEvents()
    if (length(g_event_order) != 2 || g_event_order[0] != "A" || g_event_order[1] != "B") {
        print("FAIL: global event order {g_event_order}\n")
        return 1
    }
    clear(g_event_order)
    emit(globalOrder, EventA())
    ecs4::ecs_barrier()
    if (length(g_event_order) != 1 || g_event_order[0] != "A") {
        print("FAIL: barrier did not flush events {g_event_order}\n")
        return 1
    }

    let pairWatcher = Spawn()
    let pairParent = Spawn()
    AttachPairWatcher(pairWatcher)
    AddPair(pairWatcher, ChildOf(), pairParent)
    ecs4::ecs_barrier()
    if (g_pair_added != 1) {
        print("FAIL: pair added callback {g_pair_added}\n")
        return 1
    }
    RemovePair(pairWatcher, ChildOf(), pairParent)
    ecs4::ecs_barrier()

    let changeWatcher = Spawn()
    AttachChangeWatcher(changeWatcher)
    unsafe {
        var h = Health(hp = 1, max_hp = 1)
        ecs4::ecs4_add_any(changeWatcher, type<Health>, addr(h))
    }
    ecs4::ecs_barrier()
    if (g_change_calls != 0) {
        print("FAIL: add was reported as change {g_change_calls}\n")
        return 1
    }
    unsafe {
        var h = Health(hp = 2, max_hp = 2)
        ecs4::ecs4_add_any(changeWatcher, type<Health>, addr(h))
        var h2 = Health(hp = 3, max_hp = 3)
        ecs4::ecs4_add_any(changeWatcher, type<Health>, addr(h2))
    }
    ecs4::ecs_barrier()
    if (g_change_calls != 1) {
        print("FAIL: change coalescing {g_change_calls}\n")
        return 1
    }

    // ---- one barrier per system: both queries see the pre-system structure ----
    let barrierEid = Spawn()
    unsafe {
        var bh = Health(hp = 1, max_hp = 1)
        ecs4::ecs4_add_any(barrierEid, type<Health>, addr(bh))
    }
    g_barrier_eid = barrierEid
    ecs4::RunSystems("barrier_test")
    if (g_barrier_seen != 1 || ecs4::IsAlive(barrierEid)) {
        print("FAIL: per-system barrier seen={g_barrier_seen} alive={ecs4::IsAlive(barrierEid)}\n")
        return 1
    }

    // ---- [system] typed args become an implicit query ----
    let autoEid = Spawn()
    let autoParent = Spawn()
    AttachAutoScript(autoEid)
    AttachChangeWatcher(autoEid)
    unsafe {
        var ah = Health(hp = 5, max_hp = 5)
        ecs4::ecs4_add_any(autoEid, type<Health>, addr(ah))
    }
    AddPair(autoEid, ChildOf(), autoParent)
    g_change_calls = 0
    ecs4::RunSystems("auto_test")
    if (g_auto_rows != 1 || g_auto_pair != autoParent) {
        print("FAIL: auto system rows {g_auto_rows} pair {g_auto_pair}\n")
        return 1
    }
    var autoHealth : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, autoEid, autoHealth)
    }
    if (autoHealth.hp != 6) {
        print("FAIL: auto system ref write {autoHealth.hp}\n")
        return 1
    }
    if (g_change_calls != 1) {
        print("FAIL: auto system on_change {g_change_calls}\n")
        return 1
    }

    // ---- uses(): attach adds missing shared components, existing values survive ----
    let usesEid = Spawn()
    unsafe {
        var h = Health(hp = 77, max_hp = 99)
        ecs4::ecs4_add_any(usesEid, type<Health>, addr(h))
    }
    AttachDoor(usesEid)
    if (!unsafe(ecs4::ecs4_has_any(type<Transform>, usesEid))) {
        print("FAIL: uses did not add Transform\n")
        return 1
    }
    var usesHealth : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, usesEid, usesHealth)
    }
    if (usesHealth.hp != 77 || usesHealth.max_hp != 99) {
        print("FAIL: uses overwrote Health {usesHealth.hp}/{usesHealth.max_hp}\n")
        return 1
    }

    // ---- Attach keeps script field values already present (prefab/scene) ----
    let prefabEid = Spawn()
    var prefabDoor = MakeRef(prefabEid, type<Door>)
    prefabDoor.open := true
    prefabDoor.title := "prefab"
    AttachDoor(prefabEid)
    if (!prefabDoor.open || prefabDoor.title != "prefab") {
        print("FAIL: Attach overwrote script fields\n")
        return 1
    }

    print("fields={DoorFields()} reads={DoorReads()} writes={DoorWrites()}\n")
    print("sys reads={SenseReads()} writes={SenseWrites()}\n")

    var openComp : Door__open
    unsafe {
        ecs4::ecs4_get_into(type<Door__open>, eid, openComp)
    }
    if (!openComp.value) {
        print("FAIL: Door__open component was not written\n")
        return 1
    }

    AttachWeapon(eid)
    let weapon = MakeRef(eid, type<Weapon>)
    weapon.cooldown := true
    if (!unsafe(ecs4::ecs4_has_any(type<Weapon__cooldown>, eid))) {
        print("FAIL: second script component was not added\n")
        return 1
    }

    DetachDoor(eid)
    if (unsafe(ecs4::ecs4_has_any(type<Door__open>, eid))) {
        print("FAIL: DetachDoor left Door__open on the entity\n")
        return 1
    }
    AttachDoor(eid)
    entity.title := "again"

    // Generation / tombstone: destroy, reuse the slot, old handle must be dead.
    let genBefore = ecs4::ecs_entity_generation(eid)
    Destroy(eid)
    if (ecs4::IsAlive(eid)) {
        print("FAIL: destroyed entity is still alive\n")
        return 1
    }
    let eid2 = Spawn()
    if (ecs4::ecs_entity_index(eid2) != ecs4::ecs_entity_index(eid)) {
        print("note: slot was not reused\n")
    }
    if (ecs4::ecs_entity_generation(eid2) == genBefore) {
        print("FAIL: generation did not change on reuse\n")
        return 1
    }
    if (ecs4::IsAlive(eid)) {
        print("FAIL: old handle became alive again\n")
        return 1
    }
    let entity2 = MakeRef(eid2, type<Door>)
    if (entity2.title != "" || entity2.inv.note != "" || unsafe(ecs4::ecs4_has_any(type<Weapon__cooldown>, eid2))) {
        print("FAIL: Destroy left side-table entries for the dead entity\n")
        return 1
    }
    print("OK gen {genBefore} -> {ecs4::ecs_entity_generation(eid2)}\n")
    return 0
}
