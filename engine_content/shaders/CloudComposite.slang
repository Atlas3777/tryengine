// Composite the half-resolution volumetric deck over the finished scene.
//
// The cloud pass produces premultiplied light and the linear view depth of the first cloud.
// Here those are blended over `SceneColor` with ONE / ONE_MINUS_SRC_ALPHA, so the result is
// `scene * transmittance + cloud`. The scene depth is linearized with the same projection as
// TAA, and the cloud is discarded when it lies behind the surface: a mountain that sticks out
// of the deck keeps covering the cloud, while a camera above the deck sees clouds below it.

public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[[vk::binding(0, 0)]]
Sampler2D cloud_color;
[[vk::binding(1, 0)]]
Sampler2D cloud_depth;
[[vk::binding(2, 0)]]
Sampler2D scene_depth;

struct CloudCompositePushConstants
{
    float screenWidth;
    float screenHeight;
    float cloudWidth;
    float cloudHeight;
    // Linear-depth reconstruction from the projection: z_linear = m32 / (ndc_z + m22).
    float depthM22;
    float depthM32;
};

[vk::push_constant] CloudCompositePushConstants pc;

struct VSOutput
{
    float4 position : SV_Position;
};

struct FSOutput
{
    float4 color : SV_Target0;
};

[shader("vertex")]
VSOutput vsMain(uint vertexID : SV_VertexID)
{
    VSOutput output;
    float2 corner = float2((vertexID << 1) & 2, vertexID & 2);
    output.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return output;
}

[shader("fragment")]
FSOutput fsMain(VSOutput input)
{
    float2 uv = input.position.xy / float2(pc.screenWidth, pc.screenHeight);
    // Five-tap low-pass of the half-resolution cloud map. The volume is a low-frequency medium,
    // and the filter hides the per-texel step dither that would otherwise read as a 2x2 pixel
    // grid after the bilinear upsample. Depth stays unfiltered so silhouettes remain crisp.
    float2 cloudTexel = 1.0 / float2(pc.cloudWidth, pc.cloudHeight);
    float4 cloud = cloud_color.Sample(uv) * 0.40;
    cloud += cloud_color.Sample(uv + float2(cloudTexel.x, 0.0)) * 0.15;
    cloud += cloud_color.Sample(uv - float2(cloudTexel.x, 0.0)) * 0.15;
    cloud += cloud_color.Sample(uv + float2(0.0, cloudTexel.y)) * 0.15;
    cloud += cloud_color.Sample(uv - float2(0.0, cloudTexel.y)) * 0.15;
    float transmittance = cloud.a;
    if (transmittance >= 0.9995)
        discard;

    float cloudLinear = cloud_depth.Sample(uv).r;
    float rawDepth = scene_depth.Sample(uv).r;
    // Sky pixels are at the near edge of the far plane; treat them as infinitely far so a deck
    // at 6 km still appears beyond the scene's finite far plane.
    float sceneLinear = rawDepth >= 0.999999 ? 1.0e20 : pc.depthM32 / (rawDepth + pc.depthM22);
    if (cloudLinear >= sceneLinear)
        discard;

    FSOutput output;
    output.color = float4(cloud.rgb, 1.0 - transmittance);
    return output;
}
