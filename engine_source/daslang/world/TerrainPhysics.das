options gen2
options relaxed_assign = false

module TerrainPhysics shared public

//! Optional Jolt physics for a Terrain. The component is authored and saved; this module builds
//! a static heightfield from the terrain heightmap, recreates it when the surface or transform
//! changes, and drops it when the component or its terrain disappears. The button on the
//! Terrain component adds this component, so the base terrain only learns about Jolt physics
//! through this separate module.

require math
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/physics/Physics
require tryengine/world/Terrain
require tryResources

[Component]
struct TerrainPhysics {
    //! Friction of the terrain heightfield.
    @min = 0.0
    friction : float = 0.5f
    //! Bounciness of the terrain heightfield.
    @min = 0.0
    @max = 1.0
    restitution : float = 0.0f
}

//! Adds the physics component to the selected Terrain from the Inspector. The body itself is
//! created on the next physics step from the current heightmap and terrain parameters.
[ComponentButton(component = "Terrain", text = "Generate physics")]
def GenerateTerrainPhysics(eid : EntityId) {
    EcsEnsure(eid, type<TerrainPhysics>)
}

def private Quantize(value : float) : uint64 {
    return uint64(int64(round(value * 1024.0f)))
}

def private Mix(h : uint64; value : uint64) : uint64 {
    return (h ^ value) * 1099511628211ul
}

def private SizeKey(h : uint64; value : float2) : uint64 {
    var result = Mix(h, Quantize(value.x))
    return Mix(result, Quantize(value.y))
}

//! Everything that forces a new heightfield body: the sampled surface, its placement and the
//! physical material. The body pose is derived from these values, so a mismatch recreates it.
def private BodySignature(terrain : Terrain; physics : TerrainPhysics; origin : float2; revision : uint64;
                          samples : uint) : uint64 {
    var h = 1469598103934665603ul
    h = Mix(h, terrain.heightmap)
    h = Mix(h, revision)
    h = SizeKey(h, terrain.size)
    h = Mix(h, Quantize(terrain.height_scale))
    h = Mix(h, Quantize(terrain.height_offset))
    h = SizeKey(h, origin)
    h = SizeKey(h, float2(physics.friction, physics.restitution))
    h = Mix(h, uint64(samples))
    return h != 0ul ? h : 1ul
}

def public Sync() {
    // Queries only copy data; the structural changes happen in the loops below.
    var stale_eids : array<EntityId>
    query() $(eid : EntityId; body : PhysicsBody) {
        if (body.handle == 0ul || !Physics::IsHeightFieldBody(body.handle)) {
            return
        }
        if (!EcsHas(eid, type<Terrain>) || !EcsHas(eid, type<TerrainPhysics>)) {
            stale_eids |> push(eid)
        }
    }
    for (eid in stale_eids) {
        Physics::DestroyBodyForEntity(eid)
    }

    var inscope eids : array<EntityId>
    var inscope terrains : array<Terrain>
    var inscope settings : array<TerrainPhysics>
    var inscope origins : array<float2>
    query() $(eid : EntityId; terrain : Terrain; physics : TerrainPhysics) {
        var world := WorldTransform()
        EcsTryGet(eid, type<WorldTransform>, world)
        eids |> push(eid)
        terrains |> push(terrain)
        settings |> push(physics)
        origins |> push(float2(world.position.x, world.position.y))
    }

    for (index in range(length(eids))) {
        let eid = eids[index]
        let terrain = terrains[index]
        let physics = settings[index]
        let origin = origins[index]

        var current : PhysicsBody = PhysicsBody()
        let has_body = EcsTryGet(eid, type<PhysicsBody>, current)
        if (has_body && current.handle != 0ul && !Physics::IsHeightFieldBody(current.handle)) {
            // Another collider owns this entity's single body; do not replace it from here.
            continue
        }
        let heightmap = GetHeightmapPointer(terrain.heightmap)
        if (heightmap == null) {
            if (has_body && current.handle != 0ul && Physics::IsHeightFieldBody(current.handle)) {
                Physics::DestroyBody(current.handle)
            }
            continue
        }

        let width = HeightmapWidth(heightmap)
        let height = HeightmapHeight(heightmap)
        if (width == 0u || height == 0u) {
            continue
        }
        let samples = max(4, int(max(width, height)))
        let signature = BodySignature(terrain, physics, origin, HeightmapRevision(heightmap), uint(samples))
        if (has_body && current.handle != 0ul && current.signature == signature &&
            Physics::IsBodyAlive(current.handle) && Physics::IsHeightFieldBody(current.handle)) {
            continue
        }
        if (has_body && current.handle != 0ul) {
            Physics::DestroyBody(current.handle)
        }

        var heights : array<float>
        heights.resize(samples * samples)
        let inv = float(samples - 1)
        for (row in range(samples)) {
            let v = float(row) / inv
            for (col in range(samples)) {
                let u = float(col) / inv
                heights[row * samples + col] = HeightmapSample(heightmap, u, v)
            }
        }
        let desc = HeightFieldDesc(
            position = float3(origin.x, origin.y, 0.0f), size = terrain.size, height_scale = terrain.height_scale,
            height_offset = terrain.height_offset, samples = uint(samples), friction = physics.friction,
            restitution = physics.restitution, entity = eid)
        let handle = Physics::CreateHeightFieldBody(desc, heights, signature)
        if (handle == 0ul) {
            LogError(LogCategory.Physics, "terrain physics: Jolt did not create a heightfield for entity {Ecs::EcsRaw(eid):d}")
        }
    }
}

[init]
def private init_terrain_physics() {
    Physics::RegisterStepHook(Physics::PhysicsStepHook(name = "TerrainPhysics", run = @() : void { Sync() }))
}
