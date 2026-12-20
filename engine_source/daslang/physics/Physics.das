options gen2
options relaxed_assign = false

module Physics shared public

//! Physics facade over the native tryPhysics module.
//!
//! Jolt owns the simulation in C++; this module owns the fixed step and its clock. The game
//! runs the fixed loop with `BeginFixedFrame`/`NextFixedStep`/`EndFixedFrame` and calls
//! `Step` once per tick, so gameplay and the simulation always advance by the same step.
//! The frame delta comes from the physics clock, not from the game's world clock. This module
//! also owns the bridge to the ECS heap: a body remembers the entity it belongs to, and
//! `PhysicsSync` copies the resulting pose back into `Transform` before the world transform
//! pass runs. A virtual character follows the same bridge through `CharacterSync`: a
//! CapsuleCollider + CharacterController pair makes one, and the runtime CharacterBody
//! component carries its handle.

// The live host only exists in the development hosts (the editor, the CLI gate and
// the probes). The game pak is compiled without it, so these modules stay clean of
// live: the guarded require is skipped and @live is just an unused annotation.
require ?live_host live_host
require ?live_host live/live_vars
require math
require tryengine/content/ConfigFormatBoost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/core/Profiling
require tryengine/core/Time
require tryengine/ecs/TransformSystem
require tryengine/ecs/Types
require tryPhysics

//! Fixed simulation step, seconds. The `fixed` gameplay phase and `Step` share it, so a
//! gameplay tick and a simulation tick are always the same length.
let public kFixedStep : float = 1.0f / 60.0f

//! Upper bound for the fixed loop. A long stall must not become an unbounded catch-up
//! spiral: after this many steps the backlog is dropped instead of simulated later.
let private kMaxFixedSteps : int = 8

//! Physics-owned fixed-step accumulator. The game owns the loop and the calls; this struct
//! only keeps the arithmetic. `alpha` is the fraction of a step left after the last tick:
//! 0 right after a step, approaching 1 before the next one.
struct FixedClock {
    accumulator : float = 0.0f
    alpha : float = 0.0f
    steps : int = 0
    //! Zero selects the stall cap; a host's deterministic frame sets the exact tick count.
    max_steps : int = 0
}

def public ResetFixedClock(var clock : FixedClock&) {
    clock.accumulator = 0.0f
    clock.alpha = 0.0f
    clock.steps = 0
    clock.max_steps = 0
}

//! Adds one frame of physics time. Call once per frame, before the fixed loop.
def public BeginFixedFrame(var clock : FixedClock&; dt : float) {
    if (dt > 0.0f) {
        clock.accumulator += dt
    }
    clock.steps = 0
    clock.max_steps = 0
    clock.alpha = clock.accumulator / kFixedStep
}

//! Yields one fixed tick, or false when the accumulator is empty or the catch-up limit is
//! reached. The loop body is the game's: this function only moves the clock.
def public NextFixedStep(var clock : FixedClock&) : bool {
    let limit = clock.max_steps > 0 ? clock.max_steps : kMaxFixedSteps
    if (clock.accumulator < kFixedStep || clock.steps >= limit) {
        return false
    }
    clock.accumulator -= kFixedStep
    clock.steps++
    clock.alpha = clock.accumulator / kFixedStep
    return true
}

//! Drops the backlog after the catch-up limit. Call once per frame after the fixed loop.
def public EndFixedFrame(var clock : FixedClock&) {
    let limit = clock.max_steps > 0 ? clock.max_steps : kMaxFixedSteps
    if (clock.steps >= limit) {
        clock.accumulator = 0.0f
        // A deterministic frame renders the pose of the last tick it just ran.
        clock.alpha = clock.max_steps > 0 ? 1.0f : 0.0f
    }
}

//! Physics' own clock: gameplay time scales and pauses must not change the simulation
//! cadence. It hangs off the engine root and is `@live` for the same reason every clock tag
//! is: a restored tag addresses its slot in the restored clock array.
struct private PhysicsClock : ClockTag {}

var private @live g_physics_clock = PhysicsClock()

var private g_fixed_clock : FixedClock = FixedClock()

def private EnsurePhysicsClock() {
    if (g_physics_clock.slot_ >= 0) {
        return
    }
    // A headless probe runs without the engine root clock; its clock stays unattached and
    // `PhysicsDelta` returns zero instead of asserting.
    if (root_clock.slot_ < 0) {
        return
    }
    TimeAttach(g_physics_clock)
}

def private PhysicsDelta() : float {
    EnsurePhysicsClock()
    if (g_physics_clock.slot_ < 0) {
        return 0.0f
    }
    return TimeDelta(g_physics_clock)
}

var private g_fixed_steps : int = 0

//! A host's deterministic frame: `steps > 0` makes the next frame run exactly that many
//! fixed ticks without reading the physics clock; `0` returns to the clock. A deterministic
//! host sets this per frame; a game leaves it at zero.
def public SetFixedSteps(steps : int) {
    g_fixed_steps = max(0, steps)
}

//! One frame of the shared physics clock with an explicit delta. Gameplay passes the game
//! world clock delta so pause and time scaling stop simulation; `0` selects a host's fixed
//! step override set by `SetFixedSteps`.
def public BeginFixedFrame(dt : float) {
    if (g_fixed_steps > 0) {
        g_fixed_clock.accumulator = float(g_fixed_steps) * kFixedStep
        g_fixed_clock.alpha = 0.0f
        g_fixed_clock.steps = 0
        g_fixed_clock.max_steps = g_fixed_steps
        return
    }
    BeginFixedFrame(g_fixed_clock, dt)
}

//! One frame of the shared physics clock. The game does not pass its world-clock delta:
//! physics advances on its own time, and `Step` uses `kFixedStep`.
def public BeginFixedFrame() {
    BeginFixedFrame(PhysicsDelta())
}

def public NextFixedStep() : bool {
    return NextFixedStep(g_fixed_clock)
}

def public EndFixedFrame() {
    EndFixedFrame(g_fixed_clock)
}

//! How far the renderer is into the next step, `0..1`: the fraction of `kFixedStep` left in the
//! accumulator. This is the blend factor of the render interpolation pass — rendering the
//! current pose (alpha `1`) would put the whole step into one display frame.
def public FixedAlpha() : float {
    return g_fixed_clock.alpha
}

//! Resets the physics fixed clock and attaches the physics clock if the engine root exists.
def public ResetFixedClock() {
    EnsurePhysicsClock()
    ResetFixedClock(g_fixed_clock)
}

enum PhysicsShape {
    Box,
    Sphere,
    Capsule,
    Cylinder,
    Plane
}

enum PhysicsMotion {
    Static,
    Kinematic,
    Dynamic
}

//! One collider description. The C++ default matches this one field for field; changing
//! a field here without changing PhysicsWorld::BodyDesc only changes the script default.
struct PhysicsBodyDesc {
    shape : PhysicsShape = PhysicsShape.Box
    motion : PhysicsMotion = PhysicsMotion.Dynamic
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    //! Half size for Box; half size of the debug grid for Plane.
    half_extents : float3 = float3(0.5f, 0.5f, 0.5f)
    radius : float = 0.5f
    //! Half of the cylindrical part for Capsule; half height for Cylinder.
    half_height : float = 0.5f
    mass : float = 1.0f
    friction : float = 0.5f
    restitution : float = 0.0f
    linear_velocity : float3 = float3(0.0f, 0.0f, 0.0f)
    angular_velocity : float3 = float3(0.0f, 0.0f, 0.0f)
    entity : EntityId = INVALID_ENTITY_ID
    //! Sensor: reports overlaps but never pushes anything. The body is a trigger volume.
    sensor : bool = false
}

//! Static Jolt heightfield. `heights` is a square `samples x samples` grid of normalized
//! 0..1 heights, row-major with row 0 at the minimum Y and column 0 at the minimum X. `position`
//! is the world center of the field on XY; height is `height_offset + height_scale * sample`
//! along Z. Used by TerrainPhysics to build the terrain collider.
struct HeightFieldDesc {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    size : float2 = float2(100.0f, 100.0f)
    height_scale : float = 1.0f
    height_offset : float = 0.0f
    samples : uint = 0u
    friction : float = 0.5f
    restitution : float = 0.0f
    entity : EntityId = INVALID_ENTITY_ID
    sensor : bool = false
}

//! Virtual character: a capsule moved by collision queries, not a rigid body. `position` is
//! the point under the capsule (the feet), not its center, so a character stands on a floor
//! without a manual offset. The controller owns vertical motion: SetCharacterInput takes
//! horizontal velocity only, while gravity, jumping and step/slope handling are applied by
//! Physics::Step on the fixed physics step.
struct CharacterDesc {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    //! Capsule radius.
    radius : float = 0.3f
    //! Half of the cylindrical part, without the two caps.
    half_height : float = 0.6f
    //! Character mass: with it the character presses on the body it stands on.
    mass : float = 70.0f
    //! Maximum force (N) with which the character pushes dynamic bodies while walking.
    max_strength : float = 100.0f
    //! Steepest slope the character still walks on, in degrees.
    max_slope_angle : float = 45.0f
    //! Jump speed along Z, m/s.
    jump_speed : float = 5.0f
    //! Optional ECS owner: its Transform follows the capsule center. The pose is world space;
    //! a child entity's local Transform is composed through its parents when read and written.
    //! One character per entity; creating another for the same entity drops the previous.
    entity : EntityId = INVALID_ENTITY_ID
}

//! Begin-contact event. `body_a` and `body_b` are stable body handles; `entity_a` and
//! `entity_b` map them back to the ECS owners (INVALID_ENTITY_ID for a body created
//! without an entity).
struct PhysicsContact {
    body_a   : uint64
    body_b   : uint64
    point    : float3
    normal   : float3
    depth    : float
    entity_a : EntityId = INVALID_ENTITY_ID
    entity_b : EntityId = INVALID_ENTITY_ID
}

//! Closest hit of one ray. On a miss `hit` is false and `body`, `point`, `normal` and
//! `distance` are zero; `entity` stays INVALID_ENTITY_ID. `body` is the stable body handle,
//! so the caller can push what it shot.
struct RaycastResult {
    hit      : bool = false
    body     : uint64 = 0ul
    entity   : EntityId = INVALID_ENTITY_ID
    point    : float3 = float3(0.0f, 0.0f, 0.0f)
    normal   : float3 = float3(0.0f, 0.0f, 0.0f)
    //! World units from the ray origin.
    distance : float = 0.0f
}

// --- ECS components ---------------------------------------------------------------
//
// Colliders are one component per primitive, so the Inspector shows exactly the fields
// that shape has. An entity with a collider but without RigidBody is a static part of
// the level; RigidBody upgrades it to kinematic or dynamic. Physics owns one body per
// entity, root or child: its pose is the entity's world pose, so a collider on a prefab
// child works through the hierarchy. The component sync creates the body on the first
// Update after the components appear and recreates it when an authored field changes.

[Component]
struct RigidBody {
    //! PhysicsMotion as an int: 0 static, 1 kinematic, 2 dynamic.
    @min = 0
    @max = 2
    motion : int = int(PhysicsMotion.Dynamic)
    @min = 0.001
    mass : float = 1.0f
    @min = 0.0
    friction : float = 0.5f
    @min = 0.0
    @max = 1.0
    restitution : float = 0.0f
    //! Trigger volume: bodies overlap it without being pushed, and Physics::Contacts
    //! reports the pairs. A character is not a body, so it does not produce these events.
    sensor : bool = false
}

[Component]
struct BoxCollider {
    //! Half size on each axis: the full box is twice this.
    half_extents : float3 = float3(0.5f, 0.5f, 0.5f)
}

[Component]
struct SphereCollider {
    @min = 0.001
    radius : float = 0.5f
}

[Component]
struct CapsuleCollider {
    @min = 0.001
    radius : float = 0.5f
    //! Half of the cylindrical part, without the two caps.
    @min = 0.001
    half_height : float = 0.5f
}

[Component]
struct CylinderCollider {
    @min = 0.001
    radius : float = 0.5f
    @min = 0.001
    half_height : float = 0.5f
}

[Component]
struct PlaneCollider {
    //! Half size of the debug grid; the Jolt plane itself is infinite.
    half_extents : float3 = float3(10.0f, 10.0f, 0.0f)
}

//! Runtime bridge to a Jolt body. Declared `transient = true, hidden = true` below: it is
//! not saved, not listed in Add Component, and never authored. `signature` is the shape and
//! material the body was created from; a mismatch means the body is recreated.
[Component(hidden, transient)]
struct PhysicsBody {
    handle    : uint64 = 0ul
    signature : uint64 = 0ul
    managed   : bool = false
}

//! Turns a CapsuleCollider into a virtual Jolt character instead of a rigid body. The capsule
//! supplies the shape and size, this component the controller behavior: gravity, jumping,
//! steps, slopes and pushing dynamic bodies. A RigidBody on the same entity is ignored while
//! CharacterController is present; a character is not a body and does not collide with other
//! characters.
[Component]
struct CharacterController {
    @min = 0.0
    mass : float = 70.0f
    //! Maximum force (N) with which the character pushes dynamic bodies while walking.
    @min = 0.0
    max_strength : float = 100.0f
    //! Steepest slope the character still walks on, in degrees.
    @min = 0.0
    @max = 89.0
    max_slope_angle : float = 45.0f
    //! Jump speed along Z, m/s.
    @min = 0.0
    jump_speed : float = 5.0f
}

//! Runtime bridge to a virtual character. Hidden and transient like PhysicsBody: the component
//! sync creates it from CharacterController + CapsuleCollider. A signature mismatch means the
//! character is recreated.
[Component(hidden, transient)]
struct CharacterBody {
    handle    : uint64 = 0ul
    signature : uint64 = 0ul
}

//! Applies a continuous force and torque to the dynamic body of the entity every fixed step.
//! Meaningful only with a collider and a dynamic RigidBody: a static or kinematic body ignores
//! it, and a character entity has no body to push. The force is frame-rate independent, so
//! leaving the component on accelerates the body until it is removed or set to zero.
[Component]
struct ConstantForce {
    //! Newtons.
    force : float3 = float3(0.0f, 0.0f, 0.0f)
    //! Newton-metres.
    torque : float3 = float3(0.0f, 0.0f, 0.0f)
}

//! The physics component set. Colliders, RigidBody, CharacterController and ConstantForce are
//! one-value structs, so they are [DecsSerializable] and written as one ConfigFormat object;
//! PhysicsBody and CharacterBody are runtime bridges and are transient.

let private SIGNATURE_OFFSET : uint64 = 14695981039346656037ul
let private SIGNATURE_PRIME : uint64 = 1099511628211ul

//! Drops every body and character. Physics belongs to the scene, so a new scene or a new Play
//! session calls this before creating its own. The runtime components are dropped too, so the
//! next `Step` rebuilds both from the authored components.
def Reset() {
    PhysicsClear()
    query() $(eid : EntityId; physicsBody : PhysicsBody) {
        RemovePhysicsBodyComponent(eid)
    }
    query() $(eid : EntityId; characterBody : CharacterBody) {
        RemoveCharacterBodyComponent(eid)
    }
    commit()
}

//! One hook run at the beginning of every fixed step, before physics reconciles bodies. A
//! module owns its own component-to-body bridge through it (TerrainPhysics builds heightfields)
//! without making Physics know about that component.
struct public PhysicsStepHook {
    name : string
    run  : lambda<() : void>
}

var private g_step_hooks : array<PhysicsStepHook>

def public RegisterStepHook(hook : PhysicsStepHook) {
    for (i in range(length(g_step_hooks))) {
        if (g_step_hooks[i].name == hook.name) {
            g_step_hooks[i] = hook
            return
        }
    }
    g_step_hooks |> push(hook)
}

//! One simulation step of `kFixedStep`. The game calls it from the fixed loop after
//! `ControlBody()`, once per tick yielded by `NextFixedStep`. The pass reconciles ECS
//! components into bodies and characters, pushes entity poses into static/kinematic bodies
//! and characters, advances Jolt by exactly one step, then copies the resulting poses back
//! into Transform.
[profile]
def Step() {
    for (hook in g_step_hooks) {
        hook.run()
    }
    ReconcileComponents()
    ReconcileCharacters()
    PhysicsPushPoses()
    CharacterPushPoses()
    ApplyConstantForces()
    PhysicsStep(kFixedStep)
    PhysicsSync()
    CharacterSync()
}

def private FloatBits(value : float) : uint64 {
    return uint64(unsafe(reinterpret<uint>(value)))
}

def private MixSignature(hash : uint64; value : uint64) : uint64 {
    return (hash ^ value) * SIGNATURE_PRIME
}

//! EntityId as one opaque 64-bit key: the low half is the index, the high half is the
//! generation. LLVM JIT cannot lower reinterpret<EntityId, uint64>, so both directions are
//! numeric; the C++ side only compares keys and never decodes them.
def private EntityRaw(eid : EntityId) : uint64 {
    return Ecs::EcsRaw(eid)
}

def private EntityFromRaw(raw : uint64) : EntityId {
    return Ecs::EcsFromRaw(raw)
}

def private MotionFromInt(value : int) : PhysicsMotion {
    if (value == int(PhysicsMotion.Static)) {
        return PhysicsMotion.Static
    }
    if (value == int(PhysicsMotion.Kinematic)) {
        return PhysicsMotion.Kinematic
    }
    return PhysicsMotion.Dynamic
}

//! Everything that forces a new Jolt body: shape, its size, motion and material. The
//! pose is not part of it, so moving a static collider does not recreate the body.
def private BodySignature(desc : PhysicsBodyDesc) : uint64 {
    var hash = SIGNATURE_OFFSET
    hash = MixSignature(hash, uint64(int(desc.shape)))
    hash = MixSignature(hash, uint64(int(desc.motion)))
    hash = MixSignature(hash, FloatBits(desc.half_extents.x))
    hash = MixSignature(hash, FloatBits(desc.half_extents.y))
    hash = MixSignature(hash, FloatBits(desc.half_extents.z))
    hash = MixSignature(hash, FloatBits(desc.radius))
    hash = MixSignature(hash, FloatBits(desc.half_height))
    hash = MixSignature(hash, FloatBits(desc.mass))
    hash = MixSignature(hash, FloatBits(desc.friction))
    hash = MixSignature(hash, FloatBits(desc.restitution))
    hash = MixSignature(hash, desc.sensor ? 1ul : 0ul)
    return hash
}

//! Everything that forces a new character: the capsule size and the controller settings. The
//! pose is not part of it, so moving a character entity does not recreate the character.
def private CharacterSignature(desc : CharacterDesc) : uint64 {
    var hash = SIGNATURE_OFFSET
    hash = MixSignature(hash, FloatBits(desc.radius))
    hash = MixSignature(hash, FloatBits(desc.half_height))
    hash = MixSignature(hash, FloatBits(desc.mass))
    hash = MixSignature(hash, FloatBits(desc.max_strength))
    hash = MixSignature(hash, FloatBits(desc.max_slope_angle))
    hash = MixSignature(hash, FloatBits(desc.jump_speed))
    return hash
}

def private MakeBodyDesc(world : WorldTransform; settings : RigidBody; shape : PhysicsShape;
                         half_extents : float3; radius : float; half_height : float) : PhysicsBodyDesc {
    var desc = PhysicsBodyDesc()
    desc.shape = shape
    desc.motion = MotionFromInt(settings.motion)
    desc.position = world.position
    desc.rotation = world.rotation
    desc.half_extents = half_extents
    desc.radius = radius
    desc.half_height = half_height
    desc.mass = settings.mass
    desc.friction = settings.friction
    desc.restitution = settings.restitution
    desc.sensor = settings.sensor
    return <- desc
}

//! World pose for a physics owner. A root uses its local Transform directly; a child is
//! composed through its ancestors. The local Transform is passed so a root query does not
//! walk a hierarchy of one.
def private PhysicsWorld(eid : EntityId; local : Transform) : WorldTransform {
    if (ParentOf(eid) == ECS_NULL_ENTITY) {
        return MakeWorld(local)
    }
    return WorldTransformOf(eid)
}

// The reconciliation pass runs inside query scopes, where an immediate structural change is
// refused, so the bridge components are queued and applied by one `commit()` at the end.

def private SetPhysicsBodyComponent(eid : EntityId; value : PhysicsBody) {
    Ecs::EcsAdd(eid, value)
}

def private RemovePhysicsBodyComponent(eid : EntityId) {
    Ecs::EcsRemove(eid, type<PhysicsBody>)
}

def private SetCharacterBodyComponent(eid : EntityId; value : CharacterBody) {
    Ecs::EcsAdd(eid, value)
}

def private RemoveCharacterBodyComponent(eid : EntityId) {
    Ecs::EcsRemove(eid, type<CharacterBody>)
}

//! Builds the character description from the authored components at the entity's world pose.
//! The entity Transform (composed through its parents) is the capsule center, like a body's;
//! CharacterDesc::position is the feet.
def private MakeCharacterDesc(world : WorldTransform; settings : CharacterController;
                              capsule : CapsuleCollider) : CharacterDesc {
    var desc = CharacterDesc()
    desc.position = world.position - float3(0.0f, 0.0f, capsule.radius + capsule.half_height)
    desc.rotation = world.rotation
    desc.radius = capsule.radius
    desc.half_height = capsule.half_height
    desc.mass = settings.mass
    desc.max_strength = settings.max_strength
    desc.max_slope_angle = settings.max_slope_angle
    desc.jump_speed = settings.jump_speed
    return <- desc
}

//! Brings one character entity in line with its components. Called from inside a query, so
//! component changes are only queued; ReconcileCharacters commits after all queries.
def private EnsureCharacterForCollider(eid : EntityId; desc : CharacterDesc) : bool {
    let signature = CharacterSignature(desc)
    var current : CharacterBody = CharacterBody()
    EcsTryGet(eid, type<CharacterBody>, current)

    if (current.handle != 0ul && current.signature == signature && PhysicsIsCharacterAlive(current.handle)) {
        return false
    }

    if (current.handle != 0ul) {
        PhysicsDestroyCharacter(current.handle)
    }

    var owned = desc
    owned.entity = eid
    let handle = CreateCharacter(owned)
    if (handle == 0ul) {
        if (current.handle != 0ul) {
            RemoveCharacterBodyComponent(eid)
            return true
        }
        return false
    }
    SetCharacterBodyComponent(eid, CharacterBody(handle = handle, signature = signature))
    return true
}

//! Brings one collider entity in line with its components. Called from inside a query, so
//! component changes are only queued; ReconcileComponents commits after all queries.
def private EnsureBodyForCollider(eid : EntityId; desc : PhysicsBodyDesc) : bool {
    let signature = BodySignature(desc)
    var current : PhysicsBody = PhysicsBody()
    EcsTryGet(eid, type<PhysicsBody>, current)

    if (current.handle != 0ul && current.managed && current.signature == signature &&
        PhysicsIsBodyAlive(current.handle)) {
        return false
    }

    if (current.handle != 0ul) {
        PhysicsDestroyBody(current.handle)
    }

    var owned = desc
    owned.entity = eid
    let body = CreateNativeBody(owned)
    if (body == 0ul) {
        if (current.handle != 0ul) {
            RemovePhysicsBodyComponent(eid)
            return true
        }
        return false
    }
    SetPhysicsBodyComponent(eid, PhysicsBody(handle = body, signature = signature, managed = true))
    return true
}

//! A collider without a RigidBody is a static part of the level.
def private ColliderSettings(eid : EntityId) : RigidBody {
    var settings : RigidBody = RigidBody(motion = int(PhysicsMotion.Static))
    EcsTryGet(eid, type<RigidBody>, settings)
    return <- settings
}

//! Reconciles the ECS components into Jolt bodies. The five collider queries are ordered by
//! priority and every lower-priority one excludes entities that carry a higher-priority
//! collider, so an entity is handled exactly once; a collider without RigidBody is static.
[profile]
def private ReconcileComponents() {
    var changed = false

    query() $(eid : EntityId; transform : Transform; boxCollider : BoxCollider) {
        REQUIRE_NOT(CharacterController)
        let world = PhysicsWorld(eid, transform)
        let desc = MakeBodyDesc(world, ColliderSettings(eid), PhysicsShape.Box,
                                boxCollider.half_extents, 0.0f, 0.0f)
        if (EnsureBodyForCollider(eid, desc)) {
            changed = true
        }
    }

    query() $(eid : EntityId; transform : Transform; sphereCollider : SphereCollider) {
        REQUIRE_NOT(BoxCollider, CharacterController)
        let world = PhysicsWorld(eid, transform)
        let desc = MakeBodyDesc(world, ColliderSettings(eid), PhysicsShape.Sphere,
                                float3(0.0f, 0.0f, 0.0f), sphereCollider.radius, 0.0f)
        if (EnsureBodyForCollider(eid, desc)) {
            changed = true
        }
    }

    query() $(eid : EntityId; transform : Transform; capsuleCollider : CapsuleCollider) {
        REQUIRE_NOT(BoxCollider, SphereCollider, CharacterController)
        let world = PhysicsWorld(eid, transform)
        let desc = MakeBodyDesc(world, ColliderSettings(eid), PhysicsShape.Capsule,
                                float3(0.0f, 0.0f, 0.0f), capsuleCollider.radius, capsuleCollider.half_height)
        if (EnsureBodyForCollider(eid, desc)) {
            changed = true
        }
    }

    query() $(eid : EntityId; transform : Transform; cylinderCollider : CylinderCollider) {
        REQUIRE_NOT(BoxCollider, SphereCollider, CapsuleCollider, CharacterController)
        let world = PhysicsWorld(eid, transform)
        let desc = MakeBodyDesc(world, ColliderSettings(eid), PhysicsShape.Cylinder,
                                float3(0.0f, 0.0f, 0.0f), cylinderCollider.radius, cylinderCollider.half_height)
        if (EnsureBodyForCollider(eid, desc)) {
            changed = true
        }
    }

    query() $(eid : EntityId; transform : Transform; planeCollider : PlaneCollider) {
        REQUIRE_NOT(BoxCollider, SphereCollider, CapsuleCollider, CylinderCollider, CharacterController)
        let world = PhysicsWorld(eid, transform)
        let desc = MakeBodyDesc(world, ColliderSettings(eid), PhysicsShape.Plane,
                                planeCollider.half_extents, 0.0f, 0.0f)
        if (EnsureBodyForCollider(eid, desc)) {
            changed = true
        }
    }

    // An entity that became a character drops the body it had before. The collider queries
    // skip character entities, so this is the only place that removes such a body.
    query() $(eid : EntityId; physicsBody : PhysicsBody; characterController : CharacterController) {
        if (physicsBody.handle != 0ul) {
            PhysicsDestroyBody(physicsBody.handle)
        }
        RemovePhysicsBodyComponent(eid)
        changed = true
    }

    // Managed bodies whose entity lost every collider. Manual bodies (managed = false) are
    // left alone: they belong to the caller who created them.
    query() $(eid : EntityId; physicsBody : PhysicsBody) {
        REQUIRE_NOT(BoxCollider, SphereCollider, CapsuleCollider, CylinderCollider, PlaneCollider)
        if (!physicsBody.managed) {
            return
        }
        PhysicsDestroyBody(physicsBody.handle)
        RemovePhysicsBodyComponent(eid)
        changed = true
    }

    // commit() applies the whole structural queue, not only physics ones; avoid flushing
    // unrelated script work on frames where no body lifecycle changed.
    if (changed) {
        commit()
    }
}

//! Reconciles CapsuleCollider + CharacterController into Jolt characters. A capsule without
//! the controller stays a rigid body (or a static collider); the controller without a capsule
//! does nothing. The body queries skip character entities, so an entity is one or the other.
[profile]
def private ReconcileCharacters() {
    var changed = false

    query() $(eid : EntityId; transform : Transform; capsuleCollider : CapsuleCollider;
              characterController : CharacterController) {
        let world = PhysicsWorld(eid, transform)
        let desc = MakeCharacterDesc(world, characterController, capsuleCollider)
        if (EnsureCharacterForCollider(eid, desc)) {
            changed = true
        }
    }

    // A character whose capsule or controller is gone.
    query() $(eid : EntityId; characterBody : CharacterBody) {
        if (EcsHas(eid, type<CapsuleCollider>) && EcsHas(eid, type<CharacterController>)) {
            return
        }
        PhysicsDestroyCharacter(characterBody.handle)
        RemoveCharacterBodyComponent(eid)
        changed = true
    }

    if (changed) {
        commit()
    }
}

def private SamePosePosition(a : float3; b : float3) : bool {
    return abs(a.x - b.x) <= 1e-4f && abs(a.y - b.y) <= 1e-4f && abs(a.z - b.z) <= 1e-4f
}

def private SamePoseRotation(a : float4; b : float4) : bool {
    let dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
    return abs(dot) >= 1.0f - 1e-4f
}

//! Bodies follow their entity's world pose. Static and kinematic bodies always do: the
//! Inspector can move a level collider and a moving platform needs its new pose before the
//! step. A managed dynamic body is pushed only when the world pose differs from the pose
//! PhysicsSync last wrote, which is exactly the gizmo/Inspector edit case; otherwise Jolt
//! owns it. Pushes entity poses into static and kinematic bodies, and detects a body whose
//! owner is gone: a deleted entity has no PhysicsBody component anymore, and a removed
//! component is the supported way to drop a body. Orphans are collected first because
//! BodyAt is dense.
[profile]
def private PhysicsPushPoses() {
    var orphans : array<uint64>
    let count = PhysicsBodyCount()
    for (i in range(count)) {
        let body = PhysicsBodyAt(i)
        if (body == 0ul) {
            continue
        }
        let entity = PhysicsBodyEntity(body)
        if (entity == 0ul) {
            continue
        }
        let eid = EntityFromRaw(entity)
        if (!Ecs::EcsIsAlive(eid)) {
            orphans |> push(body)
            continue
        }
        let dynamic = PhysicsBodyMotion(body) == int(PhysicsMotion.Dynamic)
        var physicsBody : PhysicsBody = PhysicsBody()
        EcsTryGet(eid, type<PhysicsBody>, physicsBody)
        if (physicsBody.handle != body) {
            orphans |> push(body)
            continue
        }
        let managed = physicsBody.managed
        if (PhysicsBodyIsHeightField(body)) {
            continue
        }
        if (!EcsHas(eid, type<Transform>)) {
            continue
        }
        let world = WorldTransformOf(eid)
        if (!dynamic) {
            PhysicsSetBodyTransform(body, world.position, world.rotation)
        } elif (managed) {
            let body_position = PhysicsGetBodyPosition(body)
            let body_rotation = PhysicsGetBodyRotation(body)
            if (!SamePosePosition(world.position, body_position) ||
                !SamePoseRotation(world.rotation, body_rotation)) {
                PhysicsSetBodyTransform(body, world.position, world.rotation)
                PhysicsSetLinearVelocity(body, float3(0.0f, 0.0f, 0.0f))
                PhysicsSetAngularVelocity(body, float3(0.0f, 0.0f, 0.0f))
            }
        }
    }
    for (body in orphans) {
        PhysicsDestroyBody(body)
    }
}

//! Character entities follow their world pose the same way dynamic bodies do: a difference
//! between the entity pose and the character pose is an Inspector/gizmo edit, so the character
//! is teleported there. The entity's world Transform is the capsule center; the character API
//! takes the feet. An untouched character has equal poses, because CharacterSync wrote the
//! Transform.
[profile]
def private CharacterPushPoses() {
    query() $(eid : EntityId; transform : Transform; characterController : CharacterController;
              capsuleCollider : CapsuleCollider; characterBody : CharacterBody) {
        let handle = characterBody.handle
        if (handle != 0ul && PhysicsIsCharacterAlive(handle)) {
            let world = PhysicsWorld(eid, transform)
            let center = PhysicsGetCharacterCenter(handle)
            let rotation = PhysicsGetCharacterRotation(handle)
            if (!SamePosePosition(world.position, center) || !SamePoseRotation(world.rotation, rotation)) {
                let feet = world.position - float3(0.0f, 0.0f, capsuleCollider.radius + capsuleCollider.half_height)
                PhysicsSetCharacterPosition(handle, feet)
                PhysicsSetCharacterRotation(handle, world.rotation)
            }
        }
    }
}

//! ConstantForce is applied on every physics tick, just before the step that consumes it.
//! A static or kinematic body ignores the force; a character has no body component to match.
[profile]
def private ApplyConstantForces() {
    query() $(constantForce : ConstantForce; physicsBody : PhysicsBody) {
        if (physicsBody.handle != 0ul) {
            if (length(constantForce.force) > 0.0f) {
                PhysicsApplyForce(physicsBody.handle, constantForce.force)
            }
            if (length(constantForce.torque) > 0.0f) {
                PhysicsApplyTorque(physicsBody.handle, constantForce.torque)
            }
        }
    }
}

def private PhysicsSync() {
    let count = PhysicsBodyCount()
    for (i in range(count)) {
        let body = PhysicsBodyAt(i)
        if (body == 0ul || PhysicsBodyMotion(body) == int(PhysicsMotion.Static)) {
            continue
        }
        let entity = PhysicsBodyEntity(body)
        if (entity == 0ul) {
            continue
        }
        let eid = EntityFromRaw(entity)
        if (!Ecs::EcsIsAlive(eid)) {
            continue
        }
        let position = PhysicsGetBodyPosition(body)
        let rotation = PhysicsGetBodyRotation(body)
        if (!EcsHas(eid, type<Transform>)) {
            continue
        }
        SetEntityWorldPose(eid, WorldTransform(position = position, rotation = rotation))
    }
}

//! Copies each character's capsule center into the Transform of the entity it was created
//! for, composing the world pose back into the local space of a child. A character without
//! an entity belongs to the caller and is left alone. Characters whose entity is gone are
//! dropped here, the same way PhysicsPushPoses prunes bodies.
def private CharacterSync() {
    var orphans : array<uint64>
    let count = PhysicsCharacterCount()
    for (i in range(count)) {
        let character = PhysicsCharacterAt(i)
        if (character == 0ul) {
            continue
        }
        let entity = PhysicsCharacterEntity(character)
        if (entity == 0ul) {
            continue
        }
        let eid = EntityFromRaw(entity)
        if (!Ecs::EcsIsAlive(eid)) {
            orphans |> push(character)
            continue
        }
        let center = PhysicsGetCharacterCenter(character)
        let rotation = PhysicsGetCharacterRotation(character)
        if (!EcsHas(eid, type<Transform>)) {
            continue
        }
        SetEntityWorldPose(eid, WorldTransform(position = center, rotation = rotation))
    }
    for (character in orphans) {
        PhysicsDestroyCharacter(character)
    }
}

def private CreateNativeBody(desc : PhysicsBodyDesc) : uint64 {
    // A computed argument must land in a local first: passing a complex expression straight
    // to a native call makes the simulator build a bad call node (daslang 0.6.5, reproduced
    // with tryPhysics). An unset entity is zero for C++, not the INVALID_ENTITY_ID sentinel.
    var entity = 0ul
    if (desc.entity != INVALID_ENTITY_ID) {
        entity = EntityRaw(desc.entity)
    }
    return PhysicsCreateBody(
        int(desc.shape),
        int(desc.motion),
        desc.position,
        desc.rotation,
        desc.half_extents,
        desc.radius,
        desc.half_height,
        desc.mass,
        desc.friction,
        desc.restitution,
        desc.linear_velocity,
        desc.angular_velocity,
        entity,
        desc.sensor
    )
}

//! Creates a body and returns a stable handle (0 when Jolt rejected it). With an entity it
//! also records a manual PhysicsBody component, so FindBody and the prune pass can see it.
//! Commits pending DECS actions: call it from gameplay, not from inside a query.
def CreateBody(desc : PhysicsBodyDesc) : uint64 {
    if (desc.entity != INVALID_ENTITY_ID) {
        let existing = FindBody(desc.entity)
        if (existing != 0ul) {
            DestroyBody(existing)
        }
    }

    let body = CreateNativeBody(desc)
    if (body != 0ul && desc.entity != INVALID_ENTITY_ID && Ecs::EcsIsAlive(desc.entity)) {
        SetPhysicsBodyComponent(desc.entity, PhysicsBody(handle = body, signature = 0ul, managed = false))
        commit()
    }
    return body
}

//! Creates a body and remembers `eid` as its owner. Prefer collider components: a body
//! created here is not managed by the component sync and is replaced if the entity later
//! gets a collider component.
def CreateBodyForEntity(desc : PhysicsBodyDesc; eid : EntityId) : uint64 {
    var owned = desc
    owned.entity = eid
    return CreateBody(owned)
}

//! Creates a static heightfield body from a square sample grid and remembers `desc.entity` as
//! its owner. `signature` is stored on the PhysicsBody bridge; the caller (TerrainPhysics) uses
//! it to recreate the body when the surface changes. The heightfield pose is owned by its data,
//! not by the entity Transform, and PhysicsPushPoses leaves it alone.
def CreateHeightFieldBody(desc : HeightFieldDesc; heights : array<float>; signature : uint64 = 0ul) : uint64 {
    if (desc.entity != INVALID_ENTITY_ID) {
        let existing = FindBody(desc.entity)
        if (existing != 0ul) {
            DestroyBody(existing)
        }
    }
    var entity = 0ul
    if (desc.entity != INVALID_ENTITY_ID) {
        entity = EntityRaw(desc.entity)
    }
    let body = PhysicsCreateHeightField(desc.samples, heights, desc.position, desc.size, desc.height_scale,
                                         desc.height_offset, desc.friction, desc.restitution, entity, desc.sensor)
    if (body != 0ul && desc.entity != INVALID_ENTITY_ID && Ecs::EcsIsAlive(desc.entity)) {
        SetPhysicsBodyComponent(desc.entity, PhysicsBody(handle = body, signature = signature, managed = false))
        commit()
    }
    return body
}

//! Destroys a body and drops the matching PhysicsBody component. Commits pending DECS
//! actions: call it from gameplay, not from inside a query.
def DestroyBody(body : uint64) {
    let entity = PhysicsBodyEntity(body)
    if (entity != 0ul) {
        let eid = EntityFromRaw(entity)
        if (Ecs::EcsIsAlive(eid)) {
            var current : PhysicsBody = PhysicsBody()
    EcsTryGet(eid, type<PhysicsBody>, current)
            if (current.handle == body) {
                RemovePhysicsBodyComponent(eid)
                commit()
            }
        }
    }
    PhysicsDestroyBody(body)
}

//! Destroys the body owned by `eid`, if any.
def DestroyBodyForEntity(eid : EntityId) {
    let body = FindBody(eid)
    if (body != 0ul) {
        DestroyBody(body)
    }
}

//! True when the body was created by `CreateHeightFieldBody`. The physics bridge uses it to
//! keep the terrain pose out of the entity Transform sync and to find terrain bodies on cleanup.
def IsHeightFieldBody(body : uint64) : bool {
    return PhysicsBodyIsHeightField(body)
}

// --- Character controller ---------------------------------------------------------

//! Creates a virtual character and returns a stable handle (0 when Jolt rejected it). A
//! character is not a rigid body: other bodies do not see it, but it collides with the
//! world, climbs steps, slides on slopes and pushes dynamic bodies aside. Characters do not
//! collide with each other, and there is one character per entity. It moves by
//! `Physics::Step`; pausing the game simply stops calling that. Physics::Reset drops
//! every body and character at once.
def CreateCharacter(desc : CharacterDesc) : uint64 {
    var entity = 0ul
    if (desc.entity != INVALID_ENTITY_ID) {
        entity = EntityRaw(desc.entity)
    }
    return PhysicsCreateCharacter(desc.position, desc.rotation, desc.radius, desc.half_height,
                                  desc.mass, desc.max_strength, desc.max_slope_angle, desc.jump_speed,
                                  entity)
}

def DestroyCharacter(character : uint64) {
    PhysicsDestroyCharacter(character)
}

def IsCharacterAlive(character : uint64) : bool {
    return PhysicsIsCharacterAlive(character)
}

//! Horizontal intent in world m/s (Z is ignored) plus a latched jump request. The fixed
//! loop calls it once per fixed tick: the velocity stays in effect until the next call, and
//! `Physics::Step` applies gravity, jumping, step climbing and slope sliding.
def SetCharacterInput(character : uint64; velocity : float3; jump : bool = false) {
    PhysicsSetCharacterInput(character, velocity, jump)
}

//! Position of the feet, the same point CharacterDesc::position sets.
def GetCharacterPosition(character : uint64) : float3 {
    return PhysicsGetCharacterPosition(character)
}

//! Capsule center: the pose written into an entity Transform when the character has one.
def GetCharacterCenter(character : uint64) : float3 {
    return PhysicsGetCharacterCenter(character)
}

def GetCharacterRotation(character : uint64) : float4 {
    return PhysicsGetCharacterRotation(character)
}

//! Actual velocity after the last step, including gravity and the ground's motion.
def GetCharacterVelocity(character : uint64) : float3 {
    return PhysicsGetCharacterVelocity(character)
}

//! True while the character stands on a walkable surface and can jump.
def IsCharacterGrounded(character : uint64) : bool {
    return PhysicsIsCharacterGrounded(character)
}

//! Teleports the character and drops its accumulated velocity, so it does not continue moving
//! from the old point.
def SetCharacterPosition(character : uint64; position : float3) {
    PhysicsSetCharacterPosition(character, position)
}

def SetCharacterRotation(character : uint64; rotation : float4) {
    PhysicsSetCharacterRotation(character, rotation)
}

// --- Component helpers ------------------------------------------------------------
//
// They only edit the ECS; the body appears on the next Physics::Step. A collider
// alone is static, so the common pair is AddBoxCollider followed by AddRigidBody.

def AddRigidBody(eid : EntityId; motion : PhysicsMotion = PhysicsMotion.Dynamic; mass : float = 1.0f;
                 friction : float = 0.5f; restitution : float = 0.0f; sensor : bool = false) {
    EcsSet(eid, RigidBody(motion = int(motion), mass = mass, friction = friction,
                          restitution = restitution, sensor = sensor))
}

def AddBoxCollider(eid : EntityId; half_extents : float3) {
    EcsSet(eid, BoxCollider(half_extents = half_extents))
}

def AddSphereCollider(eid : EntityId; radius : float) {
    EcsSet(eid, SphereCollider(radius = radius))
}

def AddCapsuleCollider(eid : EntityId; radius : float; half_height : float) {
    EcsSet(eid, CapsuleCollider(radius = radius, half_height = half_height))
}

def AddCylinderCollider(eid : EntityId; radius : float; half_height : float) {
    EcsSet(eid, CylinderCollider(radius = radius, half_height = half_height))
}

def AddPlaneCollider(eid : EntityId; half_extents : float3 = float3(10.0f, 10.0f, 0.0f)) {
    EcsSet(eid, PlaneCollider(half_extents = half_extents))
}

def IsBodyAlive(body : uint64) : bool {
    return PhysicsIsBodyAlive(body)
}

def FindBody(eid : EntityId) : uint64 {
    return EcsGet(eid, type<PhysicsBody>).handle
}

//! Body handle of an entity, 0 when it has no body bridge yet. `Raycast` accepts a missing
//! body as "ignore nothing", so a shooter without a collider does not panic.
def private BodyHandleOf(eid : EntityId) : uint64 {
    if (eid == INVALID_ENTITY_ID) {
        return 0ul
    }
    var bridge : PhysicsBody = PhysicsBody()
    if (!EcsTryGet(eid, type<PhysicsBody>, bridge)) {
        return 0ul
    }
    return bridge.handle
}

def private EntityFromBody(body : uint64) : EntityId {
    if (body == 0ul) {
        return INVALID_ENTITY_ID
    }
    let entity = PhysicsBodyEntity(body)
    if (entity == 0ul) {
        return INVALID_ENTITY_ID
    }
    return EntityFromRaw(entity)
}

def BodyEntity(body : uint64) : EntityId {
    return EntityFromRaw(PhysicsBodyEntity(body))
}

def GetBodyPosition(body : uint64) : float3 {
    return PhysicsGetBodyPosition(body)
}

def GetBodyRotation(body : uint64) : float4 {
    return PhysicsGetBodyRotation(body)
}

def SetBodyPosition(body : uint64; position : float3) {
    PhysicsSetBodyPosition(body, position)
}

def SetBodyRotation(body : uint64; rotation : float4) {
    PhysicsSetBodyRotation(body, rotation)
}

def SetBodyTransform(body : uint64; position : float3; rotation : float4) {
    PhysicsSetBodyTransform(body, position, rotation)
}

def GetLinearVelocity(body : uint64) : float3 {
    return PhysicsGetLinearVelocity(body)
}

def SetLinearVelocity(body : uint64; velocity : float3) {
    PhysicsSetLinearVelocity(body, velocity)
}

def GetAngularVelocity(body : uint64) : float3 {
    return PhysicsGetAngularVelocity(body)
}

def SetAngularVelocity(body : uint64; velocity : float3) {
    PhysicsSetAngularVelocity(body, velocity)
}

def ApplyImpulse(body : uint64; impulse : float3) {
    PhysicsApplyImpulse(body, impulse)
}

def ApplyImpulseAt(body : uint64; impulse : float3; point : float3) {
    PhysicsApplyImpulseAt(body, impulse, point)
}

//! Applies a force (N) to the body's center of mass for one fixed step: the next physics
//! step turns it into an impulse F * dt, so acceleration does not depend on the frame rate
//! and calls made in the same fixed tick add up. Call it every fixed step while the force
//! acts; a one-shot push is ApplyImpulse. Only dynamic bodies accept force.
def ApplyForce(body : uint64; force : float3) {
    PhysicsApplyForce(body, force)
}

//! ApplyForce at a world-space point: the offset from the center of mass adds torque.
def ApplyForceAt(body : uint64; force : float3; point : float3) {
    PhysicsApplyForceAt(body, force, point)
}

//! Applies torque (N*m) for one fixed step, the same way ApplyForce does; call it every
//! fixed step while the torque acts.
def ApplyTorque(body : uint64; torque : float3) {
    PhysicsApplyTorque(body, torque)
}

def SetMotionType(body : uint64; motion : PhysicsMotion) {
    PhysicsSetMotionType(body, int(motion))
}

def GetBodyMotion(body : uint64) : PhysicsMotion {
    let motion = PhysicsBodyMotion(body)
    if (motion == int(PhysicsMotion.Kinematic)) {
        return PhysicsMotion.Kinematic
    }
    if (motion == int(PhysicsMotion.Dynamic)) {
        return PhysicsMotion.Dynamic
    }
    return PhysicsMotion.Static
}

def SetGravity(gravity : float3) {
    PhysicsSetGravity(gravity)
}

def GetGravity() : float3 {
    return PhysicsGetGravity()
}

def SetDebugDraw(enabled : bool) {
    PhysicsSetDebugDraw(enabled)
}

def IsDebugDraw() : bool {
    return PhysicsDebugDraw()
}

//! Begin-contact events of the last step, deduplicated by body pair. The entity fields
//! let gameplay react without keeping a body-handle table of its own.
def Contacts() : array<PhysicsContact> {
    var contacts : array<PhysicsContact>
    for (i in range(PhysicsContactCount())) {
        let body_a = PhysicsContactBodyA(i)
        let body_b = PhysicsContactBodyB(i)
        contacts |> push(PhysicsContact(
            body_a = body_a,
            body_b = body_b,
            point = PhysicsContactPoint(i),
            normal = PhysicsContactNormal(i),
            depth = PhysicsContactDepth(i),
            entity_a = EntityFromBody(body_a),
            entity_b = EntityFromBody(body_b)
        ))
    }
    return <- contacts
}

//! Closest hit of one ray. `direction` does not need to be normalized: the ray is
//! `max_distance` long along it. Sensors (trigger volumes) are skipped unless `hit_sensors`
//! is true, and `ignore` drops the collider body of that entity, which is what a shooter
//! wants for its own body. A virtual character is not a rigid body, so a ray never hits one.
def Raycast(origin : float3; direction : float3; max_distance : float = 1000.0f;
            ignore : EntityId = INVALID_ENTITY_ID; hit_sensors : bool = false) : RaycastResult {
    var raw = RaycastHit()
    PhysicsRaycast(origin, direction, max_distance, BodyHandleOf(ignore), hit_sensors, raw)
    var entity = INVALID_ENTITY_ID
    if (raw.entity != 0ul) {
        entity = EntityFromRaw(raw.entity)
    }
    return <- RaycastResult(
        hit = raw.hit,
        body = raw.body,
        entity = entity,
        point = raw.point,
        normal = raw.normal,
        distance = raw.distance
    )
}
