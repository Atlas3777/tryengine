options gen2
options relaxed_assign = false

module WorldGen shared public

//! Procedural heightmaps for the editor's world generator.
//!
//! The generator is a compact take on the familiar fantasy-map presets: three recognizable
//! land layouts, a noisy coastline, ridged mountain spines and a sea-level cut. It produces a
//! normalized 0..1 height field; the World Generator window writes it as a 16-bit PNG and can
//! create a Terrain entity for it. Generating the field is deterministic for a seed, so the
//! same settings and seed always reproduce the same map.
//!
//! The three template ids are:
//!   0 — Tall Island: one high island with a mountain spine and scattered skerries
//!   1 — Old World: a large old continent, a southern landmass and island chains
//!   2 — Continents: several separate continents across an open ocean

require math
require daslib/math_boost

let public WORLD_TALL_ISLAND : int = 0
let public WORLD_OLD_WORLD : int = 1
let public WORLD_CONTINENTS : int = 2

let private kGradientCount : int = 16
let private kMaxOctaves : int = 8

var private g_gradients : array<float2>
var private g_octave_cos : array<float>
var private g_octave_sin : array<float>

[init]
def private init_worldgen() {
    g_gradients |> reserve(kGradientCount)
    g_octave_cos |> reserve(kMaxOctaves)
    g_octave_sin |> reserve(kMaxOctaves)
    for (i in range(kGradientCount)) {
        let angle = 2.0f * PI * float(i) / float(kGradientCount)
        g_gradients |> push(float2(cos(angle), sin(angle)))
    }
    for (i in range(kMaxOctaves)) {
        let angle = 0.7f * float(i) + 0.2f
        g_octave_cos |> push(cos(angle))
        g_octave_sin |> push(sin(angle))
    }
}

def private SmoothStep(edge0, edge1, x : float) : float {
    let t = clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f)
    return t * t * (3.0f - 2.0f * t)
}

def private LatticeHash(ix, iy : int; seed : uint) : uint {
    // Offset to keep the operands non-negative; the hash only needs a stable lattice.
    var h = uint(ix + 65536) * 1597334677u + uint(iy + 65536) * 3812015801u + seed * 2654435761u
    h = (h ^ (h >> 15u)) * 2246822519u
    h ^= h >> 13u
    h *= 3266489917u
    h ^= h >> 16u
    return h
}

def private GradientNoise(x, y : float; seed : uint) : float {
    let fx = floor(x)
    let fy = floor(y)
    let ix = int(fx)
    let iy = int(fy)
    let tx = x - fx
    let ty = y - fy

    let g00 = g_gradients[int(LatticeHash(ix, iy, seed) & 15u)]
    let g10 = g_gradients[int(LatticeHash(ix + 1, iy, seed) & 15u)]
    let g01 = g_gradients[int(LatticeHash(ix, iy + 1, seed) & 15u)]
    let g11 = g_gradients[int(LatticeHash(ix + 1, iy + 1, seed) & 15u)]
    let n00 = g00.x * tx + g00.y * ty
    let n10 = g10.x * (tx - 1.0f) + g10.y * ty
    let n01 = g01.x * tx + g01.y * (ty - 1.0f)
    let n11 = g11.x * (tx - 1.0f) + g11.y * (ty - 1.0f)

    let ux = tx * tx * tx * (tx * (tx * 6.0f - 15.0f) + 10.0f)
    let uy = ty * ty * ty * (ty * (ty * 6.0f - 15.0f) + 10.0f)
    let top = n00 + (n10 - n00) * ux
    let bottom = n01 + (n11 - n01) * ux
    return (top + (bottom - top) * uy) * 1.41f
}

def private Fbm(x, y : float; octaves : int; seed : uint) : float {
    var total = 0.0f
    var norm = 0.0f
    var amplitude = 1.0f
    var px = x
    var py = y
    for (i in range(octaves)) {
        total += GradientNoise(px, py, seed + uint(i) * 37u) * amplitude
        norm += amplitude
        amplitude *= 0.5f
        // Each octave is rotated a little and moved so the axes never line up.
        let rx = px * 2.03f + 17.13f
        let ry = py * 2.03f - 9.71f
        let c = g_octave_cos[i]
        let s = g_octave_sin[i]
        px = rx * c - ry * s
        py = rx * s + ry * c
    }
    return total / max(norm, 0.000001f)
}

def private Ridged(x, y : float; octaves : int; seed : uint) : float {
    var total = 0.0f
    var norm = 0.0f
    var amplitude = 1.0f
    var px = x
    var py = y
    for (i in range(octaves)) {
        let ridge = 1.0f - abs(GradientNoise(px, py, seed + uint(i) * 31u))
        total += ridge * ridge * amplitude
        norm += amplitude
        amplitude *= 0.5f
        let rx = px * 2.1f + 11.0f
        let ry = py * 2.1f - 4.0f
        let c = g_octave_cos[i]
        let s = g_octave_sin[i]
        px = rx * c - ry * s
        py = rx * s + ry * c
    }
    return total / max(norm, 0.000001f)
}

def private Warp(x, y : float; seed : uint; amount : float) : float2 {
    let wx = GradientNoise(x * 1.3f + 3.1f, y * 1.3f - 1.7f, seed + 11u)
    let wy = GradientNoise(x * 1.3f - 4.2f, y * 1.3f + 8.3f, seed + 23u)
    return float2(x + wx * amount, y + wy * amount)
}

//! Soft elliptical landmass. `noise` warps its coast with an fBm field, so the same cone
//! gives a peninsula here and a bay there instead of a perfect ellipse.
def private Cone(x, y, cx, cy, rx, ry : float; seed : uint; angle, noise : float) : float {
    let dx = x - cx
    let dy = y - cy
    let ca = cos(angle)
    let sa = sin(angle)
    let xr = dx * ca + dy * sa
    let yr = -dx * sa + dy * ca
    var radius = sqrt((xr / rx) * (xr / rx) + (yr / ry) * (yr / ry))
    if (noise > 0.0f) {
        let sf = float(seed & 65535u)
        radius += noise * Fbm(x * 2.8f + sf * 0.7f, y * 2.8f - sf * 0.3f, 4, seed + 3u)
    }
    return max(1.0f - radius, 0.0f)
}

def private TallIsland(x, y : float; seed : uint; relief, roughness : float) : float {
    let d = sqrt(x * x + (y * 1.22f) * (y * 1.22f))
    let base = max(1.0f - d, 0.0f)
    let n = (Fbm(x * 2.0f, y * 2.0f, 5, seed + 5u) * 0.35f +
             Fbm(x * 5.0f, y * 5.0f, 3, seed + 9u) * 0.10f)
    let land_field = base * 0.8f + n
    let mountain = pow(base, 1.4f) * (0.35f + 0.65f * Ridged(x * 3.2f, y * 3.2f, 5, seed + 33u))
    let hills = Fbm(x * 6.0f, y * 6.0f, 4, seed + 41u) * 0.16f
    return (land_field * 0.55f + base * (relief * 0.9f * mountain + roughness * hills * 0.5f) +
            relief * 0.25f * Ridged(x * 4.0f, y * 4.0f, 4, seed + 51u) * base)
}

def private OldWorld(x, y : float; seed : uint; relief, roughness : float) : float {
    let west = Cone(x, y, -0.36f, 0.22f, 0.52f, 0.40f, seed + 1u, 0.15f, 0.30f)
    let east = Cone(x, y, 0.30f, -0.02f, 0.62f, 0.58f, seed + 21u, -0.10f, 0.30f)
    let south = Cone(x, y, -0.03f, -0.60f, 0.38f, 0.30f, seed + 41u, 0.30f, 0.28f)
    let north = Cone(x, y, 0.55f, 0.58f, 0.32f, 0.26f, seed + 61u, 0.0f, 0.28f)
    var base = max(max(max(west, east), max(south, north)), 0.0f)
    let hole = Cone(x, y, 0.04f, 0.16f, 0.24f, 0.11f, seed + 71u, 0.20f, 0.20f)
    base = max(base - 1.2f * hole, 0.0f)

    let n = (Fbm(x * 2.4f, y * 2.4f, 5, seed + 5u) * 0.38f +
             Fbm(x * 6.0f, y * 6.0f, 3, seed + 9u) * 0.12f)
    let land_field = base * 0.85f + n
    let ridges = Ridged(x * 3.0f + 0.3f, y * 3.0f - 0.2f, 5, seed + 83u)
    let belt = y + 0.1f - 0.25f * Fbm(x * 1.3f, y * 1.3f, 2, seed + 5u)
    let chain = exp(-(belt * belt) / 0.04f)
    let mountain = base * (0.25f + 0.65f * ridges) * (0.45f + 0.55f * chain)
    let hills = Fbm(x * 6.0f, y * 6.0f, 4, seed + 97u) * 0.18f
    return land_field * 0.55f + base * (relief * mountain + roughness * hills * 0.5f)
}

def private Continents(x, y : float; seed : uint; relief, roughness : float) : float {
    let north_west = Cone(x, y, -0.48f, 0.34f, 0.46f, 0.36f, seed + 2u, 0.20f, 0.30f)
    let north_east = Cone(x, y, 0.26f, 0.36f, 0.40f, 0.30f, seed + 12u, -0.20f, 0.30f)
    let south_east = Cone(x, y, 0.38f, -0.40f, 0.44f, 0.36f, seed + 22u, 0.10f, 0.30f)
    let south_west = Cone(x, y, -0.34f, -0.50f, 0.32f, 0.26f, seed + 32u, 0.30f, 0.28f)
    let far_east = Cone(x, y, 0.72f, -0.73f, 0.28f, 0.22f, seed + 42u, 0.0f, 0.25f)
    let base = max(max(max(north_west, north_east), max(south_east, south_west)), far_east)

    let n = (Fbm(x * 2.4f, y * 2.4f, 5, seed + 52u) * 0.38f +
             Fbm(x * 6.0f, y * 6.0f, 3, seed + 62u) * 0.12f)
    let land_field = base * 0.85f + n
    let ridges = Ridged(x * 3.0f, y * 3.0f, 5, seed + 102u)
    let mountain = base * (0.30f + 0.70f * ridges)
    let hills = Fbm(x * 6.6f, y * 6.6f, 4, seed + 112u) * 0.18f
    return land_field * 0.55f + base * (relief * mountain + roughness * hills * 0.5f)
}

//! Generates `width * height` normalized heights, row-major. `sea` is the fraction of the
//! map that ends up under water; it cuts the raw field at that percentile, so moving the
//! slider changes the amount of land rather than rescaling the same relief.
def public GenerateWorld(shape : int; seed : uint; width, height : uint; sea, relief, roughness : float) : array<float> {
    let w = max(1, int(width))
    let h = max(1, int(height))
    let sea_level = clamp(sea, 0.0f, 0.99f)
    let s = seed == 0u ? 1u : seed
    var heights : array<float>
    heights.resize(w * h)

    var max_h = -1.0e9f
    for (y in range(h)) {
        let v = h > 1 ? float(y) / float(h - 1) * 2.0f - 1.0f : 0.0f
        for (x in range(w)) {
            let u = w > 1 ? float(x) / float(w - 1) * 2.0f - 1.0f : 0.0f
            let p = Warp(u, v, s, 0.18f)
            var value = 0.0f
            if (shape == WORLD_TALL_ISLAND) {
                value = TallIsland(p.x, p.y, s, relief, roughness)
            } elif (shape == WORLD_OLD_WORLD) {
                value = OldWorld(p.x, p.y, s, relief, roughness)
            } else {
                value = Continents(p.x, p.y, s, relief, roughness)
            }
            heights[y * w + x] = value
            max_h = max(max_h, value)
        }
    }

    var sorted : array<float>
    clone(sorted, heights)
    sort(sorted)
    let cut_index = clamp(int(float(w * h) * sea_level), 0, w * h - 1)
    let cut = sorted[cut_index]
    let span = max(max_h - cut, 0.0000001f)
    for (i in range(w * h)) {
        heights[i] = clamp((heights[i] - cut) / span, 0.0f, 1.0f)
    }
    return <- heights
}

def public WorldTemplateName(shape : int) : string {
    if (shape == WORLD_TALL_ISLAND) {
        return "Tall island"
    } elif (shape == WORLD_OLD_WORLD) {
        return "Old world"
    }
    return "Continents"
}
