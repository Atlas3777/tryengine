options gen2
options relaxed_assign = false

module Types shared public

//! The engine component set.
//!
//! A component is a struct, and the struct *is* the identity: there is no component name to
//! keep in step with a type, and `%ecs("name", type<T>)` is gone. `[Component]` turns a
//! struct into a component and generates everything the layers above need (template helpers,
//! text I/O, the Inspector catalog entry). `[Script]` turns a struct into a gameplay script
//! whose data fields become components of their own (`Door__open`, ...).
//!
//! Everything is saved and shown unless it says otherwise:
//!  * `hidden` — the Inspector does not draw it and "Add component" does not list it;
//!  * `transient` — scenes and prefabs neither write nor read it.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

// Authored appearance of one entity. `mesh` is the imported mesh guide per primitive;
// `material` is an optional override to an authoritative `.mat`, addressed by the uid from
// its sidecar — a derived (imported) material is reached through its mesh artifact default,
// never addressed from authored content. 0 means "the material the mesh artifact carries by
// default".
// The pair of pointers a draw call needs lives in the runtime-only `mesh`/`material`
// components, resolved once at entity creation — the frame loop never loads anything.
[Component]
struct ModelRender {
    // Imported meshes live in the game asset tree; the editor's own tool meshes live in
    // `editor/assets/meshes` and the picker offers both domains for `.mesh`.
    @asset = "game:mesh"
    mesh     : uint64 = 0ul
    @asset = "data:mat"
    material : uint64 = 0ul
}

// Authored mesh scale, applied by the renderer on top of Transform.scale. The mesh keeps its
// authored geometry and the transform keeps the object pose, so a tool can size a primitive
// without turning the authoring size into a transform scale. 1,1,1 is the mesh as imported.
// ProBuilder stores box dimensions here (its mesh is a unit cube, so the scale is metres).
[Component]
struct MeshScale {
    scale : float3 = float3(1.0f, 1.0f, 1.0f)
}

//! One joint of a skin. The glTF importer writes it on every node named by `skin.joints`,
//! `index` being the position in that list — the number a vertex's `JOINTS_0` points at. A
//! joint is an ordinary entity: it has a `Transform`, a `ChildOf` parent and, once skinned
//! meshes land, a world transform the skinning pass reads.
[Component(hidden)]
struct Joint {
    index : uint = 0
}

//! A mesh deformed by a skin. `joint_count` is the size of the skeleton it belongs to; the
//! joint entities are the `Joint` nodes under the nearest `Skeleton` ancestor of the model
//! root, so nothing else has to be recorded.
[Component(hidden)]
struct SkinnedMesh {
    joint_count : uint = 0
}

//! Root of a skeleton. Marks the entity a skinned mesh's joints live under, so several
//! characters in one scene do not see each other's joints.
[Component(hidden)]
struct Skeleton {
    joint_count : uint = 0
    //! Runtime artifact with every clip of the model (`Anim` owns the format), zero when the
    //! source had no animation. The rig reads it by this id, so a scene needs no per-clip
    //! references and the artifact travels in the bundle pak like a mesh.
    clips       : uint64 = 0ul
    clip_count  : uint = 0
}

// Authored local transform. The derived world transform is a separate type on purpose:
// `WorldTransform` is transient and hidden, so it never reaches a scene, a prefab or the
// Inspector, and the two cannot be confused at a call site — TransformSystem writes the
// world one and Render reads it.
[Component]
struct Transform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

[Component(hidden, transient)]
struct WorldTransform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

// The world transform of the previous logical frame, kept only to blend towards it: the
// simulation runs at a fixed 60 Hz while the display runs at whatever the monitor has, and a
// transform pass that lands on a new pose in one frame makes 500 fps look like 60. Written by
// `TransformSystem` on every new world transform and by the interpolation pass, never by
// content: derived data like `WorldTransform`, so hidden and transient.
[Component(hidden, transient)]
struct PrevWorldTransform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

// The pose the object was actually drawn with in the previous frame. Motion vectors need it:
// interpolation keeps moving `WorldTransform` towards the current logical pose every frame, so
// "the previous `WorldTransform`" is not what the eye saw — it is one logical step back, not one
// frame back. Written by the interpolation pass, derived data, hence hidden and transient.
[Component(hidden, transient)]
struct PrevRenderTransform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

// The pose the object was drawn with in the current frame, carried into the next one so that
// `PrevRenderTransform` can name the frame the eye saw. The carry is needed because
// `WorldTransform` holds the drawn pose only until the next frame recomposes it: a pass that
// wrote it straight into `PrevRenderTransform` would store the current frame instead of the
// previous one, and every object would then report zero motion. Hidden and transient.
[Component(hidden, transient)]
struct LastDrawnTransform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

// Free-form name of an entity. Not a gameplay component: the editor and the tools show it in
// the Hierarchy and the Inspector, and it survives a scene save because it is authored data.
[Component]
struct Name {
    value : string = ""
}

[Component]
struct Camera {
    @min = 1.0
    @max = 179.0
    fov         : float = 70.0f
    @min = 0.001
    @max = 10000.0
    near_plane  : float = 0.1f
    far_plane   : float = 1000.0f
}

//! The look of the rendered frame: one entity per scene carries it, the way the sun does.
//! `exposure` scales the radiance before the tonemap curve, so it decides whether the scene
//! reads as noon or as dusk. It lives in the scene and not on a camera because both cameras of
//! a scene — the editor viewport and the game — must show the same picture, and two cameras
//! with their own exposure would make the viewport a lie while authoring.
[Component]
struct SceneSettings {
    @min = 0.05
    @max = 16.0
    exposure : float = 1.0f
    //! Screen-space ambient occlusion for this scene. It belongs to the scene, not to the
    //! RenderSettings transport: the editor viewport and the game must show the same picture,
    //! and a debug switch on one process would be a lie about what the scene looks like.
    ssao         : bool = true
    //! Hemisphere radius in meters. This is the knob that decides how far a hanging object
    //! reaches down: a large radius paints a blob under something that does not touch the
    //! ground, a small one keeps the effect in real creases and contacts.
    @min = 0.05
    @max = 5.0
    ssao_radius  : float = 0.75f
    //! Occlusion multiplier before the contrast curve. 0 disables the effect without changing
    //! the pass graph, 1 is the authored default.
    @min = 0.0
    @max = 2.0
    ssao_intensity : float = 1.0f
    //! Sun shadows from cascaded shadow maps. Off is the main path: the shadow is a ray query
    //! against the scene's TLAS, which needs no per-cascade map and no extra pass over the
    //! draw queue. The scene owns the switch because it decides how the picture looks, and the
    //! same scene has to look the same in the editor viewport and in the game. On does not
    //! rebuild the pass graph: it fits the cascades and the material compares against them
    //! instead of tracing.
    csm            : bool = false
    //! How far from the camera the sun still casts a shadow, in meters. Beyond the last cascade
    //! the scene is lit as if nothing blocked the sun, which is cheaper than a clipmap and far
    //! enough to be invisible on a scene this size.
    @min = 5.0
    @max = 500.0
    shadow_distance : float = 80.0f
    //! Glow of the frame's highlights. A sunlit snow field without it reads as a flat white
    //! surface: the spill is what tells the eye how bright the surface is when the display
    //! cannot show it. On does not rebuild the pass graph; off writes black into the bloom
    //! target and the tonemap adds nothing.
    bloom          : bool = true
    //! How much of the glow is added to the exposed scene. 0 is the same picture as `bloom`
    //! off, so a scene can scale the effect without a separate switch.
    @min = 0.0
    @max = 1.0
    bloom_intensity : float = 0.10f
    //! Luminance above which a pixel glows, in exposed units. It decides what is a highlight:
    //! snow and ice at one value, a white wall at the same value is not.
    @min = 0.0
    @max = 8.0
    bloom_threshold : float = 1.2f
    //! Afterimage: the share of the previous exposed frame that stays behind the new one.
    //! Zero is off and is the default: high values make bright lights leave long cinematic
    //! trails, so the effect is opted into by a scene rather than inherited by every scene.
    @min = 0.0
    @max = 0.95
    afterimage : float = 0.0f
    //! Lens flare strength: the ghost discs, the anamorphic streak and the warm veil around the
    //! visible sun. Zero removes the effect without touching bloom.
    @min = 0.0
    @max = 3.0
    lens_flare : float = 1.0f
    //! Light shafts through the cloud deck and the sun's forward scattering in the air.
    @min = 0.0
    @max = 3.0
    volumetric_light : float = 1.0f
}

//! Atmosphere, weather, night sky and aurora of the scene. One entity per scene carries it,
//! the same rule the sun and the look follow, and a scene without it gets the clear-sky
//! defaults. The values go to the renderer through `GetSkySettings` (`Render.das`) and are
//! read by `engine/sky.slang`, which the sky pass, the material ambient and the ray tracer
//! share — so a sunset, an overcast lid and a night with aurora are one set of numbers.
[Component]
struct Sky {
    //! Multipliers of the physical Rayleigh and Mie coefficients. 1 is the clear-sky
    //! reference; more Rayleigh deepens the blue, more Mie thickens the halo and the haze.
    @min = 0.0
    @max = 8.0
    rayleigh : float = 1.6f
    @min = 0.0
    @max = 8.0
    mie : float = 0.5f
    //! Mie forward-scattering lobe: 0 is isotropic, 0.76 is the usual haze.
    @min = 0.0
    @max = 0.95
    mie_anisotropy : float = 0.76f
    //! Weather. `overcast` flattens the sky, dims the sun and hides the night sky; `haze`
    //! thickens only the horizon band.
    @min = 0.0
    @max = 1.0
    overcast : float = 0.0f
    @min = 0.0
    @max = 1.0
    haze : float = 0.0f
    //! Night sky. Stars and the moon come out when the sun is below the horizon; the phase is
    //! 0.5 for the full disc and 0 or 1 for the new one.
    @min = 0.0
    @max = 2.0
    stars : float = 1.0f
    @min = 0.0
    @max = 2.0
    moon : float = 1.0f
    @min = 0.0
    @max = 1.0
    moon_phase : float = 0.5f
    //! Aurora: strength, animation speed, curtain altitude in meters and the number of
    //! curtains across the northern sky. Zero strength turns the layer off.
    @min = 0.0
    @max = 1.0
    aurora : float = 0.0f
    @min = 0.0
    @max = 4.0
    aurora_speed : float = 0.5f
    @min = 20.0
    @max = 1000.0
    aurora_height : float = 180.0f
    @min = 0.1
    @max = 4.0
    aurora_scale : float = 1.0f
    //! Cloud deck: coverage 0..1, wind speed and the ice-crystal halo/parhelion strength. Clouds
    //! are a volumetric march in the shared sky model, so they also show up in reflections and
    //! tint the ambient light that reaches the snow.
    @min = 0.0
    @max = 1.0
    clouds : float = 0.55f
    @min = 0.0
    @max = 4.0
    cloud_speed : float = 0.25f
    @min = 0.0
    @max = 1.0
    halo : float = 0.85f
}

[Component]
struct PointLight {
    //! Packed sRGB RGBA8: four bytes, no padding, and the GPU reads the same word. `@color`
    //! tells the Inspector to draw a picker instead of four channel sliders.
    @color
    color     : ubyte4 = ubyte4(255, 255, 255, 255)
    //! Inverse-square falloff, so the number is "intensity at one metre": the old linear
    //! falloff at 1.0 is about 10 with a 10 m radius.
    @min = 0.0
    intensity : float = 10.0f
    @min = 0.0
    radius    : float = 10.0f
}

// The sun. There is one per scene: the renderer takes the first entity that has it and
// ignores the rest. `direction` is the sun's heading in the entity's local space and points
// from the surface toward the light; the entity's world rotation turns it, so rotating the
// node (the gizmo or the Inspector) moves the sun and its shadows.
//
// `time_of_day` replaces that authored heading with the sun's place on a solar path: the sky,
// the shading and the shadows all take the same vector from `Render.das`, so a dawn cannot
// look lit from one side while the snow is lit from the other. A negative value keeps the
// manual direction, which is what every existing scene does.
[Component]
struct DirectionalLight {
    // Towards the light, not the direction the light travels. Normalised, then rotated by the
    // entity's world rotation. Ignored when `time_of_day` is not negative.
    direction : float3 = float3(0.5f, 0.35f, 0.8f)
    @color
    color     : ubyte4 = ubyte4(255, 247, 235, 255)
    @min = 0.0
    intensity : float = 3.0f
    // Ray-query shadow rays from the visible surface toward the light.
    cast_shadows : bool = true
    //! Hours, 0..24. The sun rises in the east at 6, is low in the south at noon and sets in
    //! the west at 18; below the horizon it is night, which is when the sky shows the stars,
    //! the moon and the aurora. -1 keeps the authored `direction`.
    @min = -1.0
    @max = 24.0
    time_of_day : float = -1.0f
    //! Latitude of the solar path, in degrees. 68 degrees is the arctic reference: the noon
    //! sun stays low and summer nights are bright, which is the scene this renderer targets.
    @min = 0.0
    @max = 90.0
    latitude    : float = 68.0f
}

// Editor-only marker of the editor camera. It lives here, not in the editor, because the
// render pass of the engine has to tell the two cameras apart: the game camera is every
// `Camera` without this marker. Never saved and never drawn.
[Component(hidden, transient)]
struct EditorCameraTag {
    enabled : bool = true
    //! Flight speed in units per second. The editor's Mover changes it with the mouse wheel and
    //! scales it while Shift/Ctrl is held; it is editor state, so it is transient like the tag.
    speed   : float = 3.0f
}
