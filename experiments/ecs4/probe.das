options gen2
options no_aot
options relaxed_assign = false
options gc

//! ecs4 prototype on the ecs4 typed archetype world.
//! A script struct is a handle + methods; its data fields become separate components.
//! Run with the project file: daslang -project project.das_project experiments/ecs4/probe.das

require ecs4
require ecs4_macros
require ecs4_doc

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

[Relationship]
struct Likes {}

[Relationship(transitive)]
struct LocatedIn {}

[Relationship(symmetric)]
struct Allies {}

[Relationship(reflexive)]
struct RelatedTo {}

[Relationship]
struct Owns {
    count : int
}

[Relationship(exclusive, symmetric)]
struct MarriedTo {}

[Relationship(oneof)]
struct LockedBy {}

[Component(on_instantiate = "dont_inherit")]
struct Secret {
    value : int
}

[Component(on_instantiate = "inherit")]
struct SharedTag {
    value : int
}

[Script]
struct PrefabTag {
    value : int = 0
}

[Script]
struct PrefabBody {
    title : string = ""
    tags  : array<string>
}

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

    // ---- script block: `script Door { open, locked, title, tags }` ----
    var doorBlock <- SaveDoor(eid)
    let restored = Spawn()
    LoadDoor(restored, doorBlock)
    var restoredRef = MakeRef(restored, type<Door>)
    if (!restoredRef.open || restoredRef.locked || restoredRef.title != "front door"
        || length(restoredRef.tags) != 2 || restoredRef.tags[0] != "a") {
        print("FAIL: script block round-trip open={restoredRef.open} locked={restoredRef.locked} title='{restoredRef.title}' tags={length(restoredRef.tags)} block='{doorBlock.title}' blockTags={length(doorBlock.tags)}\n")
        return 1
    }
    if (ecs4::ScriptName(ecs4::ecs4_hash(type<Door>)) != "Door"
        || ecs4::ScriptDataHash(ecs4::ecs4_hash(type<Door>)) == 0ul) {
        print("FAIL: script block metadata\n")
        return 1
    }

    // ---- template: component closures + script blocks + ChildOf ----
    var tpl <- ecs4::EcsTemplate()
    let tplParent = ecs4::AddTemplateNode(tpl)
    var tplTransform = Transform(position = float3(7.0, 0.0, 0.0), rotation = float3(0.0, 0.0, 0.0))
    AddTransformToTemplate(tpl, tplParent, tplTransform)
    let tplChild = ecs4::AddTemplateNode(tpl, tplParent)
    var tplHealth = Health(hp = 12, max_hp = 12)
    AddHealthToTemplate(tpl, tplChild, tplHealth)
    var tplDoor <- default<Door__Data>
    tplDoor.open = true
    tplDoor.locked = false
    tplDoor.title = "tpl door"
    tplDoor.tags := ["x"]
    AddDoorToTemplate(tpl, tplChild, tplDoor)
    AddLikesToTemplate(tpl, tplParent, tplChild)
    AddOwnsToTemplate(tpl, tplParent, tplChild, Owns(count = 3))
    if (length(tpl.relations) != 2) {
        print("FAIL: template relation records {length(tpl.relations)}\n")
        return 1
    }
    var tplIds <- ecs4::SpawnTemplate(tpl)
    if (length(tplIds) != 2 || ParentOf(tplIds[1]) != tplIds[0]
        || !HasPair(tplIds[0], type<Likes>, tplIds[1])) {
        print("FAIL: template hierarchy/relation\n")
        return 1
    }
    var tplOwned : Owns
    if (!GetPair(tplIds[0], type<Owns>, tplIds[1], tplOwned) || tplOwned.count != 3) {
        print("FAIL: template pair data\n")
        return 1
    }
    var tplT : Transform
    unsafe {
        ecs4::ecs4_get_into(type<Transform>, tplIds[0], tplT)
    }
    var tplH : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, tplIds[1], tplH)
    }
    var tplD = MakeRef(tplIds[1], type<Door>)
    if (tplT.position.x != 7.0 || tplH.hp != 12 || !tplD.open || tplD.locked
        || tplD.title != "tpl door" || length(tplD.tags) != 1) {
        print("FAIL: template components/script block\n")
        return 1
    }
    tplD.inv.note := "tpl inv"
    tplD.inv.items := ["i1", "i2"]
    var capturedTpl <- ecs4::CaptureTemplate(tplIds[0])
    var capturedIds <- ecs4::SpawnTemplate(capturedTpl)
    if (length(capturedIds) != 2 || ParentOf(capturedIds[1]) != capturedIds[0]
        || !HasPair(capturedIds[0], type<Likes>, capturedIds[1])) {
        print("FAIL: captured template hierarchy/relation\n")
        return 1
    }
    var capturedOwned : Owns
    if (!GetPair(capturedIds[0], type<Owns>, capturedIds[1], capturedOwned)
        || capturedOwned.count != 3) {
        print("FAIL: captured template pair data\n")
        return 1
    }
    var capturedD = MakeRef(capturedIds[1], type<Door>)
    if (!capturedD.open || capturedD.locked || capturedD.title != "tpl door"
        || length(capturedD.tags) != 1 || capturedD.tags[0] != "x"
        || capturedD.inv.note != "tpl inv" || length(capturedD.inv.items) != 2) {
        print("FAIL: captured template script block\n")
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
    AddChild(parentA, child)
    AddChild(parentB, child)
    if (ParentOf(child) != parentB) {
        print("FAIL: exclusive relationship did not replace the target\n")
        return 1
    }
    if (length(ecs4::TargetsOfHash(child, ecs4::ChildOfRel())) != 1) {
        print("FAIL: exclusive relationship kept two targets\n")
        return 1
    }
    var children = 0
    ForEachChild(parentB) $(e) {
        children += 1
    }
    if (children != 1) {
        print("FAIL: ForEachChildOf rows {children}\n")
        return 1
    }
    children = 0
    for (e in ChildrenOf(parentB)) {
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
    AddChild(root, leaf)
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

    // Reflexive: `RelatedTo(tree, tree)` holds without a stored pair.
    let oak = Spawn()
    if (!HasPair(oak, type<RelatedTo>, oak)) {
        print("FAIL: reflexive relationship is false on itself\n")
        return 1
    }
    var reflexRows = 0
    ForEachRelatedTo(oak) $(src) {
        if (src == oak) {
            reflexRows += 1
        }
    }
    if (reflexRows != 1) {
        print("FAIL: reflexive ForEachRelatedTo rows {reflexRows}\n")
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
    AddChild(stageParent, stageChild)
    ecs4::ecs_begin_pass()
    Destroy(doomed)
    AddChild(stageNewParent, stageChild)
    unsafe {
        var h = Health(hp = 3, max_hp = 9)
        ecs4::ecs4_add_any(stageChild, type<Health>, addr(h))
    }
    if (!IsAlive(doomed)) {
        print("FAIL: destroy was immediate during a pass\n")
        return 1
    }
    if (ParentOf(stageChild) != stageParent) {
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
    if (ParentOf(stageChild) != stageNewParent) {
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
    AddChild(qParent, qChild)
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
    AddChild(pairParent, pairWatcher)
    ecs4::ecs_barrier()
    if (g_pair_added != 1) {
        print("FAIL: pair added callback {g_pair_added}\n")
        return 1
    }
    RemoveChild(pairParent, pairWatcher)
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
    AddChild(autoParent, autoEid)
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
    // ---- built-in ChildOf: ordered children, traversal, up-queries ----
    let hRoot = Spawn()
    let hA = Spawn()
    let hB = Spawn()
    let hC = Spawn()
    let hGrand = Spawn()
    unsafe {
        var ht = Transform(position = float3(4.0, 5.0, 6.0), rotation = float3(0.0, 0.0, 0.0))
        ecs4::ecs4_add_any(hRoot, type<Transform>, addr(ht))
    }
    AddChild(hRoot, hA)
    AddChild(hRoot, hB)
    AddChild(hRoot, hC)
    AddChild(hA, hGrand)
    var kids <- ChildrenOf(hRoot)
    if (length(kids) != 3 || kids[0] != hA || kids[1] != hB || kids[2] != hC) {
        print("FAIL: child order {length(kids)}\n")
        return 1
    }
    if (ChildIndexIn(hRoot, hB) != 1 || ChildIndexIn(hRoot, hA) != 0) {
        print("FAIL: ChildIndexIn\n")
        return 1
    }
    MoveChild(hRoot, hC, 0)
    var kids2 <- ChildrenOf(hRoot)
    if (kids2[0] != hC || kids2[1] != hA || kids2[2] != hB) {
        print("FAIL: MoveChild order\n")
        return 1
    }
    if (RootOf(hGrand) != hRoot || DepthOf(hGrand) != 2 || !IsDescendantOf(hGrand, hRoot)) {
        print("FAIL: root/depth/descendant\n")
        return 1
    }
    if (ParentOf(hGrand) != hA) {
        print("FAIL: ParentOf\n")
        return 1
    }
    var bfsDepth = 0
    var bfsRows = 0
    var grandAfterParent = false
    ForEachDescendant(hRoot) $(e, d) {
        bfsRows += 1
        if (e == hGrand) {
            bfsDepth = d
        }
        if (e == hGrand && d == 2) {
            grandAfterParent = true
        }
    }
    if (bfsRows != 4 || bfsDepth != 2 || !grandAfterParent) {
        print("FAIL: ForEachDescendant rows={bfsRows} depth={bfsDepth}\n")
        return 1
    }
    let transformOwner = ecs4::GetTargetFor(hGrand, ecs4::ChildOfRel(), type<Transform>)
    if (transformOwner != hRoot) {
        print("FAIL: GetTargetFor found {transformOwner}\n")
        return 1
    }
    var parentTransform : Transform
    if (!ecs4::TryGetComponent(transformOwner, type<Transform>, parentTransform)
        || parentTransform.position.x != 4.0) {
        print("FAIL: TryGetComponent from parent\n")
        return 1
    }
    var childOfRows = 0
    query() $(eid : ecs4::Entity; p : Pair(type<ChildOf>)) {
        if (eid == hB && p.target == hRoot && p.value.index == 2) {
            childOfRows += 1
        }
    }
    if (childOfRows != 1) {
        print("FAIL: ChildOf pair value rows {childOfRows}\n")
        return 1
    }

    // ---- mass relationship operations ----
    let massTarget = Spawn()
    let massA = Spawn()
    let massB = Spawn()
    AddPair(massA, Likes(), massTarget)
    AddPair(massB, Likes(), massTarget)
    if (ecs4::RemoveAllPairsTo(ecs4::ecs4_hash(type<Likes>), massTarget) != 2) {
        print("FAIL: RemoveAllPairsTo count\n")
        return 1
    }
    if (HasPair(massA, type<Likes>, massTarget) || HasPair(massB, type<Likes>, massTarget)) {
        print("FAIL: RemoveAllPairsTo left pairs\n")
        return 1
    }
    AddPair(massA, Likes(), massTarget)
    AddPair(massA, Likes(), massB)
    if (ecs4::RemoveAllOn(massA, ecs4::ecs4_hash(type<Likes>)) != 2) {
        print("FAIL: RemoveAllOn count\n")
        return 1
    }
    AddPair(massA, Allies(), massB)
    let allyPairs = ecs4::RemoveAllPairs(ecs4::ecs4_hash(type<Allies>))
    if (allyPairs != 2 || HasPair(massA, type<Allies>, massB) || HasPair(massB, type<Allies>, massA)) {
        print("FAIL: RemoveAllPairs count={allyPairs}\n")
        return 1
    }
    let massDoomed = Spawn()
    unsafe {
        var sh = Secret(value = 1)
        ecs4::ecs4_add_any(massDoomed, type<Secret>, addr(sh))
    }
    let deleted = ecs4::DeleteWith(type<Secret>)
    if (deleted < 1 || IsAlive(massDoomed)) {
        print("FAIL: DeleteWith count={deleted}\n")
        return 1
    }
    let massScripted = Spawn()
    AttachPrefabTag(massScripted)
    if (ecs4::DeleteWithScript(ecs4::ecs4_hash(type<PrefabTag>)) < 1 || IsAlive(massScripted)) {
        print("FAIL: DeleteWithScript\n")
        return 1
    }
    let massClear = Spawn()
    AddChild(hRoot, massClear)
    unsafe {
        var mh = Health(hp = 1, max_hp = 1)
        ecs4::ecs4_add_any(massClear, type<Health>, addr(mh))
    }
    ecs4::RemoveAll(massClear)
    if (!IsAlive(massClear) || unsafe(ecs4::ecs4_has_any(type<Health>, massClear))
        || ParentOf(massClear) != ecs4::ECS_NULL_ENTITY) {
        print("FAIL: RemoveAll\n")
        return 1
    }

    // ---- bulk spawn/add/remove: one migration per archetype ----
    var bulk <- ecs4::BulkSpawn(64)
    if (length(bulk) != 64) {
        print("FAIL: BulkSpawn count {length(bulk)}\n")
        return 1
    }
    if (ecs4::BulkAdd(bulk, type<Transform>) != 64) {
        print("FAIL: BulkAdd Transform count\n")
        return 1
    }
    for (i in range(64)) {
        var bt = Transform(position = float3(float(i), 0.0, 0.0), rotation = float3(0.0, 0.0, 0.0))
        unsafe {
            ecs4::ecs4_add_any(bulk[i], type<Transform>, addr(bt))
        }
    }
    if (ecs4::BulkAdd(bulk, type<Health>) != 64) {
        print("FAIL: BulkAdd count\n")
        return 1
    }
    if (ecs4::BulkAdd(bulk, type<Health>) != 0) {
        print("FAIL: BulkAdd repeated component count\n")
        return 1
    }
    let bulkArch = ecs4::ecs4_entity_archetype(bulk[0])
    for (e in bulk) {
        if (ecs4::ecs4_entity_archetype(e) != bulkArch
            || !unsafe(ecs4::ecs4_has_any(type<Health>, e))) {
            print("FAIL: BulkAdd left an entity outside the shared archetype\n")
            return 1
        }
    }
    if (ecs4::BulkRemove(bulk, type<Health>) != 64) {
        print("FAIL: BulkRemove count\n")
        return 1
    }
    for (i in range(64)) {
        var bt2 : Transform
        unsafe {
            ecs4::ecs4_get_into(type<Transform>, bulk[i], bt2)
        }
        if (unsafe(ecs4::ecs4_has_any(type<Health>, bulk[i])) || bt2.position.x != float(i)) {
            print("FAIL: BulkRemove corrupted the kept component\n")
            return 1
        }
    }
    let deadHandle = Spawn()
    let deadSlot = ecs4::ecs_entity_index(deadHandle)
    Destroy(deadHandle)
    if (ecs4::IsAlive(deadHandle)) {
        print("FAIL: dead handle is alive\n")
        return 1
    }
    let revived = ecs4::MakeAlive(deadHandle)
    if (!ecs4::IsAlive(revived) || ecs4::ecs_entity_index(revived) != deadSlot) {
        print("FAIL: MakeAlive\n")
        return 1
    }

    // ---- EcsRef survives a migration ----
    let refE = Spawn()
    unsafe {
        var rh0 = Health(hp = 1, max_hp = 9)
        ecs4::ecs4_add_any(refE, type<Health>, addr(rh0))
    }
    var href <- ecs4::MakeEcsRef(refE, type<Health>)
    if (!ecs4::EcsRefValid(href)) {
        print("FAIL: EcsRef invalid after make\n")
        return 1
    }
    unsafe {
        var rt = Transform(position = float3(0.0, 0.0, 0.0), rotation = float3(0.0, 0.0, 0.0))
        ecs4::ecs4_add_any(refE, type<Transform>, addr(rt))
    }
    var rhref = ecs4::EcsRefGet(href, type<Health>)
    if (rhref.hp != 1) {
        print("FAIL: EcsRef lost the row after migration\n")
        return 1
    }
    ecs4::EcsRefSet(href, type<Health>, Health(hp = 5, max_hp = 9))
    var refHealth : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, refE, refHealth)
    }
    if (refHealth.hp != 5) {
        print("FAIL: EcsRef write\n")
        return 1
    }
    ecs4::EcsRefSet(href, type<Health>, Health(hp = 6, max_hp = 9))
    unsafe {
        ecs4::ecs4_get_into(type<Health>, refE, refHealth)
    }
    if (refHealth.hp != 6) {
        print("FAIL: EcsRefSet\n")
        return 1
    }
    var pairRef <- ecs4::MakePairRef(hRoot, ecs4::ChildOfRel(), hRoot)
    if (ecs4::EcsRefValid(pairRef)) {
        print("FAIL: pair ref matched a non-existent pair\n")
        return 1
    }

    // ---- typed script composition: Attach(eid, type<S>) ----
    let typedScript = Spawn()
    Attach(typedScript, type<PrefabTag>)
    if (!HasScript(typedScript, type<PrefabTag>)) {
        print("FAIL: typed Attach\n")
        return 1
    }
    Detach(typedScript, type<PrefabTag>)
    if (HasScript(typedScript, type<PrefabTag>)) {
        print("FAIL: typed Detach\n")
        return 1
    }

    // ---- type-entity targets and oneof ----
    let door = Spawn()
    let healthType = ecs4::TypeEntity(type<Health>)
    if (ecs4::TypeEntity(type<Health>) != healthType || !ecs4::IsStaticEntity(healthType)) {
        print("FAIL: TypeEntity is not stable\n")
        return 1
    }
    AddPair(door, LockedBy(), healthType)
    if (!HasPair(door, type<LockedBy>, healthType)) {
        print("FAIL: pair with a type target\n")
        return 1
    }

    // ---- prefab / IsA / OnInstantiate ----
    let prefab = Spawn()
    ecs4::MarkPrefab(prefab)
    unsafe {
        var ph = Health(hp = 10, max_hp = 20)
        ecs4::ecs4_add_any(prefab, type<Health>, addr(ph))
        var ps = Secret(value = 3)
        ecs4::ecs4_add_any(prefab, type<Secret>, addr(ps))
        var pt = SharedTag(value = 4)
        ecs4::ecs4_add_any(prefab, type<SharedTag>, addr(pt))
        var pp = Transform(position = float3(9.0, 8.0, 7.0), rotation = float3(0.0, 0.0, 0.0))
        ecs4::ecs4_add_any(prefab, type<Transform>, addr(pp))
    }
    AttachPrefabTag(prefab)
    var prefabTag = MakeRef(prefab, type<PrefabTag>)
    prefabTag.value := 7
    AttachPrefabBody(prefab)
    var prefabBody = MakeRef(prefab, type<PrefabBody>)
    prefabBody.title := "hero"
    prefabBody.tags := ["a"]
    EnsureInventory(prefab)
    var prefabInv = MakeRef(prefab, type<Inventory>)
    prefabInv.note := "pack"
    let prefabChild = Spawn()
    unsafe {
        var ct = Transform(position = float3(1.0, 2.0, 3.0), rotation = float3(0.0, 0.0, 0.0))
        ecs4::ecs4_add_any(prefabChild, type<Transform>, addr(ct))
    }
    AddChild(prefab, prefabChild)
    let inst = ecs4::Instantiate(prefab)
    if (ecs4::IsPrefab(inst)) {
        print("FAIL: instance inherited the Prefab tag\n")
        return 1
    }
    if (!HasPair(inst, ecs4::IsARel(), prefab)) {
        print("FAIL: instance has no (IsA, prefab)\n")
        return 1
    }
    var instHealth : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, inst, instHealth)
    }
    if (instHealth.hp != 10) {
        print("FAIL: prefab Health not copied\n")
        return 1
    }
    if (unsafe(ecs4::ecs4_has_any(type<Secret>, inst))) {
        print("FAIL: dont_inherit component was copied\n")
        return 1
    }
    if (unsafe(ecs4::ecs4_has_any(type<SharedTag>, inst))) {
        print("FAIL: inherit component was copied\n")
        return 1
    }
    var instShared : SharedTag
    if (!ecs4::TryGetInherited(inst, type<SharedTag>, instShared) || instShared.value != 4) {
        print("FAIL: TryGetInherited through IsA\n")
        return 1
    }
    var instScripts <- ecs4::ScriptsOn(inst)
    if (length(instScripts) != 2 || instScripts[0] != ecs4::ecs4_hash(type<PrefabTag>)
        || instScripts[1] != ecs4::ecs4_hash(type<PrefabBody>)) {
        print("FAIL: prefab scripts were not attached to the instance\n")
        return 1
    }
    var instTag = MakeRef(inst, type<PrefabTag>)
    if (instTag.value != 7) {
        print("FAIL: prefab script field {instTag.value}\n")
        return 1
    }
    var instBody = MakeRef(inst, type<PrefabBody>)
    if (instBody.title != "hero" || length(instBody.tags) != 1) {
        print("FAIL: prefab non-POD script field title='{instBody.title}' tags={length(instBody.tags)}\n")
        return 1
    }
    instBody.title := "copy"
    if (prefabBody.title != "hero") {
        print("FAIL: prefab and instance share a non-POD field\n")
        return 1
    }
    var instInv = MakeRef(inst, type<Inventory>)
    if (instInv.note != "pack") {
        print("FAIL: non-POD shared component not copied '{instInv.note}'\n")
        return 1
    }
    var instKids <- ChildrenOf(inst)
    if (length(instKids) != 1 || ParentOf(instKids[0]) != inst) {
        print("FAIL: prefab child subtree\n")
        return 1
    }
    var instChildTransform : Transform
    unsafe {
        ecs4::ecs4_get_into(type<Transform>, instKids[0], instChildTransform)
    }
    if (instChildTransform.position.x != 1.0) {
        print("FAIL: prefab child components\n")
        return 1
    }
    let ownInv = Spawn()
    EnsureInventory(ownInv)
    var ownInvRef = MakeRef(ownInv, type<Inventory>)
    ownInvRef.note := "own"
    ecs4::InheritFrom(ownInv, prefab)
    if (ownInvRef.note != "own") {
        print("FAIL: InheritFrom overwrote an existing non-POD component\n")
        return 1
    }
    let base2 = Spawn()
    ecs4::MarkPrefab(base2)
    unsafe {
        var bh = Health(hp = 33, max_hp = 44)
        ecs4::ecs4_add_any(base2, type<Health>, addr(bh))
    }
    let derived = Spawn()
    ecs4::InheritFrom(derived, base2)
    var derivedHealth : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, derived, derivedHealth)
    }
    if (derivedHealth.hp != 33 || !HasPair(derived, ecs4::IsARel(), base2)) {
        print("FAIL: InheritFrom\n")
        return 1
    }

    // ---- stats ----
    let stats = ecs4::ecs_stats()
    if (stats.alive <= 0 || stats.archetypes <= 0 || stats.pairs <= 0 || stats.bytes <= 0) {
        print("FAIL: ecs_stats alive={stats.alive} archetypes={stats.archetypes} pairs={stats.pairs}\n")
        return 1
    }

    // ---- snapshot/restore keeps the pair registry and the slot map ----
    let snapE = Spawn()
    let snapT = Spawn()
    AddPair(snapE, Likes(), snapT)
    AddChild(snapT, snapE)
    var snap <- ecs4::ecs_snapshot()
    Destroy(snapE)
    if (HasPair(snapT, type<Likes>, snapE) || IsAlive(snapE)) {
        print("FAIL: snapshot mutation did not apply\n")
        return 1
    }
    ecs4::ecs_restore(snap)
    if (!IsAlive(snapE) || !HasPair(snapE, type<Likes>, snapT)) {
        print("FAIL: snapshot restore lost a pair\n")
        return 1
    }
    var snapRows = 0
    ForEachLikes(snapT) $(src) {
        if (src == snapE) {
            snapRows += 1
        }
    }
    if (snapRows != 1) {
        print("FAIL: snapshot pair index was not rebuilt\n")
        return 1
    }
    if (ParentOf(snapE) != snapT) {
        print("FAIL: snapshot restore lost ChildOf\n")
        return 1
    }


    // ---- document writer/reader ----
    let docRoot = Spawn()
    var rootTr = Transform(position = float3(1.0, 2.0, 3.0), rotation = float3(0.0, 0.0, 90.0))
    unsafe {
        ecs4::ecs4_add_any(docRoot, type<Transform>, addr(rootTr))
    }
    let docChild = Spawn()
    AddChild(docRoot, docChild)
    var childHp = Health(hp = 7, max_hp = 9)
    unsafe {
        ecs4::ecs4_add_any(docChild, type<Health>, addr(childHp))
    }
    EnsureInventory(docChild)
    var invRef = MakeRef(docChild, type<Inventory>)
    invRef.items := ["a", "b"]
    invRef.note := "pack"
    AttachDoor(docChild)
    var doorRef = MakeRef(docChild, type<Door>)
    doorRef.open := true
    doorRef.title := "front"
    doorRef.tags := ["x"]
    AddPair(docRoot, Likes(), docChild)
    AddPair(docRoot, Owns(count = 3), docChild)

    var doc <- ecs4_doc::CaptureDocument(docRoot, ecs4_doc::EcsDocKind.Prefab, "doc_test")
    let docText = ecs4_doc::WriteDocument(doc)
    print("---- document ----\n{docText}---- end ----\n")
    var parsedDoc <- ecs4_doc::ParseDocument(docText)
    let parsedText = ecs4_doc::WriteDocument(parsedDoc)
    if (parsedText != docText) {
        print("FAIL: document round-trip changed the text\n--- expected ---\n{docText}\n--- got ---\n{parsedText}\n")
        return 1
    }
    if (parsedDoc.kind != ecs4_doc::EcsDocKind.Prefab || parsedDoc.name != "doc_test") {
        print("FAIL: document header was not preserved\n")
        return 1
    }
    if (length(parsedDoc.nodes) != 2 || length(parsedDoc.relations) != 2) {
        print("FAIL: document nodes={length(parsedDoc.nodes)} relations={length(parsedDoc.relations)}\n")
        return 1
    }
    var docIds <- ecs4_doc::SpawnDocument(parsedDoc)
    if (length(docIds) != 2 || ParentOf(docIds[1]) != docIds[0]) {
        print("FAIL: document hierarchy was not spawned\n")
        return 1
    }
    var docTr : Transform
    unsafe {
        ecs4::ecs4_get_into(type<Transform>, docIds[0], docTr)
    }
    if (docTr.position.x != 1.0 || docTr.position.y != 2.0 || docTr.position.z != 3.0) {
        print("FAIL: document Transform position was not preserved\n")
        return 1
    }
    var docHp : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, docIds[1], docHp)
    }
    if (docHp.hp != 7 || docHp.max_hp != 9) {
        print("FAIL: document Health was not preserved\n")
        return 1
    }
    var docInv = MakeRef(docIds[1], type<Inventory>)
    if (docInv.note != "pack" || length(docInv.items) != 2 || docInv.items[0] != "a") {
        print("FAIL: document non-POD component was not preserved\n")
        return 1
    }
    if (!HasScript(docIds[1], ecs4::ecs4_hash(type<Door>))) {
        print("FAIL: document script block was not attached\n")
        return 1
    }
    var docDoor = MakeRef(docIds[1], type<Door>)
    if (!docDoor.open || docDoor.title != "front" || length(docDoor.tags) != 1) {
        print("FAIL: document script block fields were not preserved\n")
        return 1
    }
    if (!HasPair(docIds[0], type<Likes>, docIds[1])) {
        print("FAIL: document tag relationship was not spawned\n")
        return 1
    }
    var docOwns : Owns
    if (!GetPair(docIds[0], type<Owns>, docIds[1], docOwns) || docOwns.count != 3) {
        print("FAIL: document data relationship was not spawned\n")
        return 1
    }


    // A hand-written document: the parent is listed after its child, indices still resolve.
    var manual = "version: u32 = 1\n"
    manual += "kind: string = \"scene\"\n"
    manual += "nodes: OBJ[] = [\n"
    manual += "  \{ parent: i32 = 1, components: OBJ[] = [ \{ type: string = \"Health\", value: OBJ = \{ hp: i32 = 5, max_hp: i32 = 6 \} \} ], scripts: OBJ[] = [] \},\n"
    manual += "  \{ parent: i32 = -1, components: OBJ[] = [], scripts: OBJ[] = [] \}\n"
    manual += "]\n"
    manual += "relations: OBJ[] = []\n"
    var manualDoc <- ecs4_doc::ParseDocument(manual)
    var manualIds <- ecs4_doc::SpawnDocument(manualDoc)
    if (length(manualIds) != 2 || ParentOf(manualIds[0]) != manualIds[1]) {
        print("FAIL: a parent after its child did not link\n")
        return 1
    }
    var manualHp : Health
    unsafe {
        ecs4::ecs4_get_into(type<Health>, manualIds[0], manualHp)
    }
    if (manualHp.hp != 5 || manualHp.max_hp != 6) {
        print("FAIL: hand-written component was not decoded\n")
        return 1
    }
    print("OK gen {genBefore} -> {ecs4::ecs_entity_generation(eid2)}\n")
    return 0
}
