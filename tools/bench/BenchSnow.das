options gen2
options relaxed_assign = false

module BenchSnow shared public

//! Look-dev terrain for the snow material: one generated snow valley, no editor, no physics
//! body. It exists so the Snow shader can be judged under the real sky before the terrain
//! system (heightmap asset, chunks, tessellation) exists, and so the cost of the material is
//! measured on real content instead of a plane. `tools/bench.sh --snow` selects it.
//!
//! The valley is a height grid: rolling snow in the middle, wind-shaped drifts on the floor and
//! a ring of ridges far enough to close the horizon. The mesh is uploaded through the same
//! procedural-mesh cache the runtime geometry uses, so it is drawable, traceable and clipped by
//! the same paths as any other generated mesh.

require math
require daslib/math_boost
require tryengine/content/Assets
require tryengine/core/Log
require tryengine/ecs/Ecs
require tryengine/ecs/Types
require tryengine/ecs/TransformSystem
require tryengine/render/Model
require tryResources
require bench/BenchSpline

let private kMaterialPath : string = "editor/assets/materials/snow_full.mat"
let private kSize : float = 400.0f
let private kCells : int = 256
let private kHalf : float = 200.0f
let private kCell : float = kSize / float(kCells)
let private kMeshKey : uint64 = 6119538742530912320ul

var private g_material : uint64 = 0ul
var private g_mesh : TryMesh? = null
var private g_ready : bool = false

def private SmoothStep(a, b, x : float) : float {
    let t = clamp((x - a) / (b - a), 0.0f, 1.0f)
    return t * t * (3.0f - 2.0f * t)
}

// 32-bit integer lattice hash. The coordinate is already a lattice point; adding the offset
// keeps it positive so the conversion does not rely on the signed-to-unsigned wrap.
def private Hash2(ix, iy : int) : float {
    var h = uint(ix + 100000) * 374761393u + uint(iy + 100000) * 668265263u
    h = (h ^ (h >> 13u)) * 1274126177u
    h = h ^ (h >> 16u)
    return float(h & 0x00FFFFFFu) / 16777215.0
}

def private ValueNoise(x, y : float) : float {
    let fx = floor(x)
    let fy = floor(y)
    let ix = int(fx)
    let iy = int(fy)
    let tx = x - fx
    let ty = y - fy
    let ux = tx * tx * (3.0f - 2.0f * tx)
    let uy = ty * ty * (3.0f - 2.0f * ty)
    let a = Hash2(ix, iy)
    let b = Hash2(ix + 1, iy)
    let c = Hash2(ix, iy + 1)
    let d = Hash2(ix + 1, iy + 1)
    let top = a + (b - a) * ux
    let bottom = c + (d - c) * ux
    return top + (bottom - top) * uy
}

def private Fbm(x, y : float; octaves : int) : float {
    var total = 0.0f
    var magnitude = 0.0f
    var amplitude = 0.5f
    var px = x
    var py = y
    for (i in range(octaves)) {
        total += ValueNoise(px, py) * amplitude
        magnitude += amplitude
        px = px * 2.03f + 17.13f
        py = py * 2.03f - 9.71f
        amplitude *= 0.5f
    }
    return total / magnitude
}

//! Height in metres at a world x/y. The middle is a low rolling snow field so the bench camera
//! stands above it; wind compresses the drift noise along x, the material's wind direction; the
//! ridge ring rises from 75 m and falls again before the patch edge so the silhouette is a
//! ridge, not the straight border of the grid.
def private ValleyHeight(x, y : float) : float {
    let r = sqrt(x * x + y * y)
    var h = (Fbm(x * 0.011f + 3.1f, y * 0.011f - 7.3f, 4) - 0.5f) * 5.0f
    h += (Fbm(x * 0.031f + 11.7f, y * 0.031f + 5.9f, 3) - 0.5f) * 1.2f

    let floor_mask = 1.0f - SmoothStep(55.0f, 120.0f, r)
    h += (Fbm(x * 0.045f + 2.3f, y * 0.075f - 4.1f, 3) - 0.5f) * 3.0f * floor_mask
    let crest = 1.0f - abs(2.0f * Fbm(x * 0.06f + 8.1f, y * 0.10f - 3.4f, 3) - 1.0f)
    h += (crest - 0.45f) * 1.4f * floor_mask

    // A long soft bank across the valley catches the low sun instead of leaving a flat field.
    let across = x * 0.86f + y * 0.5f
    let along = -x * 0.5f + y * 0.86f
    h += 1.8f * exp(-((across - 8.0f) * (across - 8.0f) / (2.0f * 18.0f * 18.0f) +
                      along * along / (2.0f * 45.0f * 45.0f)))

    let ridge = SmoothStep(75.0f, 140.0f, r) * (1.0f - SmoothStep(155.0f, 195.0f, r))
    let ridge_noise = Fbm(x * 0.012f - 2.0f, y * 0.012f + 9.0f, 4)
    h += ridge * (10.0f + 26.0f * ridge_noise)
    return h
}

def private BuildMesh() : TryMesh? {
    let n = kCells
    let stride = n + 1
    let total = stride * stride

    var heights : array<float>
    heights.resize(total)
    for (j in range(stride)) {
        for (i in range(stride)) {
            let x = -kHalf + float(i) * kCell
            let y = -kHalf + float(j) * kCell
            heights[j * stride + i] = ValleyHeight(x, y)
        }
    }

    var positions : array<float3>
    var normals : array<float3>
    var uvs : array<float2>
    var indices : array<uint>
    positions |> reserve(total)
    normals |> reserve(total)
    uvs |> reserve(total)
    indices |> reserve(n * n * 6)

    for (j in range(stride)) {
        for (i in range(stride)) {
            let x = -kHalf + float(i) * kCell
            let y = -kHalf + float(j) * kCell
            let left = max(i - 1, 0)
            let right = min(i + 1, n)
            let down = max(j - 1, 0)
            let up = min(j + 1, n)
            let height_left = heights[j * stride + left]
            let height_right = heights[j * stride + right]
            let height_down = heights[down * stride + i]
            let height_up = heights[up * stride + i]
            let dzdx = (height_right - height_left) / (float(right - left) * kCell)
            let dzdy = (height_up - height_down) / (float(up - down) * kCell)
            positions |> push(float3(x, y, heights[j * stride + i]))
            normals |> push(normalize(float3(-dzdx, -dzdy, 1.0f)))
            uvs |> push(float2(float(i) / float(n), float(j) / float(n)))
        }
    }

    // The front face is counter-clockwise seen from above: a is (i,j), b is (i+1,j), d is
    // (i+1,j+1), c is (i,j+1); (a,b,d) and (a,d,c) both have a +z cross product.
    for (j in range(n)) {
        for (i in range(n)) {
            let a = uint(j * stride + i)
            let b = a + 1u
            let c = a + uint(stride)
            let d = c + 1u
            indices |> push(a)
            indices |> push(b)
            indices |> push(d)
            indices |> push(a)
            indices |> push(d)
            indices |> push(c)
        }
    }

    return CreateProceduralMesh(kMeshKey, positions, normals, uvs, indices)
}

//! Waits for the material, generates the valley once, then spawns the entity. `false` means
//! the caller should try again next frame (material still loading or the shader is missing).
//! Camera loop over the valley, `start_angle` in radians. The height at each control point is
//! read from the valley itself plus a few metres of clearance, so the path can be changed (or
//! the valley reshaped) without the camera ever entering the snow. The fixed camera is the
//! first point, which is why the start angle is a knob: a view toward the sun and a view with
//! the snow front-lit need different azimuths.
//! Terrain height at a point, for a camera target or an object that has to sit on the snow.
def public HeightAt(x, y : float) : float {
    return ValleyHeight(x, y)
}

def public CameraPath(start_angle : float) : SplinePath {
    var path : SplinePath
    for (i in range(6)) {
        let angle = start_angle + float(i) * (2.0f * PI / 6.0f)
        let x = 20.0f * cos(angle)
        let y = 20.0f * sin(angle)
        let z = ValleyHeight(x, y) + 4.0f
        path.points |> push(float3(x, y, z))
    }
    return <- path
}

def public Build() : bool {
    if (g_material == 0ul) {
        g_material = Assets::RegisterPath(kMaterialPath)
        if (g_material == 0ul) {
            LogError("benchmark: snow material '{kMaterialPath}' is not registered")
            return false
        }
    }
    var material : TryMat? = GetMaterialPointer(g_material)
    if (material == null) {
        RequestLoadMaterial(g_material)
        return false
    }

    if (g_mesh == null) {
        g_mesh = BuildMesh()
        if (g_mesh == null) {
            LogError("benchmark: snow valley mesh failed to upload")
            return false
        }
        LogInfo(LogCategory.Graphics, "benchmark: snow valley {kCells}x{kCells} vertices, {kSize} m across")
    }

    let eid = Spawn()
    ApplyEntityTransform(eid, float3(0.0f, 0.0f, 0.0f), float4(0.0f, 0.0f, 0.0f, 1.0f),
                         float3(1.0f, 1.0f, 1.0f))
    EcsSet(eid, Name(value = "Snow Valley"))
    EcsSet(eid, ModelRender(mesh = 0ul, material = g_material))
    EcsSet(eid, MeshRef(mesh = g_mesh))
    EcsSet(eid, MaterialRef(material = material))
    g_ready = true
    return true
}

def public IsReady() : bool {
    return g_ready
}
