options gen2
options relaxed_assign = false

module Render shared public

require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Model
require tryengine/world/Terrain
require tryengine/render/Skinning
require tryengine/core/Time
require tryRenderer
require tryResources
require daslib/math_boost

require math

//! Mirrors ScriptPointLight in LightPass.hpp: 24 bytes, no padding, the same stride Slang
//! gives the struct it reads through the BDA pointer. `w` is the authored radius here; the
//! renderer repacks it as `1/r^2` for the shader (see `CollectLight`).
struct PointLightGPU {
    position_radius : float4
    color           : uint      // packed sRGB RGBA8
    intensity       : float
}

var lights : array<PointLightGPU>

[export]
def get_lights() : array<PointLightGPU>? {
    lights.clear()

    query() $(world : WorldTransform; light : PointLight) {
        lights |> push(PointLightGPU(
            position_radius = float4(world.position.x, world.position.y, world.position.z, light.radius),
            color = unsafe(reinterpret<uint>(light.color)),
            intensity = light.intensity
        ))
    }

    return unsafe(addr(lights))
}

//! The scene's sun. `direction` points from the surface toward the light and `direction.w`
//! says whether the scene has one at all; `color` is the packed sRGB RGBA8 word, `intensity`
//! is the radiance multiplier and `cast_shadows` is the ray-query shadow flag. Mirrors
//! DirectionalLightGPU in RenderCommon.hpp: 28 bytes in Slang's natural layout.
[cpp_layout]
struct DirectionalLightC {
    direction    : float4
    color        : uint      // packed sRGB RGBA8
    intensity    : float
    cast_shadows : float
}

//! Mirrors `SceneSettingsData` in RenderCommon.hpp: exposure, the SSAO switch as a 32-bit
//! word, the two SSAO knobs, the sun's cascaded shadow switch and reach, and the bloom switch,
//! intensity and threshold. Nine 32-bit fields, 36 bytes, the size the script side allocates.
struct SceneSettingsC {
    exposure        : float
    ssao            : uint
    ssao_radius     : float
    ssao_intensity  : float
    csm             : uint
    shadow_distance : float
    bloom            : uint
    bloom_intensity  : float
    bloom_threshold  : float
    afterimage       : float
    lens_flare       : float
    volumetric_light : float
}

var scene_settingsC : SceneSettingsC

//! The scene's look for the tonemap pass. The first entity that carries `SceneSettings` wins;
//! a scene without one renders at exposure 1, so an old scene keeps the brightness it had.
//! The name is the C++ contract: `SimpleReturnUnsafe<"GetSceneSettings">` looks it up verbatim,
//! and a snake_case spelling here silently leaves the exposure at its default.
[export]
def GetSceneSettings() : SceneSettingsC? {
    scene_settingsC = SceneSettingsC(exposure = 1.0f, ssao = 1u, ssao_radius = 0.75f, ssao_intensity = 1.0f,
                                     csm = 0u, shadow_distance = 80.0f, bloom = 1u, bloom_intensity = 0.10f,
                                     bloom_threshold = 1.2f, afterimage = 0.0f, lens_flare = 1.0f,
                                     volumetric_light = 1.0f)

    var found = false
    query() $(eid : EntityId; look : SceneSettings) {
        if (found) {
            return
        }
        found = true
        scene_settingsC.exposure = look.exposure
        scene_settingsC.ssao = look.ssao ? 1u : 0u
        scene_settingsC.ssao_radius = look.ssao_radius
        scene_settingsC.ssao_intensity = look.ssao_intensity
        scene_settingsC.csm = look.csm ? 1u : 0u
        scene_settingsC.shadow_distance = look.shadow_distance
        scene_settingsC.bloom = look.bloom ? 1u : 0u
        scene_settingsC.bloom_intensity = look.bloom_intensity
        scene_settingsC.bloom_threshold = look.bloom_threshold
        scene_settingsC.afterimage = look.afterimage
        scene_settingsC.lens_flare = look.lens_flare
        scene_settingsC.volumetric_light = look.volumetric_light
    }

    return unsafe(addr(scene_settingsC))
}

//! Mirrors `SkySettings` in RenderSettings.hpp: atmosphere, weather, night sky, aurora, cloud
//! deck and ice halo. Sixteen floats in the same order; the shaders read the block through a
//! BDA pointer, so the order and the types are the whole contract.
[cpp_layout]
struct SkyC {
    rayleigh       : float
    mie            : float
    mie_anisotropy : float
    overcast       : float
    haze           : float
    stars          : float
    moon           : float
    moon_phase     : float
    aurora         : float
    aurora_speed   : float
    aurora_height  : float
    aurora_scale   : float
    clouds         : float
    cloud_speed    : float
    halo           : float
    time           : float
}

var skyC : SkyC

//! The scene's atmosphere and night sky. The first entity carrying `Sky` wins; without one
//! the clear-sky defaults are returned, so a scene authored before the component keeps a
//! plausible sky. `time` is the root clock, not authored state: the aurora is a view effect
//! and keeps moving while gameplay is paused.
[export]
def GetSkySettings() : SkyC? {
    var clock = 0.0f
    if (root_clock.slot_ >= 0) {
        clock = float(TimeTotal(root_clock))
    }
    skyC = SkyC(rayleigh = 1.6f, mie = 0.5f, mie_anisotropy = 0.76f, overcast = 0.0f, haze = 0.0f,
                stars = 1.0f, moon = 1.0f, moon_phase = 0.5f, aurora = 0.0f, aurora_speed = 0.5f,
                aurora_height = 180.0f, aurora_scale = 1.0f, clouds = 0.55f, cloud_speed = 0.25f,
                halo = 0.85f, time = clock)

    var found = false
    query() $(eid : EntityId; sky : Sky) {
        if (found) {
            return
        }
        found = true
        skyC.rayleigh = sky.rayleigh
        skyC.mie = sky.mie
        skyC.mie_anisotropy = sky.mie_anisotropy
        skyC.overcast = sky.overcast
        skyC.haze = sky.haze
        skyC.stars = sky.stars
        skyC.moon = sky.moon
        skyC.moon_phase = sky.moon_phase
        skyC.aurora = sky.aurora
        skyC.aurora_speed = sky.aurora_speed
        skyC.aurora_height = sky.aurora_height
        skyC.aurora_scale = sky.aurora_scale
        skyC.clouds = sky.clouds
        skyC.cloud_speed = sky.cloud_speed
        skyC.halo = sky.halo
    }

    return unsafe(addr(skyC))
}

var directional_lightC : DirectionalLightC

//! Unit vector from the ground toward the sun at `hours`, on the solar path of `latitude`.
//! Declination is zero (equinox): x is east, y is north and z is up, so the sun rises in the
//! east at 6, stays low in the south at noon and sets in the west at 18. The caller still
//! applies the entity's world rotation, so the whole path can be swung by the gizmo.
def private SunDirection(hours : float; latitude : float) : float3 {
    let hour_angle = (hours - 12.0f) * (PI / 12.0f)
    let phi = radians(clamp(latitude, 0.0f, 89.9f))
    let sin_hour = sin(hour_angle)
    let cos_hour = cos(hour_angle)
    return normalize(float3(-sin_hour, -sin(phi) * cos_hour, cos(phi) * cos_hour))
}

// One directional light per scene: the first entity that carries the component wins and the
// rest are ignored. Without the component the GPU block is all zeros, and both the shading
// and the sky drop the sun term.
[export]
def get_directional_light() : DirectionalLightC? {
    directional_lightC = DirectionalLightC(
        direction = float4(0.0f, 0.0f, 0.0f, 0.0f),
        color = 0u,
        intensity = 0.0f,
        cast_shadows = 0.0f
    )

    var found = false
    query() $(eid : EntityId; light : DirectionalLight) {
        if (found) {
            return
        }
        found = true

        // The authored vector is the heading in the node's local space: the world rotation turns
        // it, so rotating the entity with the gizmo moves the sun and its shadows. An entity
        // without a derived world transform keeps the authored heading.
        var rotation = float4(0.0f, 0.0f, 0.0f, 1.0f)
        var world : WorldTransform = WorldTransform()
        if (EcsTryGet(eid, type<WorldTransform>, world)) {
            rotation = world.rotation
        }

        let authored = light.direction
        let authored_len = length(authored)
        // A zero or near-zero authored direction would make every dot product NaN; fall back
        // to a light straight above the scene.
        var unit = authored_len > 1.0e-6f ? authored / authored_len : float3(0.0f, 0.0f, 1.0f)
        // A time of day replaces the manual heading with the sun's place on the solar path.
        // Sky, shading and shadows all read this one vector, so a low sun cannot light the
        // snow from one side while the sky draws it on the other.
        if (light.time_of_day >= 0.0f) {
            unit = SunDirection(light.time_of_day, light.latitude)
        }
        let dir = quat_mul_vec(rotation, unit)
        directional_lightC.direction = float4(dir.x, dir.y, dir.z, 1.0f)
        directional_lightC.color = unsafe(reinterpret<uint>(light.color))
        directional_lightC.intensity = light.intensity
        directional_lightC.cast_shadows = light.cast_shadows ? 1.0f : 0.0f
    }

    return unsafe(addr(directional_lightC))
}

[cpp_layout]
struct DrawCall{
    matrix : float4x4
    // Where the draw put this object in the previous frame. Motion vectors are the difference
    // between the two: the pose the eye saw, not the previous logical step, which is why it
    // comes from `PrevRenderTransform` and not from `PrevWorldTransform`.
    prev_matrix : float4x4
    mesh_id : TryMesh const?
    material_id : TryMat const?
    entity_id : uint64
    // Skin palette in the skeleton root's frame (null for a rigid mesh). It already carries
    // the model's placement, so a skinned draw uses an identity model matrix.
    palette : float4x4 const?
    // The same palette as the previous frame drew it; null when the rig has no history yet.
    prev_palette : float4x4 const?
    joint_count : uint
    // Bit 0: generated terrain chunk; the opaque pass draws it in its own GPU-time segment.
    flags : uint
}

def private IdentityMatrix() : float4x4 {
    return compose(float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
}

var dcs : array<DrawCall>

def private PushDraw(eid : EntityId; world : WorldTransform; prev : PrevRenderTransform; mesh : TryMesh?;
                     material : TryMat?; mesh_scale : float3; palette : float4x4 const?;
                     prev_palette : float4x4 const?; joint_count : uint) {
    if (mesh == null || material == null) {
        return
    }
    dcs.push(DrawCall(
        mesh_id = mesh,
        material_id = material,
        matrix = joint_count > 0u ? IdentityMatrix() : compose(world.position, world.rotation, world.scale * mesh_scale),
        prev_matrix = joint_count > 0u ? IdentityMatrix()
                                       : compose(prev.position, prev.rotation, prev.scale * mesh_scale),
        entity_id = Ecs::EcsRaw(eid),
        palette = palette,
        prev_palette = prev_palette,
        joint_count = joint_count
    ))
}

[export]
def get_render_obj() : array<DrawCall>? {
    dcs.clear()

    // Only ready pointers are drawn; loading is not this pass's job. `Model` writes the pair
    // when the entity is created, so a draw call here is never half-resolved. The authored
    // `ModelRender` component is required as well: it is what makes the entity an appearance,
    // so dropping it stops the draw even if the runtime pointers are still around.
    //
    // `MeshScale` is optional and read per entity. A second query that excluded it by name
    // would mean two scans of the same archetypes; one archetype-column lookup per drawn
    // entity is cheaper than that split.
    // Skinning runs right here: the joints' world transforms are already composed by the
    // transform pass, and the palette lives for exactly one frame.
    EnsureSkins()
    BuildPalettes()

    query() $(eid : EntityId; world : WorldTransform; model : ModelRender; mesh : MeshRef; material : MaterialRef) {
        var mesh_scale := float3(1.0f, 1.0f, 1.0f)
        var scale_cmp : MeshScale = MeshScale()
        if (EcsTryGet(eid, type<MeshScale>, scale_cmp)) {
            mesh_scale = scale_cmp.scale
        }

        // The pose the previous frame actually drew. An entity that has never been drawn has
        // no history, and motion vectors of zero are the right answer for it: nothing moved.
        var prev_pose := PrevRenderTransform(
            position = world.position,
            rotation = world.rotation,
            scale = world.scale
        )
        EcsTryGet(eid, type<PrevRenderTransform>, prev_pose)

        var binding := SkinBinding()
        if (EcsTryGet(eid, type<SkinBinding>, binding) && binding.joint_count > 0u) {
            let palette = PaletteOf(binding.pose)
            if (palette != null) {
                PushDraw(eid, world, prev_pose, mesh.mesh, material.material, mesh_scale, palette,
                         PrevPaletteOf(binding.pose), binding.joint_count)
                return
            }
        }
        PushDraw(eid, world, prev_pose, mesh.mesh, material.material, mesh_scale, null, null, 0u)
    }

    // Terrain chunks are generated geometry without entities of their own. They join the same
    // list the entity query fills, so the opaque pass, the shadow map and the TLAS all see them;
    // the mesh is already in world space, hence the identity matrix.
    var terrain_draws : array<TerrainDraw>
    Terrain::AppendDraws(terrain_draws)
    for (draw in terrain_draws) {
        if (draw.mesh == null || draw.material == null) {
            continue
        }
        dcs.push(DrawCall(
            matrix = IdentityMatrix(),
            prev_matrix = IdentityMatrix(),
            mesh_id = draw.mesh,
            material_id = draw.material,
            entity_id = draw.entity_id,
            palette = null,
            prev_palette = null,
            joint_count = 0u,
            flags = 1u
        ))
    }

    return unsafe(addr(dcs))
}

[cpp_layout]
struct CameraC {
    view : float4x4
    proj : float4x4
    position : float3
}

var editor_cameraC : CameraC

def private FillCamera(var out : CameraC; world : WorldTransform; camera : Camera; viewport_size : float2) {
    out.position = world.position

    // Вектор взгляда берем по +Y, вектор верха — по +Z
    let forward = quat_mul_vec(world.rotation, float3(0.0f, 1.0f, 0.0f))
    let up      = quat_mul_vec(world.rotation, float3(0.0f, 0.0f, 1.0f))
    let target  = world.position + forward

    out.view = look_at_rh(world.position, target, up)

    let aspect = viewport_size.x / viewport_size.y
    let fov_rad = radians(camera.fov)
    out.proj = perspective_rh_0_to_1(fov_rad, aspect, camera.near_plane, camera.far_plane)
    // FIX: Инвертируем Y для Vulkan NDC (где +Y направлен вниз)
    out.proj[1][1] *= -1.0f
}

[export]
def GetEditorCamera(viewport_size : float2) : CameraC? {
    query() $(world : WorldTransform; camera : Camera; tag : EditorCameraTag) {
        FillCamera(editor_cameraC, world, camera, viewport_size)
    }

    return unsafe(addr(editor_cameraC))
}

var game_cameraC : CameraC

[export]
def GetGameCamera(viewport_size : float2) : CameraC? {
    query() $(eid : EntityId; world : WorldTransform; camera : Camera) {
        // The editor camera is a `Camera` too; it is editor state layered over the game and
        // must not become the game camera during Play.
        if (EcsHas(eid, type<EditorCameraTag>)) {
            return
        }
        FillCamera(game_cameraC, world, camera, viewport_size)
    }

    return unsafe(addr(game_cameraC))
}
