// The Snow005 surface detail shared by the snow shaders.
//
// The base `Snow` shader uses the cheap part (procedural relief, the normal map and the
// scattering lobe); `SnowFull` adds the parallax march, the micro-shadow and the sparkle. Both
// entry points call these functions so the two variants cannot drift into two different snow
// looks. The texture bindings stay in each shader: the base one does not have to carry the
// displacement map it never samples.

import engine.common;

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

//! Relief height in the range 0..1 before the material scales it into metres.
//!
//! The wind direction is the x axis of a rotated frame and the x coordinate is compressed, so
//! the ridges are long along the wind and close together across it: sastrugi, not isotropic
//! bumps. The octaves are deliberately not on the same lattice multiples, or they would line
//! up into a visible grid.
public float SnowRelief(float2 p, float2 wind, float scale)
{
    float2 w = wind;
    if (dot(w, w) < 1.0e-6)
        w = float2(1.0, 0.0);
    w = normalize(w);
    float2 q = float2(dot(p, w), dot(p, float2(-w.y, w.x)));
    q.x *= 0.42;
    q *= scale;

    float h = 0.0;
    h += SnowValueNoise(q) * 0.45;
    h += SnowValueNoise(q * 2.17 + float2(13.7, 4.1)) * 0.22;
    // A ridged octave turns the smooth fbm into the sharp crests of wind-cut sastrugi: the
    // surface normal changes quickly across a crest and slowly in the trough between two, which
    // is what makes the drift readable even when its height is only a few centimetres.
    h += (1.0 - abs(2.0 * SnowValueNoise(q * 3.9 + float2(23.3, -11.7)) - 1.0)) * 0.25;
    h += SnowValueNoise(q * 10.1 + float2(-3.9, 17.2)) * 0.08;
    return h;
}

//! Perturbs the interpolated normal by the relief slope. The height is sampled once and its
//! screen-space derivatives, together with the derivatives of world position, build the
//! tangent frame: the bump then follows the camera in a resolution-independent way and needs
//! no tangents or UVs. The result is a height in metres, so `detail` reads the same on a
//! terrain chunk and on a small prop.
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
                             float heightUV, float strength, float mipBias)
{
    if (strength <= 0.0 || heightUV <= 0.0)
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

    const int kLayers = 12;
    float layerStep = 1.0 / float(kLayers);
    float z = 1.0;
    float2 rayUV = uv + fullStep;
    float height = displacement_map.SampleGrad(rayUV, gradDx, gradDy).r;
    float2 prevUV = rayUV;
    float prevHeight = height;
    float prevZ = z;
    for (int i = 0; i < kLayers && z > height; ++i)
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
