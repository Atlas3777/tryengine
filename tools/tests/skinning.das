options gen2
options relaxed_assign = false

//! Skinning: bones are entities, the palette is `ibm * world`, and a rig in bind pose gives
//! identity. Checks the joint order (creation order must not matter), the bind-pose identity
//! and the palette after a joint moves.

require math
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Skinning

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def private Row(m : float4x4; row : int) : float4 {
    unsafe {
        let rows = reinterpret<float4?>(addr(m))
        return rows[row]
    }
}

def private IsIdentity(m : float4x4) : bool {
    for (i in range(4)) {
        let r = Row(m, i)
        for (k in range(4)) {
            let expected = i == k ? 1.0f : 0.0f
            if (abs(r[k] - expected) > 1e-4f) {
                return false
            }
        }
    }
    return true
}

def private Apply(m : float4x4; p : float4) : float4 {
    return p.x * Row(m, 0) + p.y * Row(m, 1) + p.z * Row(m, 2) + p.w * Row(m, 3)
}

def private SpawnAt(pos : float3) : EntityId {
    let eid = Spawn()
    ApplyEntityTransform(eid, pos, float4(0.0f, 0.0f, 0.0f, 1.0f), float3(1.0f, 1.0f, 1.0f))
    return eid
}

[export]
def main() : int {
    // The skeleton root is joint 0 as well: glTF lists it in `skin.joints`, and the
    // descendant walk starts below it, so the pass has to take the root itself.
    let root = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    EcsSet(root, Skeleton(joint_count = 2u))
    EcsSet(root, Joint(index = 0u))

    // Joint 1 is created and attached after the root: the binding must order by
    // `Joint.index`, not by the order of the hierarchy.
    let joint_one = SpawnAt(float3(1.0f, 0.0f, 0.0f))
    EcsSet(joint_one, Joint(index = 1u))
    AddChild(root, joint_one)

    let mesh = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    EcsSet(mesh, SkinnedMesh(joint_count = 2u))
    AddChild(root, mesh)

    UpdateWorldTransforms()
    EnsureSkins()
    BuildPalettes()

    var binding := SkinBinding()
    Check(EcsTryGet(mesh, type<SkinBinding>, binding), "a skinned mesh binds to its skeleton")
    Check(binding.joint_count == 2u, "the binding keeps the joint count of the skin")
    Check(binding.pose == root, "the binding finds the skeleton of its own model root")

    var palette = PaletteOf(binding.pose)
    Check(palette != null, "the palette exists")
    if (palette != null) {
        let first = unsafe(reinterpret<float4x4?>(palette))
        unsafe {
            Check(IsIdentity(first[0]), "bind pose gives an identity palette for joint 0")
            Check(IsIdentity(first[1]), "bind pose gives an identity palette for joint 1")
        }
    }

    // Move joint 1 by one metre along X: its palette is the delta from the bind pose, so the
    // translation row lands on +1 and joint 0 stays identity.
    ApplyEntityTransform(joint_one, float3(2.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    UpdateWorldTransforms()
    BuildPalettes()

    palette = PaletteOf(binding.pose)
    Check(palette != null, "the palette is rebuilt for the next frame")
    if (palette != null) {
        let second = unsafe(reinterpret<float4x4?>(palette))
        unsafe {
            Check(IsIdentity(second[0]), "an unmoved joint keeps an identity palette")
            let row = Row(second[1], 3)
            Check(abs(row.x - 1.0f) < 1e-4f && abs(row.y) < 1e-4f && abs(row.z) < 1e-4f,
                  "a moved joint carries the delta from its bind pose")
        }
    }

    // A model root that is not at the origin must keep its placement: the palette at bind
    // equals the root's matrix, so the mesh is drawn where the prefab put it (this is what
    // keeps a Y-up source rotated into the engine's Z-up frame).
    let placed_root = SpawnAt(float3(5.0f, 0.0f, 0.0f))
    EcsSet(placed_root, Skeleton(joint_count = 1u))

    let placed_joint = SpawnAt(float3(0.5f, 0.0f, 0.0f))
    EcsSet(placed_joint, Joint(index = 0u))
    AddChild(placed_root, placed_joint)

    let placed_mesh = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    EcsSet(placed_mesh, SkinnedMesh(joint_count = 1u))
    AddChild(placed_root, placed_mesh)

    UpdateWorldTransforms()
    EnsureSkins()
    BuildPalettes()

    var placed_binding := SkinBinding()
    Check(EcsTryGet(placed_mesh, type<SkinBinding>, placed_binding), "a second rig binds on its own")
    Check(placed_binding.pose == placed_root, "the second rig finds its own skeleton")

    let placed_palette = PaletteOf(placed_binding.pose)
    Check(placed_palette != null, "the second rig has a palette")
    if (placed_palette != null) {
        unsafe {
            let matrices = reinterpret<float4x4?>(placed_palette)
            let row = Row(matrices[0], 3)
            Check(abs(row.x - 5.0f) < 1e-4f && abs(row.y) < 1e-4f,
                  "a placed model root is carried by the bind palette, not cancelled")
        }
    }

    // Rotation, not just translation: a joint spun 90 degrees about Z must rotate the skin
    // about its own origin. A palette written as `ibm * world` (the reverse order) turns this
    // into a stretch, which translation-only checks cannot see.
    let spin_root = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    EcsSet(spin_root, Skeleton(joint_count = 1u))

    let spin_joint = SpawnAt(float3(1.0f, 0.0f, 0.0f))
    EcsSet(spin_joint, Joint(index = 0u))
    AddChild(spin_root, spin_joint)

    let spin_mesh = SpawnAt(float3(0.0f, 0.0f, 0.0f))
    EcsSet(spin_mesh, SkinnedMesh(joint_count = 1u))
    AddChild(spin_root, spin_mesh)

    UpdateWorldTransforms()
    EnsureSkins()
    BuildPalettes()

    // 90 degrees about Z, in place.
    let half = sqrt(0.5f)
    ApplyEntityTransform(spin_joint, float3(1.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, half, half),
                         float3(1.0f, 1.0f, 1.0f))
    UpdateWorldTransforms()
    BuildPalettes()

    var spin_binding := SkinBinding()
    Check(EcsTryGet(spin_mesh, type<SkinBinding>, spin_binding), "the spin rig binds")
    let spin_palette = PaletteOf(spin_binding.pose)
    Check(spin_palette != null, "the spin rig has a palette")
    if (spin_palette != null) {
        unsafe {
            let matrices = reinterpret<float4x4?>(spin_palette)
            // A vertex one unit along the joint's X: (1,0,0) + (1,0,0) -> (1,1,0).
            let moved = Apply(matrices[0], float4(2.0f, 0.0f, 0.0f, 1.0f))
            Check(abs(moved.x - 1.0f) < 1e-4f && abs(moved.y - 1.0f) < 1e-4f && abs(moved.z) < 1e-4f,
                  "a rotated joint spins the skin about its own origin")
        }
    }

    if (g_failures == 0) {
        print("skinning: ok\n")
        return 0
    }
    return 1
}
