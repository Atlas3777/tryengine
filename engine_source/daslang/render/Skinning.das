options gen2
options relaxed_assign = false

module Skinning shared public

//! Skinning for rigs whose bones are ordinary entities.
//!
//! The glTF importer marks the joint nodes (`Joint.index`), the skinned mesh node
//! (`SkinnedMesh`) and the skeleton root (`Skeleton`). Nothing else is stored: the joints of a
//! mesh are the `Joint` entities under the nearest `Skeleton` of the mesh's model root, in
//! `Joint.index` order.
//!
//! Bind pose is captured once, the first time the binding is built — the rig stands in its
//! bind pose right after the prefab spawns, and the prefab bakes world transforms.
//!
//! The inverse bind matrix is taken **relative to the skeleton root**, not to the world:
//! `ibm = inverse(bindLocal)` with `bindLocal = World(joint) * inverse(World(root))`. That is
//! what keeps the model's own placement out of the skinning — the A-pose of a Y-up source
//! rotated into the engine's Z-up frame is a transform of the root, and a world-space bind
//! matrix would cancel it and lay the character on its side.
//!
//! `palette = ibm * World(joint)` is then the joint's delta in the root's frame, and a
//! skinned draw uses an **identity model matrix**: at bind the palette equals the root's
//! matrix, so the mesh lands exactly where the model root places it, and moving the root or
//! the joints never applies the placement twice.

require math
require daslib/math_boost
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types

//! Per-skeleton binding: joint entities in skin order plus their inverse bind matrices.
[Component(hidden, transient)]
struct SkeletonPose {
    joints : array<EntityId>
    ibm    : array<float4x4>
}

//! Per-mesh link to the skeleton that deforms it.
[Component(hidden, transient)]
struct SkinBinding {
    pose        : EntityId
    joint_count : uint = 0
}

let private MAX_ANCESTOR_DEPTH : int = 512

//! Palette of every skeleton, rebuilt each frame; `g_palette_offset` maps a skeleton to its
//! first matrix. Both live for one frame.
var g_palette : array<float4x4>
var g_palette_offset : table<uint64; int>

def private IdentityMatrix() : float4x4 {
    return compose(float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
}

def private WorldMatrix(eid : EntityId) : float4x4 {
    var world := WorldTransform()
    if (EcsTryGet(eid, type<WorldTransform>, world)) {
        return compose(world.position, world.rotation, world.scale)
    }
    return IdentityMatrix()
}

def private TopmostAncestor(eid : EntityId) : EntityId {
    var cur := eid
    var depth := 0
    var parent := ParentOf(cur)
    while (parent != ECS_NULL_ENTITY && depth < MAX_ANCESTOR_DEPTH) {
        cur = parent
        parent = ParentOf(cur)
        depth += 1
    }
    return cur
}

//! Records one joint entity at its `Joint.index`. Shared by the skeleton root and its
//! descendants: the root is usually joint 0 as well, and `ForEachDescendant` skips it.
def private TryAddJoint(entity : EntityId; var ordered : array<EntityId>; var seen : array<bool>;
                        var found : int&) {
    var joint := Joint()
    if (!EcsTryGet(entity, type<Joint>, joint)) {
        return
    }
    let index = int(joint.index)
    if (index < 0 || index >= length(ordered) || seen[index]) {
        return
    }
    ordered[index] = entity
    seen[index] = true
    found += 1
}

//! Builds the joint list and the inverse bind matrices of one skeleton. False when the
//! subtree does not carry every joint the importer promised: the binding is then left for the
//! next frame instead of baking a half rig.
def private BuildSkeletonPose(skel : EntityId; joint_count : uint) : bool {
    let count = int(joint_count)
    if (count <= 0) {
        return false
    }

    var ordered : array<EntityId>
    ordered.resize(count)
    var seen : array<bool>
    seen.resize(count)
    var found := 0

    // The skeleton root is a joint itself in most exports (glTF lists it in `skin.joints`),
    // and the descendant walk starts below it.
    TryAddJoint(skel, ordered, seen, found)
    ForEachDescendant(skel) $(child : EntityId; depth : int) {
        TryAddJoint(child, ordered, seen, found)
    }

    if (found != count) {
        return false
    }

    var ibm : array<float4x4>
    ibm.reserve(count)
    let root_world = WorldMatrix(skel)
    for (joint_entity in ordered) {
        // `root_world * inverse(joint_world)` is `inverse(joint_world * inverse(root_world))`:
        // the joint's bind pose in the skeleton's frame, so the model placement stays out.
        ibm |> push(root_world * inverse(WorldMatrix(joint_entity)))
    }
    EcsSet(skel, SkeletonPose(joints <- ordered, ibm <- ibm))
    return true
}

//! The skeleton of a skinned mesh: the `Skeleton` entity of the same model root whose joint
//! count matches. A scene with several characters keeps them apart, because each prefab
//! instance is its own root.
def private FindSkeleton(root : EntityId; joint_count : uint) : EntityId {
    var skeleton := Skeleton()
    if (EcsTryGet(root, type<Skeleton>, skeleton) && skeleton.joint_count == joint_count) {
        return root
    }

    var result := ECS_NULL_ENTITY
    ForEachDescendant(root) $(child : EntityId; depth : int) {
        if (result != ECS_NULL_ENTITY) {
            return
        }
        var candidate := Skeleton()
        if (EcsTryGet(child, type<Skeleton>, candidate) && candidate.joint_count == joint_count) {
            result = child
        }
    }
    return result
}

//! Creates the missing bindings. Binds outside the query scopes: adding a component moves the
//! entity between archetypes, which a live query refuses.
def public EnsureSkins() {
    var pending_skeletons : array<EntityId>
    query() $(eid : EntityId; skel : Skeleton) {
        if (EcsHas(eid, type<SkeletonPose>)) {
            return
        }
        pending_skeletons |> push(eid)
    }
    for (skel_eid in pending_skeletons) {
        var skel := Skeleton()
        if (!EcsTryGet(skel_eid, type<Skeleton>, skel)) {
            continue
        }
        BuildSkeletonPose(skel_eid, skel.joint_count)
    }

    var pending_meshes : array<EntityId>
    query() $(eid : EntityId; sm : SkinnedMesh) {
        if (EcsHas(eid, type<SkinBinding>)) {
            return
        }
        pending_meshes |> push(eid)
    }
    for (mesh_eid in pending_meshes) {
        var mesh := SkinnedMesh()
        if (!EcsTryGet(mesh_eid, type<SkinnedMesh>, mesh)) {
            continue
        }
        let pose = FindSkeleton(TopmostAncestor(mesh_eid), mesh.joint_count)
        if (pose != ECS_NULL_ENTITY) {
            EcsSet(mesh_eid, SkinBinding(pose = pose, joint_count = mesh.joint_count))
        }
    }
}

//! Rebuilds the palette of every skeleton for this frame and records its offset in the flat
//! array. Must run after `UpdateWorldTransforms`.
def public BuildPalettes() {
    g_palette.clear()
    clear(g_palette_offset)

    // A side-table component is not queryable by value, so the pass iterates the POD
    // `Skeleton` marker and reads the pose next to it.
    query() $(eid : EntityId; skel : Skeleton) {
        var pose := SkeletonPose()
        if (!EcsTryGet(eid, type<SkeletonPose>, pose)) {
            return
        }
        let offset = length(g_palette)
        g_palette_offset[EcsRaw(eid)] = offset
        for (i in range(length(pose.joints))) {
            g_palette |> push(pose.ibm[i] * WorldMatrix(pose.joints[i]))
        }
    }
}

//! First matrix of a skeleton's palette this frame, null when it has none.
def public PaletteOf(pose : EntityId) : float4x4 const? {
    let key = EcsRaw(pose)
    if (!key_exists(g_palette_offset, key)) {
        return null
    }
    let offset = g_palette_offset[key]
    if (offset < 0 || offset >= length(g_palette)) {
        return null
    }
    return unsafe(addr(g_palette[offset]))
}
