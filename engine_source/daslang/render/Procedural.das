options gen2
options relaxed_assign = false

module Procedural shared public

//! Geometry generated at runtime: one recipe component, one system that keeps the entity's
//! `MeshRef` in sync with it, and the engine cache that owns the GPU mesh.
//!
//! A recipe is an ordinary component, so the Inspector edits it and the scene saves it. The
//! system compares the parameter hash with the hash of the mesh already attached, so an
//! unchanged recipe costs one hash and one pointer compare per frame, and an edited one gets a
//! new mesh while the previous one ages out of the cache. The same builders serve the editor's
//! shape menu, the bridge cables and, later, terrain chunks: each is one pure `MeshData`
//! builder selected by `kind`, nothing else.

require math
require daslib/math_boost
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Types
require tryengine/render/Model
require tryResources

let private PI_VALUE : float = 3.14159265358979f

//! Shape ids are saved in the scene and mixed into the mesh key, so they are append-only.
//! An enum, not a number: the Inspector draws a combo and a scene reads
//! `shape: ProceduralShape = Tube` instead of a bare byte.
enum public ProceduralShape : uint8 {
    None = 0
    Box = 1
    Prism = 2
    Sphere = 3
    Torus = 4
    Tube = 5
    Tetrahedron = 6
    Octahedron = 7
    Helix = 8
}

//! Recipe of one generated mesh. `shape` selects the builder; each builder reads only the
//! parameters that make sense for it:
//!   box         size
//!   prism       radius (bottom), radius2 (top, 0 makes a pyramid/cone), size.z, sides
//!   sphere      radius, segments (rings), sides (meridians)
//!   torus       radius (major), radius2 (minor), segments, sides
//!   tube        to (local end point), radius, sag, segments (along), sides (around)
//!   tetrahedron radius (circumradius)
//!   octahedron  radius (circumradius)
//!   helix       radius (coil), radius2 (wire), size.z (height), turns, segments, sides
[Component]
struct ProceduralMesh {
    shape    : ProceduralShape = ProceduralShape.Box
    size     : float3 = float3(1.0f, 1.0f, 1.0f)
    @min = 0.0
    radius   : float = 0.5f
    @min = 0.0
    radius2  : float = 0.5f
    @min = 3
    segments : uint = 24u
    @min = 3
    sides    : uint = 12u
    to       : float3 = float3(0.0f, 0.0f, 1.0f)
    sag      : float = 0.0f
    @min = 0.1
    turns    : float = 3.0f
}

//! Triangles of one generated mesh. Every builder appends to this and nothing else, so the
//! upload path and the cache see the exact same shape for a box, a cable and a terrain chunk.
struct public MeshData {
    positions : array<float3>
    normals   : array<float3>
    uvs       : array<float2>
    indices   : array<uint>
}

def private AddVertex(var m : MeshData; position, normal : float3; uv : float2) : uint {
    let index = length(m.positions)
    m.positions |> push(position)
    m.normals |> push(normal)
    m.uvs |> push(uv)
    return uint(index)
}

def private AddTriangle(var m : MeshData; a, b, c : uint) {
    m.indices |> push(a)
    m.indices |> push(b)
    m.indices |> push(c)
}

def private Cross(a, b : float3) : float3 {
    return float3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

def private Dot(a, b : float3) : float {
    return a.x * b.x + a.y * b.y + a.z * b.z
}

//! One flat quad from a corner and two edge vectors; the normal is their cross product, so the
//! caller only has to keep the winding outward (cross(du, dv) points out of the face).
def private AddFace(var m : MeshData; origin, du, dv : float3) {
    let normal = normalize(Cross(du, dv))
    let i0 = AddVertex(m, origin, normal, float2(0.0f, 0.0f))
    let i1 = AddVertex(m, origin + du, normal, float2(1.0f, 0.0f))
    let i2 = AddVertex(m, origin + du + dv, normal, float2(1.0f, 1.0f))
    let i3 = AddVertex(m, origin + dv, normal, float2(0.0f, 1.0f))
    AddTriangle(m, i0, i1, i2)
    AddTriangle(m, i0, i2, i3)
}

def private BuildBox(var m : MeshData; size : float3) {
    let h = size * 0.5f
    AddFace(m, float3(h.x, -h.y, -h.z), float3(0.0f, size.y, 0.0f), float3(0.0f, 0.0f, size.z))
    AddFace(m, float3(-h.x, h.y, -h.z), float3(0.0f, -size.y, 0.0f), float3(0.0f, 0.0f, size.z))
    AddFace(m, float3(-h.x, h.y, -h.z), float3(0.0f, 0.0f, size.z), float3(size.x, 0.0f, 0.0f))
    AddFace(m, float3(-h.x, -h.y, -h.z), float3(size.x, 0.0f, 0.0f), float3(0.0f, 0.0f, size.z))
    AddFace(m, float3(-h.x, -h.y, h.z), float3(size.x, 0.0f, 0.0f), float3(0.0f, size.y, 0.0f))
    AddFace(m, float3(-h.x, -h.y, -h.z), float3(0.0f, size.y, 0.0f), float3(size.x, 0.0f, 0.0f))
}

//! Pyramid (`radius2` == 0) or a truncated prism/cone/cylinder with `sides` corners. This one
//! builder covers every "round" primitive of the lab that is a surface of revolution.
def private BuildPrism(var m : MeshData; radius, radius2, height : float; sides : uint) {
    let n = max(3, int(sides))
    let hz = height * 0.5f
    let narrows = radius2 <= 0.0001f
    let apex = float3(0.0f, 0.0f, hz)

    if (narrows) {
        for (s in range(n)) {
            let a0 = 2.0f * PI_VALUE * float(s) / float(n)
            let a1 = 2.0f * PI_VALUE * float(s + 1) / float(n)
            let p0 = float3(radius * cos(a0), radius * sin(a0), -hz)
            let p1 = float3(radius * cos(a1), radius * sin(a1), -hz)
            let normal = normalize(Cross(p1 - p0, apex - p0))
            let i0 = AddVertex(m, p0, normal, float2(float(s) / float(n), 0.0f))
            let i1 = AddVertex(m, p1, normal, float2(float(s + 1) / float(n), 0.0f))
            let i2 = AddVertex(m, apex, normal, float2((float(s) + 0.5f) / float(n), 1.0f))
            AddTriangle(m, i0, i1, i2)
        }
    } else {
        // Side normals lean with the taper: n = (cos a, sin a, -dr/dz), normalized. A corner
        // is smoothed only when the sides meet at a shallow angle: a four-sided prism is a
        // faceted object, and averaging its corner normals makes a mirror reflect into the
        // neighbouring face (the tracer then sees the inside of the solid and the edge goes
        // black). Twelve or more sides are round enough to share vertices.
        let slope = (radius2 - radius) / max(height, 0.0001f)
        let step = 2.0f * PI_VALUE / float(n)
        let smooth = step < 0.55f
        if (smooth) {
            for (s in range(n + 1)) {
                let angle = step * float(s)
                let c = cos(angle)
                let sn = sin(angle)
                let normal = normalize(float3(c, sn, -slope))
                AddVertex(m, float3(radius * c, radius * sn, -hz), normal, float2(float(s) / float(n), 0.0f))
                AddVertex(m, float3(radius2 * c, radius2 * sn, hz), normal, float2(float(s) / float(n), 1.0f))
            }
            for (s in range(n)) {
                let a = uint(s * 2)
                let b = a + 1u
                let c = a + 2u
                let d = a + 3u
                AddTriangle(m, a, d, b)
                AddTriangle(m, a, c, d)
            }
        } else {
            for (s in range(n)) {
                let a0 = step * float(s)
                let a1 = step * float(s + 1)
                let am = (a0 + a1) * 0.5f
                let normal = normalize(float3(cos(am), sin(am), -slope))
                let i0 = AddVertex(m, float3(radius * cos(a0), radius * sin(a0), -hz), normal,
                                   float2(float(s) / float(n), 0.0f))
                let i1 = AddVertex(m, float3(radius * cos(a1), radius * sin(a1), -hz), normal,
                                   float2(float(s + 1) / float(n), 0.0f))
                let i2 = AddVertex(m, float3(radius2 * cos(a1), radius2 * sin(a1), hz), normal,
                                   float2(float(s + 1) / float(n), 1.0f))
                let i3 = AddVertex(m, float3(radius2 * cos(a0), radius2 * sin(a0), hz), normal,
                                   float2(float(s) / float(n), 1.0f))
                AddTriangle(m, i0, i2, i3)
                AddTriangle(m, i0, i1, i2)
            }
        }
    }

    // Caps. The base fan is wound from below, the top fan from above.
    let bottom_center = AddVertex(m, float3(0.0f, 0.0f, -hz), float3(0.0f, 0.0f, -1.0f), float2(0.5f, 0.5f))
    for (s in range(n)) {
        let a0 = 2.0f * PI_VALUE * float(s) / float(n)
        let a1 = 2.0f * PI_VALUE * float(s + 1) / float(n)
        let p0 = float3(radius * cos(a0), radius * sin(a0), -hz)
        let p1 = float3(radius * cos(a1), radius * sin(a1), -hz)
        let i0 = AddVertex(m, p0, float3(0.0f, 0.0f, -1.0f), float2(0.5f + cos(a0) * 0.5f, 0.5f + sin(a0) * 0.5f))
        let i1 = AddVertex(m, p1, float3(0.0f, 0.0f, -1.0f), float2(0.5f + cos(a1) * 0.5f, 0.5f + sin(a1) * 0.5f))
        AddTriangle(m, bottom_center, i1, i0)
    }
    if (!narrows) {
        let top_center = AddVertex(m, float3(0.0f, 0.0f, hz), float3(0.0f, 0.0f, 1.0f), float2(0.5f, 0.5f))
        for (s in range(n)) {
            let a0 = 2.0f * PI_VALUE * float(s) / float(n)
            let a1 = 2.0f * PI_VALUE * float(s + 1) / float(n)
            let p0 = float3(radius2 * cos(a0), radius2 * sin(a0), hz)
            let p1 = float3(radius2 * cos(a1), radius2 * sin(a1), hz)
            let i0 = AddVertex(m, p0, float3(0.0f, 0.0f, 1.0f),
                               float2(0.5f + cos(a0) * 0.5f, 0.5f + sin(a0) * 0.5f))
            let i1 = AddVertex(m, p1, float3(0.0f, 0.0f, 1.0f),
                               float2(0.5f + cos(a1) * 0.5f, 0.5f + sin(a1) * 0.5f))
            AddTriangle(m, top_center, i0, i1)
        }
    }
}

//! UV sphere: `segments` rings from pole to pole, `sides` meridians around. Polar triangles
//! collapse to one triangle so the mesh carries no zero-area geometry.
def private BuildSphere(var m : MeshData; radius : float; segments, sides : uint) {
    let lat = max(3, int(segments))
    let lon = max(3, int(sides))
    for (i in range(lat + 1)) {
        let theta = PI_VALUE * float(i) / float(lat)
        for (j in range(lon + 1)) {
            let phi = 2.0f * PI_VALUE * float(j) / float(lon)
            let p = float3(sin(theta) * cos(phi), sin(theta) * sin(phi), cos(theta)) * radius
            AddVertex(m, p, normalize(p), float2(float(j) / float(lon), 1.0f - float(i) / float(lat)))
        }
    }
    for (i in range(lat)) {
        for (j in range(lon)) {
            let a = uint(i * (lon + 1) + j)
            let b = a + 1u
            let c = a + uint(lon + 1)
            let d = c + 1u
            if (i < lat - 1) {
                AddTriangle(m, a, c, d)
            }
            if (i > 0) {
                AddTriangle(m, a, d, b)
            }
        }
    }
}

def private BuildTorus(var m : MeshData; major, minor : float; segments, sides : uint) {
    let nu = max(3, int(segments))
    let nv = max(3, int(sides))
    for (i in range(nu + 1)) {
        let u = 2.0f * PI_VALUE * float(i) / float(nu)
        for (j in range(nv + 1)) {
            let v = 2.0f * PI_VALUE * float(j) / float(nv)
            let p = float3((major + minor * cos(v)) * cos(u), (major + minor * cos(v)) * sin(u),
                           minor * sin(v))
            let n = float3(cos(v) * cos(u), cos(v) * sin(u), sin(v))
            AddVertex(m, p, n, float2(float(i) / float(nu), float(j) / float(nv)))
        }
    }
    for (i in range(nu)) {
        for (j in range(nv)) {
            let a = uint(i * (nv + 1) + j)
            let b = a + 1u
            let c = a + uint(nv + 1)
            let d = c + 1u
            AddTriangle(m, a, c, d)
            AddTriangle(m, a, d, b)
        }
    }
}

def private TangentAt(points : array<float3>; i : int) : float3 {
    let last = length(points) - 1
    var t : float3
    if (i <= 0) {
        t = points[1] - points[0]
    } elif (i >= last) {
        t = points[last] - points[last - 1]
    } else {
        t = points[i + 1] - points[i - 1]
    }
    let len = length(t)
    return len > 0.00001f ? t / len : float3(0.0f, 1.0f, 0.0f)
}

//! Sweep a circle along a polyline: cables, hangers, wires, pipes, railings and the coil of a
//! spring are all this one surface generator, they only sample their curve differently.
def private SweepPolyline(var m : MeshData; points : array<float3>; radius : float; sides : uint) {
    let n = length(points) - 1
    let k = max(3, int(sides))
    if (n < 1) {
        return
    }

    // Parallel transport: project the previous ring normal onto the new tangent's plane. For a
    // cable with gentle bends it keeps the ring from twisting and needs no quaternion per step.
    var ring_normals : array<float3>
    var previous = float3(1.0f, 0.0f, 0.0f)
    for (i in range(n + 1)) {
        let tangent = TangentAt(points, i)
        if (i == 0) {
            let axis = abs(tangent.x) < 0.9f ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f)
            previous = normalize(axis - tangent * Dot(axis, tangent))
        } else {
            previous = normalize(previous - tangent * Dot(previous, tangent))
        }
        ring_normals |> push(previous)
    }

    for (i in range(n + 1)) {
        let tangent = TangentAt(points, i)
        let side = Cross(tangent, ring_normals[i])
        let u = float(i) / float(n)
        for (j in range(k + 1)) {
            let phi = 2.0f * PI_VALUE * float(j) / float(k)
            let direction = ring_normals[i] * cos(phi) + side * sin(phi)
            AddVertex(m, points[i] + direction * radius, direction, float2(u, float(j) / float(k)))
        }
    }
    for (i in range(n)) {
        for (j in range(k)) {
            let a = uint(i * (k + 1) + j)
            let b = a + 1u
            let c = a + uint(k + 1)
            let d = c + 1u
            // The ring runs along +j and the path along +i, so the outward face is a-b-d-c:
            // cross(ring, path) points away from the tube. The a-b-c order used by the sphere
            // and torus is inward here, which left every other triangle culled.
            AddTriangle(m, a, b, d)
            AddTriangle(m, a, d, c)
        }
    }
}

//! A straight cable between the entity origin and `to`, sagging in the middle. `sag` drops the
//! middle of the span, so 0 is a plain tube and a positive value is a hanging cable.
def private BuildTube(var m : MeshData; to : float3; sag, radius : float; segments, sides : uint) {
    let n = max(2, int(segments))
    var points : array<float3>
    for (i in range(n + 1)) {
        let t = float(i) / float(n)
        var p = to * t
        p.z -= sag * 4.0f * t * (1.0f - t)
        points |> push(p)
    }
    SweepPolyline(m, points, radius, sides)
}

//! Coil of a spring or a screw: a helix around the Z axis, swept with the wire radius.
def private BuildHelix(var m : MeshData; coil, wire, height : float; turns : float; segments, sides : uint) {
    let n = max(8, int(segments))
    var points : array<float3>
    for (i in range(n + 1)) {
        let t = float(i) / float(n)
        let angle = 2.0f * PI_VALUE * turns * t
        points |> push(float3(coil * cos(angle), coil * sin(angle), (t - 0.5f) * height))
    }
    SweepPolyline(m, points, wire, sides)
}

//! One flat face of a polyhedron centred on the origin. The winding is fixed up against the
//! face centroid, so a vertex/face table does not have to be authored in any particular order.
def private AddPolyFace(var m : MeshData; pa, pb, pc : float3) {
    var a = pa
    var b = pb
    var c = pc
    var normal = Cross(b - a, c - a)
    if (Dot(normal, a + b + c) < 0.0f) {
        let t = b
        b = c
        c = t
        normal = -normal
    }
    let unit = normalize(normal)
    let i0 = AddVertex(m, a, unit, float2(0.0f, 0.0f))
    let i1 = AddVertex(m, b, unit, float2(1.0f, 0.0f))
    let i2 = AddVertex(m, c, unit, float2(0.5f, 1.0f))
    AddTriangle(m, i0, i1, i2)
}

def private BuildTetrahedron(var m : MeshData; radius : float) {
    let s = radius * 0.57735027f  // 1/sqrt(3): the corners of a cube scaled to the circumradius
    let a = float3(s, s, s)
    let b = float3(s, -s, -s)
    let c = float3(-s, s, -s)
    let d = float3(-s, -s, s)
    AddPolyFace(m, a, b, c)
    AddPolyFace(m, a, c, d)
    AddPolyFace(m, a, d, b)
    AddPolyFace(m, b, d, c)
}

def private BuildOctahedron(var m : MeshData; radius : float) {
    let x = float3(radius, 0.0f, 0.0f)
    let y = float3(0.0f, radius, 0.0f)
    let z = float3(0.0f, 0.0f, radius)
    AddPolyFace(m, x, y, z)
    AddPolyFace(m, y, -x, z)
    AddPolyFace(m, -x, -y, z)
    AddPolyFace(m, -y, x, z)
    AddPolyFace(m, y, x, -z)
    AddPolyFace(m, -x, y, -z)
    AddPolyFace(m, -y, -x, -z)
    AddPolyFace(m, x, -y, -z)
}

//! Fills `m` with the triangles of `shape`; false when the shape id is unknown. Exposed so a
//! headless test can check the generated topology without a GPU.
def public BuildMesh(shape : ProceduralMesh; var m : MeshData) : bool {
    let id = shape.shape
    if (id == ProceduralShape.Box) {
        BuildBox(m, shape.size)
    } elif (id == ProceduralShape.Prism) {
        BuildPrism(m, shape.radius, shape.radius2, shape.size.z, shape.sides)
    } elif (id == ProceduralShape.Sphere) {
        BuildSphere(m, shape.radius, shape.segments, shape.sides)
    } elif (id == ProceduralShape.Torus) {
        BuildTorus(m, shape.radius, shape.radius2, shape.segments, shape.sides)
    } elif (id == ProceduralShape.Tube) {
        BuildTube(m, shape.to, shape.sag, shape.radius, shape.segments, shape.sides)
    } elif (id == ProceduralShape.Tetrahedron) {
        BuildTetrahedron(m, shape.radius)
    } elif (id == ProceduralShape.Octahedron) {
        BuildOctahedron(m, shape.radius)
    } elif (id == ProceduralShape.Helix) {
        BuildHelix(m, shape.radius, shape.radius2, shape.size.z, shape.turns, shape.segments, shape.sides)
    } else {
        return false
    }
    return true
}

def private Mix(h : uint64; value : uint64) : uint64 {
    return (h ^ value) * 1099511628211ul
}

//! 1/1024 unit is finer than anything the editor can author, and it keeps the hash free of the
//! float bit pattern (so `-0.0` and `0.0` do not produce two meshes).
def private Quantize(value : float) : uint64 {
    return uint64(int64(round(value * 1024.0f)))
}

//! Hash of the recipe. The system compares it with the key of the attached mesh, so equal
//! parameters reuse one upload and a changed recipe is rebuilt.
def private ShapeKey(shape : ProceduralMesh) : uint64 {
    var h = 1469598103934665603ul
    h = Mix(h, uint64(int(shape.shape)))
    h = Mix(h, Quantize(shape.size.x))
    h = Mix(h, Quantize(shape.size.y))
    h = Mix(h, Quantize(shape.size.z))
    h = Mix(h, Quantize(shape.radius))
    h = Mix(h, Quantize(shape.radius2))
    h = Mix(h, uint64(shape.segments))
    h = Mix(h, uint64(shape.sides))
    h = Mix(h, Quantize(shape.to.x))
    h = Mix(h, Quantize(shape.to.y))
    h = Mix(h, Quantize(shape.to.z))
    h = Mix(h, Quantize(shape.sag))
    h = Mix(h, Quantize(shape.turns))
    return h != 0ul ? h : 1ul
}

//! Shape ids already reported as unknown, so a bad id logs once instead of every frame.
var private g_reported_shapes : uint = 0u

def private Sync(eid : EntityId, model : ModelRender; shape : ProceduralMesh) {
    if (int(shape.shape) < int(ProceduralShape.Box) || int(shape.shape) > int(ProceduralShape.Helix)) {
        let bit = 1u << uint(int(shape.shape) & 31)
        if ((g_reported_shapes & bit) == 0u) {
            g_reported_shapes |= bit
            LogError("procedural mesh shape {shape.shape} is not supported")
        }
        return
    }

    var material : TryMat? = null
    if (model.material != 0ul) {
        material = GetMaterialPointer(model.material)
        if (material == null) {
            // The material is a normal asset; the first request starts its read and the next
            // frame attaches the mesh. The entity simply is not drawn until then.
            RequestLoadMaterial(model.material)
            return
        }
    }

    let key = ShapeKey(shape)
    var mesh_ref := MeshRef()
    var material_ref := MaterialRef()
    var mesh_ok = false
    if (EcsTryGet(eid, type<MeshRef>, mesh_ref) && mesh_ref.mesh != null) {
        mesh_ok = ProceduralMeshKey(mesh_ref.mesh) == key
    }
    if (mesh_ok && EcsTryGet(eid, type<MaterialRef>, material_ref) && material_ref.material == material) {
        return
    }

    var data <- MeshData()
    if (!BuildMesh(shape, data)) {
        return
    }
    var mesh = CreateProceduralMesh(key, data.positions, data.normals, data.uvs, data.indices)
    if (mesh == null) {
        LogError("procedural mesh {shape.shape} ({key}) failed to upload")
        return
    }
    EcsSet(eid, MeshRef(mesh = mesh))
    EcsSet(eid, MaterialRef(material = material))
}

//! Brings every generated entity's runtime `MeshRef`/`MaterialRef` in line with its recipe.
//! Called once per frame by the host loop (editor and game), before the world transform pass.
def public Update() {
    var eids : array<EntityId>
    var shapes : array<ProceduralMesh>
    var models : array<ModelRender>
    query() $(eid : EntityId; model : ModelRender; shape : ProceduralMesh) {
        eids |> push(eid)
        shapes |> push(shape)
        models |> push(model)
    }
    // Components are written after the query: an add moves the entity to another archetype,
    // which a live query scope refuses.
    for (i in range(length(eids))) {
        Sync(eids[i], models[i], shapes[i])
    }
}
