options gen2
options relaxed_assign = false

//! Geometry of the generated shapes, checked without a GPU: every recipe that the Create menu
//! offers must produce a closed, sane triangle buffer. This is the part the renderer cannot
//! show in a headless run, so it is checked here instead.

require math
require tryengine/render/Procedural

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

//! Index range, triangle count and unit normals; returns the triangle count.
def BuildAndCheck(shape : ProceduralMesh; title : string) : int {
    var mesh <- MeshData()
    let built = BuildMesh(shape, mesh)
    Check(built, "{title}: the builder accepts the recipe")
    if (!built) {
        return 0
    }

    let vertices = length(mesh.positions)
    Check(vertices > 0, "{title}: has vertices")
    Check(length(mesh.normals) == vertices, "{title}: one normal per vertex")
    Check(length(mesh.uvs) == vertices, "{title}: one uv per vertex")
    Check(length(mesh.indices) % 3 == 0, "{title}: whole triangles")
    Check(vertices <= 65535, "{title}: fits the UInt16 index path")

    var normals_ok = true
    for (n in mesh.normals) {
        let len = length(n)
        if (abs(len - 1.0f) > 0.01f) {
            normals_ok = false
        }
    }
    Check(normals_ok, "{title}: normals are unit length")

    var indices_ok = true
    for (i in mesh.indices) {
        if (int(i) >= vertices) {
            indices_ok = false
        }
    }
    Check(indices_ok, "{title}: indices stay in range")

    var finite = true
    for (p in mesh.positions) {
        if (is_nan(p.x) || is_nan(p.y) || is_nan(p.z)) {
            finite = false
        }
    }
    Check(finite, "{title}: positions are finite")

    // Every triangle must be wound the way its vertex normals face, otherwise back-face culling
    // drops it and the surface looks full of holes (the tube had exactly this bug).
    var flipped = 0
    for (triangle in range(length(mesh.indices) / 3)) {
        let t = triangle * 3
        let i0 = int(mesh.indices[t])
        let i1 = int(mesh.indices[t + 1])
        let i2 = int(mesh.indices[t + 2])
        let edge1 = mesh.positions[i1] - mesh.positions[i0]
        let edge2 = mesh.positions[i2] - mesh.positions[i0]
        let geometric = cross(edge1, edge2)
        let shading = mesh.normals[i0] + mesh.normals[i1] + mesh.normals[i2]
        if (dot(geometric, shading) <= 0.0f) {
            flipped++
        }
    }
    Check(flipped == 0, "{title}: every triangle faces its normals ({flipped} flipped)")

    return length(mesh.indices) / 3
}

[export]
def main() : int {
    let box = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Box, size = float3(1.0f, 2.0f, 3.0f)), "box")
    Check(box == 12, "box: 6 faces = 12 triangles")

    let pyramid = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Prism, radius = 0.7f, radius2 = 0.0f,
                                              size = float3(1.0f, 1.0f, 2.0f), sides = 4u), "pyramid")
    Check(pyramid == 4 + 4, "pyramid: 4 sides + 4 base triangles")

    let cone = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Prism, radius = 0.5f, radius2 = 0.0f,
                                           size = float3(1.0f, 1.0f, 1.5f), sides = 16u), "cone")
    Check(cone == 16 + 16, "cone: a side and a base triangle per segment")

    let cylinder = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Prism, radius = 0.5f, radius2 = 0.5f,
                                               size = float3(1.0f, 1.0f, 1.0f), sides = 12u), "cylinder")
    Check(cylinder == 12 * 2 + 12 * 2, "cylinder: quads between the caps plus two fans")

    let sphere = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Sphere, radius = 1.0f, segments = 12u,
                                             sides = 16u), "sphere")
    Check(sphere > 0, "sphere: builds")

    let torus = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Torus, radius = 1.0f, radius2 = 0.25f,
                                            segments = 16u, sides = 12u), "torus")
    Check(torus == 16 * 12 * 2, "torus: one quad per segment pair")

    let tube = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Tube, radius = 0.05f, segments = 8u, sides = 6u,
                                           to = float3(0.0f, 10.0f, 0.0f), sag = 2.0f), "tube")
    Check(tube == 8 * 6 * 2, "tube: one quad per segment pair")

    let helix = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Helix, radius = 0.5f, radius2 = 0.05f,
                                            size = float3(1.0f, 1.0f, 2.0f), turns = 4.0f, segments = 64u,
                                            sides = 8u), "helix")
    Check(helix == 64 * 8 * 2, "helix: one quad per segment pair")

    let tetra = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Tetrahedron, radius = 1.0f), "tetrahedron")
    Check(tetra == 4, "tetrahedron: 4 faces")

    let octa = BuildAndCheck(ProceduralMesh(shape = ProceduralShape.Octahedron, radius = 1.0f), "octahedron")
    Check(octa == 8, "octahedron: 8 faces")

    // A sharp prism must be flat shaded. Averaging the corner normals of a four-sided prism
    // makes a mirror reflect into the neighbouring face, and the tracer then sees the inside
    // of the solid: the edge goes black.
    var faceted <- MeshData()
    Check(BuildMesh(ProceduralMesh(shape = ProceduralShape.Prism, radius = 0.7f, radius2 = 0.35f,
                                   size = float3(1.0f, 1.0f, 1.0f), sides = 4u), faceted),
          "four-sided prism builds")
    var faceted_flat = true
    for (triangle in range(length(faceted.indices) / 3)) {
        let t = triangle * 3
        let n0 = faceted.normals[int(faceted.indices[t])]
        let n1 = faceted.normals[int(faceted.indices[t + 1])]
        let n2 = faceted.normals[int(faceted.indices[t + 2])]
        if (dot(n0, n1) < 0.9999f || dot(n0, n2) < 0.9999f) {
            faceted_flat = false
        }
    }
    Check(faceted_flat, "four-sided prism: every face is flat shaded")

    // The round end of the same builder stays smooth: a 12-sided prism shares its corner
    // normals, so at least one side triangle interpolates between two different ones.
    var rounded <- MeshData()
    Check(BuildMesh(ProceduralMesh(shape = ProceduralShape.Prism, radius = 0.5f, radius2 = 0.5f,
                                   size = float3(1.0f, 1.0f, 1.0f), sides = 12u), rounded),
          "twelve-sided prism builds")
    var rounded_smooth = false
    for (triangle in range(length(rounded.indices) / 3)) {
        let t = triangle * 3
        let n0 = rounded.normals[int(rounded.indices[t])]
        let n1 = rounded.normals[int(rounded.indices[t + 1])]
        if (dot(n0, n1) < 0.999f) {
            rounded_smooth = true
        }
    }
    Check(rounded_smooth, "twelve-sided prism: side normals are smoothed")

    var unknown <- MeshData()
    Check(!BuildMesh(ProceduralMesh(shape = ProceduralShape.None), unknown), "unknown shape ids are rejected")

    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
