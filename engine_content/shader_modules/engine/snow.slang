// The Snow005 surface detail shared by the snow shaders.
//
// Both `Snow` and `SnowFull` call these functions, so the two variants cannot drift into two
// different snow looks. The variants differ in depth only: `SnowFull` marches the Snow005 height
// field for parallax while the base snow keeps the flat mesh and relies on its normals. Both
// sample the displacement map (cavity and micro-shadow), so the bindings stay in each shader.

import engine.common;

//! The roughness the BRDF sees. The scan's roughness map averages ~0.3 (a wet, icy reference):
//! multiplying the slider by it made a 0.7 setting render at 0.2 and look like glazed ice. The
//! slider is the surface roughness; the scan only moves it around that by its own deviation
//! from the mean, so the grain still varies without overriding the material parameter.
public float SnowRoughness(float roughness, float mapRoughness)
{
    return saturate(roughness + (mapRoughness - 0.3) * 0.5);
}

// Integer lattice hash. The coordinate is already an integer lattice point; truncation of a
// negative value wraps into the same 32-bit domain, which is exactly the repeat the noise
// wants, and the multiply-xor chain keeps neighbouring cells unrelated.
public float SnowHash12(float2 p)
{
    uint x = uint(int(p.x));
    uint y = uint(int(p.y));
    uint h = x * 374761393u + y * 668265263u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 0x00FFFFFFu) / 16777215.0;
}

public float SnowHash13(float3 p)
{
    uint x = uint(int(p.x));
    uint y = uint(int(p.y));
    uint z = uint(int(p.z));
    uint h = x * 374761393u + y * 668265263u + z * 2147483647u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 0x00FFFFFFu) / 16777215.0;
}

public float SnowValueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = SnowHash12(i);
    float b = SnowHash12(i + float2(1.0, 0.0));
    float c = SnowHash12(i + float2(0.0, 1.0));
    float d = SnowHash12(i + float2(1.0, 1.0));
    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

//! Rotate a 2D coordinate. The per-octave rotations keep the value-noise lattice from lining
//! up into the long straight bands a stretched, axis-aligned fbm shows on a snow field.
public float2 SnowRotate(float2 p, float angle)
{
    float s = sin(angle);
    float c = cos(angle);
    return float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

//! Domain warp in height-field units. A pure fbm still repeats its cell rhythm and its
//! stretched axes read as stripes; bending the coordinate with a second noise breaks both
//! without changing the layer's scale or the cost of a sample by much.
public float2 SnowWarp(float2 q)
{
    float2 p = SnowRotate(q * 0.37, 0.71);
    float2 w = float2(SnowValueNoise(p + float2(17.9, 4.3)),
                      SnowValueNoise(p + float2(-8.6, 23.1)));
    return (w - 0.5) * 2.0;
}

//! Relief height in the range 0..1 before the material scales it into metres.
//!
//! The wind direction is the x axis of a rotated frame and the x coordinate is compressed, so
//! the ridges are long along the wind and close together across it: sastrugi, not isotropic
//! bumps. Every octave is rotated, the coordinate is warped once, and the ridged octave is
//! weak: the old prominent ridge owned the pattern and made the surface look combed.
public float SnowRelief(float2 p, float2 wind, float scale)
{
    float2 w = wind;
    if (dot(w, w) < 1.0e-6)
        w = float2(1.0, 0.0);
    w = normalize(w);
    float2 q = float2(dot(p, w), dot(p, float2(-w.y, w.x)));
    q.x *= 0.40;
    q *= scale;
    q += SnowWarp(q) * 0.45;

    float h = SnowValueNoise(q + float2(4.7, -2.3)) * 0.40;
    h += SnowValueNoise(SnowRotate(q * 2.11, 0.73) + float2(-13.1, 8.7)) * 0.24;
    h += (1.0 - abs(2.0 * SnowValueNoise(SnowRotate(q * 3.93, 1.91) + float2(21.4, -7.6)) - 1.0)) * 0.20;
    h += SnowValueNoise(SnowRotate(q * 8.37, 2.77) + float2(-5.6, 14.2)) * 0.16;
    return h;
}

//! Macro detail coordinates: the same Snow005 scan, sampled much larger and rotated so the
//! coarse variation is not the fine texture enlarged in place. The wind axis is compressed so
//! the banks stretch along the wind; rotating the result afterwards keeps both the fine and the
//! coarse set from sharing an obvious grid. This is a second sampling of the scan, not a
//! procedural height field: a value-noise lattice has a cell rhythm that reads as combed rows
//! on a field this large, while the scan does not.
public float2 SnowMacroUV(float2 p, float2 wind, float scale)
{
    float2 w = wind;
    if (dot(w, w) < 1.0e-6)
        w = float2(1.0, 0.0);
    w = normalize(w);
    float2 q = float2(dot(p, w), dot(p, float2(-w.y, w.x)));
    q.x *= 0.35;
    q = SnowRotate(q, 0.63);
    return q * scale + float2(0.37, 0.11);
}

//! Perturbs the interpolated normal by the relief slope. The height is sampled once and its
//! screen-space derivatives, together with the derivatives of world position, build the
//! tangent frame: the bump then follows the camera in a resolution-independent way and needs
//! no tangents or UVs. The result is a height in metres, so `detail` reads the same on a
//! terrain chunk and on a small prop. `extraHeight` carries the coarse drift sample, which is
//! scaled by the material's `drift` before it reaches the normal.
public float3 SnowNormal(float3 worldPos, float3 normal, float2 wind, float scale, float strength, float extraHeight)
{
    float height = SnowRelief(worldPos.xy, wind, scale) * 0.12 * strength + extraHeight;
    float3 dpdx = ddx(worldPos);
    float3 dpdy = ddy(worldPos);
    float3 r1 = cross(dpdy, normal);
    float3 r2 = cross(normal, dpdx);
    float det = dot(dpdx, r1);
    float3 gradient = sign(det) * (ddx(height) * r1 + ddy(height) * r2);
    return normalize(abs(det) * normal - gradient);
}

//! Frame of the UV parameterization, rebuilt per pixel because the meshes carry no tangents.
//! `bitangent` points to the top of the image (decreasing V), not along increasing V: the
//! engine's UV origin is top-left while its normal maps are OpenGL convention (+Y up in the
//! image). A DirectX map would want the opposite bitangent.
public void SnowTangentFrame(float3 worldPos, float2 uv, float3 normal, out float3 tangent, out float3 bitangent)
{
    float3 dpdx = ddx(worldPos);
    float3 dpdy = ddy(worldPos);
    float2 duvdx = ddx(uv);
    float2 duvdy = ddy(uv);
    float3 dp2perp = cross(dpdy, normal);
    float3 dp1perp = cross(normal, dpdx);
    tangent = dp2perp * duvdx.x + dp1perp * duvdy.x;
    bitangent = -(dp2perp * duvdx.y + dp1perp * duvdy.y);
    float invmax = rsqrt(max(dot(tangent, tangent), dot(bitangent, bitangent)));
    tangent *= invmax;
    bitangent *= invmax;
}

//! The Snow005 detail normal in world space. The map is NormalGL, matching the tangent frame
//! above. An unbound sampler returns white, which is not a normal and contributes nothing.
public float3 SnowNormalMap(Sampler2D normal_map, float3 worldPos, float2 frameUv, float2 sampleUv, float3 normal,
                            float strength, float mipBias)
{
    float3 texel = normal_map.SampleBias(sampleUv, mipBias).xyz;
    if (texel.x > 0.999 && texel.y > 0.999 && texel.z > 0.999)
        return normal;
    float3 local = texel * 2.0 - 1.0;
    float3 tangent;
    float3 bitangent;
    SnowTangentFrame(worldPos, frameUv, normal, tangent, bitangent);
    return normalize(tangent * local.x * strength + bitangent * local.y * strength + normal * local.z);
}

//! Parallax occlusion mapping through the displacement height field. The mesh itself stays
//! flat; this makes the detail appear to have depth by finding where the view ray actually
//! meets the height field. The search walks from the top of the height range to the base and
//! interpolates the crossing, so the apparent relief moves smoothly instead of snapping between
//! layers. The height is sampled with explicit gradients because the UVs change inside the
//! loop, where implicit derivatives would be undefined.
public float2 SnowParallaxUV(Sampler2D displacement_map, float2 uv, float3 worldPos, float3 normal, float3 view,
                             float heightUV, float strength, float mipBias, int layers)
{
    if (strength <= 0.0 || heightUV <= 0.0 || layers <= 0)
        return uv;

    float3 tangent;
    float3 imageUp;
    SnowTangentFrame(worldPos, uv, normal, tangent, imageUp);
    // `imageUp` is the OpenGL normal-map bitangent; image V grows the other way.
    float3 viewTS = float3(dot(view, tangent), -dot(view, imageUp), dot(view, normal));
    float denom = max(viewTS.z, 0.1);
    float2 fullStep = viewTS.xy / denom * heightUV;

    float2 duvdx = ddx(uv);
    float2 duvdy = ddy(uv);
    float2 gradDx = duvdx * exp2(mipBias);
    float2 gradDy = duvdy * exp2(mipBias);

    float layerStep = 1.0 / float(layers);
    float z = 1.0;
    float2 rayUV = uv + fullStep;
    float height = displacement_map.SampleGrad(rayUV, gradDx, gradDy).r;
    float2 prevUV = rayUV;
    float prevHeight = height;
    float prevZ = z;
    for (int i = 0; i < layers && z > height; ++i)
    {
        prevUV = rayUV;
        prevHeight = height;
        prevZ = z;
        z -= layerStep;
        rayUV -= fullStep * layerStep;
        height = displacement_map.SampleGrad(rayUV, gradDx, gradDy).r;
    }
    float above = prevZ - prevHeight;
    float below = z - height;
    float crossing = saturate(above / max(above - below, 1.0e-5));
    float2 hitUV = lerp(prevUV, rayUV, crossing);

    // Once the relief is smaller than a pixel, the offset can only add noise: fade it out.
    float footprint = max(length(duvdx), length(duvdy));
    float fade = saturate(1.0 - footprint / max(heightUV, 1.0e-5));
    return lerp(uv, hitUV, strength * fade);
}

//! Height-field self-shadowing for the sun. The displaced surface is not in the TLAS, so the
//! ray-query shadow sees the flat mesh; this short march through the same displacement map
//! restores the dark crevices that make the relief read as volume. It only darkens the sun,
//! which is the light these shadows belong to; ambient occlusion stays a frame effect.
public float SnowMicroShadow(Sampler2D displacement_map, float2 uv, float2 frameUv, float3 worldPos, float3 normal,
                             float3 toLight, float heightUV, float mipBias)
{
    if (heightUV <= 0.0)
        return 1.0;

    float3 tangent;
    float3 imageUp;
    SnowTangentFrame(worldPos, frameUv, normal, tangent, imageUp);
    float3 lightTS = float3(dot(toLight, tangent), -dot(toLight, imageUp), dot(toLight, normal));
    if (lightTS.z <= 0.02)
        return 1.0;

    float2 duvdx = ddx(frameUv);
    float2 duvdy = ddy(frameUv);
    float2 gradDx = duvdx * exp2(mipBias);
    float2 gradDy = duvdy * exp2(mipBias);

    float height = displacement_map.SampleGrad(uv, gradDx, gradDy).r;
    const int kSteps = 8;
    float stepHeight = (1.0 - height) / float(kSteps);
    if (stepHeight <= 1.0e-4)
        return 1.0;
    float2 stepUV = lightTS.xy / max(lightTS.z, 0.05) * heightUV * stepHeight;

    float2 rayUV = uv;
    float rayHeight = height;
    float visibility = 1.0;
    for (int i = 1; i <= kSteps; ++i)
    {
        rayHeight += stepHeight;
        rayUV += stepUV;
        float sampleHeight = displacement_map.SampleGrad(rayUV, gradDx, gradDy).r;
        if (sampleHeight > rayHeight + 0.004)
        {
            visibility = 0.0;
            break;
        }
    }

    float footprint = max(length(duvdx), length(duvdy));
    float fade = saturate(1.0 - footprint / max(heightUV, 1.0e-5));
    return lerp(1.0, visibility, fade);
}

//! Sky visibility of loose grains from the Snow005 height field. The centre is compared with
//! four neighbours a grain radius away: a point sitting in a pit sees less sky than its rims,
//! a crest sees all of it. The result is a cheap cavity term for the ambient light, which is
//! what makes the grain read when the sun is weak; it does not replace the sun micro-shadow.
//! `maxLoss` is the most this layer may darken the ambient light; the caller sets it per scale.
public float SnowCavity(Sampler2D displacement_map, float2 uv, float radiusUV, float mipBias, float maxLoss)
{
    float h = displacement_map.SampleBias(uv, mipBias).r;
    float2 r = float2(radiusUV, 0.0);
    float neighbours = displacement_map.SampleBias(uv + r, mipBias).r +
                       displacement_map.SampleBias(uv - r, mipBias).r +
                       displacement_map.SampleBias(uv + r.yx, mipBias).r +
                       displacement_map.SampleBias(uv - r.yx, mipBias).r;
    // Only a lower centre than its surroundings is occluded: the difference is the pit depth.
    // The loss is capped by the caller: grain shading must stay blue and shallow, while the
    // broad drift layer can carry the deeper (still soft) hollows.
    return saturate(1.0 - min(max(neighbours * 0.25 - h, 0.0) * 2.0, maxLoss));
}

//! Height of the Snow005 displacement map in metres. A coarse mip keeps the broad shape and
//! lets the normal map own the fine grain; the future tessellation stage should read the map
//! itself, at the resolution the displacement actually needs.
public float SnowDisplacement(Sampler2D displacement_map, float2 uv, float mipBias, float scale)
{
    float height = displacement_map.SampleBias(uv, mipBias + 3.0).r;
    if (height > 0.999)
        return 0.0;
    return height * scale;
}

//! One layer of ice-grain glints: a world-space cell holds one micro-facet with a random tilt,
//! and the cell is only bright when that facet happens to mirror the sun into the eye. The
//! cells are world-anchored, so a stationary camera does not see the glitter crawl; the fade
//! drops the layer when a cell is smaller than a pixel, which is where it would alias into
//! noise instead of sparkle.
public float SnowSparkleLayer(float3 worldPos, float3 normal, float3 halfVector, float cells, float sun)
{
    float3 cell = floor(worldPos * cells);
    float3 random = float3(SnowHash13(cell), SnowHash13(cell + float3(19.0, 0.0, 0.0)),
                            SnowHash13(cell + float3(0.0, 37.0, 0.0)));
    float3 grain = normalize(normal + (random * 2.0 - 1.0) * 0.9);
    float glint = pow(saturate(dot(grain, halfVector)), 420.0);

    float footprint = max(length(ddx(worldPos)), length(ddy(worldPos)));
    float cellSize = 1.0 / max(cells, 1.0);
    float fade = smoothstep(1.0, 3.0, cellSize / max(footprint, 1.0e-6));
    return glint * fade * sun;
}
