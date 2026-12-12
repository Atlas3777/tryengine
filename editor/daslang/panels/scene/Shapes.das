options gen2
options relaxed_assign = false

module Shapes shared public

//! Create entries for generated geometry.
//!
//! A shape is an ordinary entity: `Transform`, `Name`, `ModelRender` with a material and a
//! `ProceduralMesh` recipe. The recipe is what the Inspector edits (kind, radii, segments,
//! sag), and `Procedural::Update` keeps the runtime mesh in sync with it, so there is no
//! second authoring path next to the primitive kit.

require math
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Model
require tryengine/render/Procedural
require tryResources
require tryeditor/panels/scene/Hierarchy
require tryeditor/panels/scene/SceneViewPort
require tryeditor/panels/scene/UndoRedo

//! Authoritative material of a generated shape; the Inspector can swap it like any model.
let private MATERIAL_PATH : string = "game/data/materials/standard.mat"

//! Creates one generated shape in front of the editor camera, standing on the floor. `shape` is
//! a `ProceduralShape`; `radius`/`radius2` are the bottom/top radii of the round shapes and
//! `sides` is the corner count.
def public Create(shape : ProceduralShape; radius : float = 0.5f; radius2 : float = 0.5f; sides : uint = 24u) {
    let material = ResolveAssetPath(MATERIAL_PATH)
    if (material == 0ul) {
        LogError("shape material '{MATERIAL_PATH}' is not registered")
        return
    }
    let eid = Spawn()
    ApplyEntityTransform(eid, GetViewportSpawnPoint() + float3(0.0f, 0.0f, 0.5f),
                         float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "Shape"))
    EcsSet(eid, ModelRender(mesh = 0ul, material = material))
    EcsSet(eid, ProceduralMesh(shape = shape, radius = radius, radius2 = radius2, sides = sides))
    selected_eid = eid
    UndoRedo::RecordCreated(eid, "Create shape")
}
