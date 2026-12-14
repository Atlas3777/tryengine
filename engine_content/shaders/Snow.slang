// Snow: the snow-cover material. It is the engine's PBR material plus the three things that
// make a snow surface read as snow instead of white plastic:
//
//   * multiple scattering: a wrapped diffuse term brightens the terminator, where a plain
//     Lambert lobe would go black;
//   * forward scattering: light that enters the snow behind the viewer's gaze emerges toward
//     the sun, so a low sun makes the field glow in the direction of the light;
//   * sparkle: individual ice grains mirror the sun through their own normal, which is a
//     higher-frequency specular lobe than the surface roughness alone can produce.
//
// The surface has two scales. The broad wind-shaped relief is a procedural height field sampled
// in world space, so any snow mesh gets the same sastrugi regardless of UVs. On top of it sits
// the Snow005 detail set: Color, Roughness, the OpenGL normal map and the displacement height.
// The normal map carries the fine grain that the procedural field cannot, while the displacement
// map adds its low-frequency massing now and is what a future tessellation stage will displace.
// The same height is used to build the normal here, so its strength is a height in metres, not
// an arbitrary bump scale.

import engine.common;
import engine.color;
import engine.geometry;
import engine.lighting;
import engine.opaque;
import engine.sky;
import engine.frame;

// The snow field is sampled in world space, so the mesh needs only its normal.
public static const uint MESH_ATTRIBUTES = ATTR_BIT_NORMAL;

[[vk::binding(0, 1)]]
cbuffer SnowUBO
{
    [color]
    uint  albedo_color;
    [range(0.0, 1.0)]
    float roughness;
    //! Strength of the multiple/forward scattering; 0 is a plain Lambert snow.
    [range(0.0, 2.0)]
    float scatter;
    //! Strength of the glitter layer; 0 turns the grains off.
    [range(0.0, 2.0)]
    float sparkle;
    //! Grain cells per metre. A cell is one crystal-like micro-facet.
    [range(1.0, 128.0)]
    float sparkle_scale;
    //! Multiplier of the procedural relief height.
    [range(0.0, 2.0)]
    float detail;
    //! Base frequency of the relief, cycles per metre.
    [range(0.1, 4.0)]
    float detail_scale;
    //! Horizontal wind direction, x/y in world space. Stretches the sastrugi along the wind.
    float2 wind;
    //! Tiles of the detail maps per metre of world X/Y.
    [range(0.0, 4.0)]
    float uv_scale;
    //! Strength of the Snow005 normal map. Zero keeps only the procedural relief.
    [range(0.0, 2.0)]
    float normal_strength;
    //! Height amplitude of the displacement map in metres, used as the broad shape now.
    [range(0.0, 2.0)]
    float displacement_scale;
    //! Strength of the parallax occlusion layer; 0 keeps the old normal-only detail.
    [range(0.0, 1.0)]
    float parallax;
    //! Maps the mid-grey Snow005 albedo scan to fresh-snow reflectance.
    [range(0.0, 8.0)]
    float color_gain;
};

// The Snow005 detail maps. They are sampled through a world-space X/Y projection scaled by
// `uv_scale`; an unbound sampler reads the engine's white default, which every consumer here
// treats as neutral.
[[vk::binding(1, 1)]]
Sampler2D color_map;

[[vk::binding(2, 1)]]
Sampler2D roughness_map;

[[vk::binding(3, 1)]]
Sampler2D normal_map;

[[vk::binding(4, 1)]]
Sampler2D displacement_map;

// ============================================================================
// PROCEDURAL SNOW SURFACE
// ============================================================================

// Integer lattice hash. The coordinate is already an integer lattice point; truncation of a
// negative value wraps into the same 32-bit domain, which is exactly the repeat the noise
// wants, and the multiply-xor chain keeps neighbouring cells unrelated.
float Hash12(float2 p)
{
    uint x = uint(int(p.x));
    uint y = uint(int(p.y));
    uint h = x * 374761393u + y * 668265263u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 0x00FFFFFFu) / 16777215.0;
}

float Hash13(float3 p)
{
    uint x = uint(int(p.x));
    uint y = uint(int(p.y));
    uint z = uint(int(p.z));
    uint h = x * 374761393u + y * 668265263u + z * 2147483647u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 0x00FFFFFFu) / 16777215.0;
}

float ValueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = Hash12(i);
    float b = Hash12(i + float2(1.0, 0.0));
    float c = Hash12(i + float2(0.0, 1.0));
    float d = Hash12(i + float2(1.0, 1.0));
    return lerp(lerp(a, b, u.x), lerp(c, d, u.x), u.y);
}

//! Relief height in the range 0..1 before the material scales it into metres.
//!
//! The wind direction is the x axis of a rotated frame and the x coordinate is compressed, so
//! the ridges are long along the wind and close together across it: sastrugi, not isotropic
//! bumps. The octaves are deliberately not on the same lattice multiples, or they would line
//! up into a visible grid.
float SnowRelief(float2 p, float2 wind, float scale)
{
    float2 w = wind;
    if (dot(w, w) < 1.0e-6)
        w = float2(1.0, 0.0);
    w = normalize(w);
    float2 q = float2(dot(p, w), dot(p, float2(-w.y, w.x)));
    q.x *= 0.42;
    q *= scale;

    float h = 0.0;
    h += ValueNoise(q) * 0.45;
    h += ValueNoise(q * 2.17 + float2(13.7, 4.1)) * 0.22;
    // A ridged octave turns the smooth fbm into the sharp crests of wind-cut sastrugi: the
    // surface normal changes quickly across a crest and slowly in the trough between two, which
    // is what makes the drift readable even when its height is only a few centimetres.
    h += (1.0 - abs(2.0 * ValueNoise(q * 3.9 + float2(23.3, -11.7)) - 1.0)) * 0.25;
    h += ValueNoise(q * 10.1 + float2(-3.9, 17.2)) * 0.08;
    return h;
}

//! Perturbs the interpolated normal by the relief slope. The height is sampled once and its
//! screen-space derivatives, together with the derivatives of world position, build the
//! tangent frame: the bump then follows the camera in a resolution-independent way and needs
//! no tangents or UVs. The result is a height in metres, so `detail` reads the same on a
//! terrain chunk and on a small prop.
float3 SnowNormal(float3 worldPos, float3 normal, float2 wind, float scale, float strength, float extraHeight)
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
void SnowTangentFrame(float3 worldPos, float2 uv, float3 normal, out float3 tangent, out float3 bitangent)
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
float3 SnowNormalMap(float3 worldPos, float2 frameUv, float2 sampleUv, float3 normal, float strength, float mipBias)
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
float2 SnowParallaxUV(float2 uv, float3 worldPos, float3 normal, float3 view, float heightUV, float strength,
                      float mipBias)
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
float SnowMicroShadow(float2 uv, float2 frameUv, float3 worldPos, float3 normal, float3 toLight,
                       float heightUV, float mipBias)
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
float SnowDisplacement(float2 uv, float mipBias, float scale)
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
float SparkleLayer(float3 worldPos, float3 normal, float3 halfVector, float cells, float sun)
{
    float3 cell = floor(worldPos * cells);
    float3 random = float3(Hash13(cell), Hash13(cell + float3(19.0, 0.0, 0.0)),
                            Hash13(cell + float3(0.0, 37.0, 0.0)));
    float3 grain = normalize(normal + (random * 2.0 - 1.0) * 0.9);
    float glint = pow(saturate(dot(grain, halfVector)), 420.0);

    float footprint = max(length(ddx(worldPos)), length(ddy(worldPos)));
    float cellSize = 1.0 / max(cells, 1.0);
    float fade = smoothstep(1.0, 3.0, cellSize / max(footprint, 1.0e-6));
    return glint * fade * sun;
}

// ============================================================================
// ENTRY POINTS
// ============================================================================

[shader("vertex")]
PBRVSOutput mainVS(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

struct SnowFragOutput
{
    float4 color  : SV_Target0;
    float2 motion : SV_Target1;
};

[shader("fragment")]
#if !defined(TRY_NO_RAY_TRACING)
[require(spirv, spvRayQueryKHR)]
#endif
SnowFragOutput fsMain(PBRVSOutput input)
{
    // ---- 1. Surface ----
    // The detail maps are projected from world X/Y, not from the mesh UV: the vertex stream
    // stores UVs as half floats, and a tiled coordinate (80 tiles across the valley) would lose
    // most of its precision before the sampler sees it. World coordinates are full float and
    // make neighbouring terrain chunks meet without a UV seam.
    float2 uvBase = input.outFragPos.xy * uv_scale;
    float3 N = normalize(input.outNormal);
    float3 V = normalize(pc.fragment->viewPos.xyz - input.outFragPos);
    float2 uv = SnowParallaxUV(uvBase, input.outFragPos, N, V, displacement_scale * uv_scale, parallax,
                               pc.fragment->mipBias);
    float3 tint = UnpackColor(albedo_color).rgb;
    float3 color_sample = color_map.SampleBias(uv, pc.fragment->mipBias).rgb;
    // White is the engine's unbound sampler default, not a colour the scan can contain, so an
    // absent map falls back to the tint without the snow-brightness multiplier.
    bool hasColorMap = !(color_sample.r > 0.999 && color_sample.g > 0.999 && color_sample.b > 0.999);
    float3 albedo = color_sample * tint * (hasColorMap ? color_gain : 1.0);
    float surfaceRoughness = roughness * roughness_map.SampleBias(uv, pc.fragment->mipBias).r;
    Surface surface = MakeSurface(albedo, surfaceRoughness, 0.0, 0.0, 1.0);

    float3 Nrelief = SnowNormal(input.outFragPos, N, wind, detail_scale, detail,
                                SnowDisplacement(uv, pc.fragment->mipBias, displacement_scale));
    float3 Nmap = SnowNormalMap(input.outFragPos, uvBase, uv, N, normal_strength, pc.fragment->mipBias);
    float3 Ndetail = normalize(Nrelief + (Nmap - N));

    // ---- 2. Sky light ----
    SkySettings sky = *pc.fragment->sky;
    DirectionalLight sunLight = pc.fragment->sun;
    bool hasSun = sunLight.direction.w > 0.5;
    float3 toLight = hasSun ? normalize(sunLight.direction.xyz) : NO_SUN_DIRECTION;
    float3 sunRadiance = UnpackColorRgb(sunLight.color) * sunLight.intensity;
    float3 sun = SkySunLight(sky, toLight, sunRadiance);

    float2 screenUv = input.position.xy / pc.fragment->screenSize;
    float ao = ao_map.Sample(screenUv).r;
    float3 ambient = AmbientDiffuse(surface, SkyAmbient(sky, Ndetail, toLight, sunRadiance)) +
                     AmbientSpecular(surface, Ndetail, V, sky, toLight, sunRadiance);
    float3 color = ambient * ao;

    // ---- 3. Point lights ----
    DirectTerms terms = MakeDirectTerms(surface, Ndetail, V);
    for (uint i = 0; i < pc.fragment->lightCount; i++)
    {
        PointLight light = pc.fragment->lights[i];
        float3 toPoint = light.position_inv_radius2.xyz - input.outFragPos;
        float dist2 = max(dot(toPoint, toPoint), 1e-8);
        float q = dist2 * light.position_inv_radius2.w;
        if (q >= 1.0)
            continue;

        float invDist = rsqrt(dist2);
        float3 L = toPoint * invDist;
        if (dot(Ndetail, L) <= 0.0)
            continue;

        float window = 1.0 - q * q;
        float attenuation = window * window * invDist * invDist;
        color += EvaluateDirect(terms, L, light.radiance.rgb * attenuation, 1.0);
    }

    // ---- 4. The sun, with the snow's scattering ----
    if (hasSun)
    {
        float3 L = toLight;
        float ndl = dot(Ndetail, L);
        float ndlClamped = saturate(ndl);
        // The wrap reaches below the geometric terminator; the rays there still run, because a
        // crest lit from behind is the snow's brightest edge rather than a black one. Beyond
        // the wrap the surface is unlit and neither the scatter nor the glitter can fire.
        const float wrap = 0.45;
        bool needsShadow = ndl > 0.0 || (scatter > 0.0 && ndl > -wrap);
        float visibility = needsShadow ? sunShadow(input.outFragPos, N, L) : 0.0;
        if (visibility > 0.0)
            visibility *= SnowMicroShadow(uv, uvBase, input.outFragPos, N, L, displacement_scale * uv_scale,
                                          pc.fragment->mipBias);

        color += EvaluateDirect(terms, L, sun, ndl > 0.0 ? visibility : 0.0);

        if (scatter > 0.0)
        {
            float wrapped = saturate((ndl + wrap) / (1.0 + wrap));
            // Only the energy Lambert does not already give: the wrapped lobe replaces the
            // terminator, it does not double the lit face.
            float wrapGlow = max(wrapped - ndlClamped, 0.0);
            // Light entering the surface behind the line of sight and leaving toward the eye.
            // The phase is strongest when the view and the sun are on opposite sides of the
            // surface normal, which is the backlit field.
            float forward = pow(saturate(dot(-L, V)), 4.0);
            float phase = wrapGlow + forward * wrapped * 0.35;
            color += albedo * sun * (phase * scatter / PI_VALUE) * visibility;
        }

        if (sparkle > 0.0)
        {
            float3 H = normalize(L + V);
            float glints = SparkleLayer(input.outFragPos, Ndetail, H, sparkle_scale, visibility) +
                           SparkleLayer(input.outFragPos + float3(0.37, 0.19, 0.53), Ndetail, H,
                                        sparkle_scale * 0.63, visibility);
            // A grain is a mirror: its highlight is white and far above the diffuse snow, so
            // it lands in the bloom without moving the average brightness of the field.
            color += sun * glints * sparkle * 5.0;
        }
    }

    SnowFragOutput output;
    output.color = float4(color, 1.0);
    output.motion = screenMotion(input.outCurClip, input.outPrevClip);
    return output;
}
