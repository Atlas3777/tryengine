// Contract of the opaque material pipeline: the per-fragment block the pass fills, the
// push-constant root, and the generic PBR vertex output.
//
// A material shader that uses the same push constants (the grid material, for example) imports
// this module as well, so the object table and the fragment data have one declaration on the
// Slang side and one in OpaquePass.cpp.

import engine.common;
import engine.geometry;
import engine.sky;

public struct PointLight
{
    public float4 position_inv_radius2;  // xyz = world position, w = 1 / radius^2
    public float4 radiance;              // linear colour * intensity, rgb
};

// One cascade of the sun's shadow map, mirrored by ShadowCascadeGPU in RenderCommon.hpp.
// `viewProj` is a world-to-clip orthographic transform whose depth runs 0..1 from the plane
// facing the sun to the far one, so the fragment's own depth is `clip.z` and w is always 1.
//
// `params.x` is the world size of one shadow texel, `params.y` the world depth one unit of
// the 0..1 range covers (a depth bias is divided by it), `params.zw` the camera distances
// this cascade covers, in meters.
public struct ShadowCascade
{
    public float4x4 viewProj;
    public float4   params;
};

// The frame's cascaded shadow block. The array size matches kMaxShadowCascades in
// RenderCommon.hpp: the block is a fixed-size tail of `FragmentData`, so the shader and the
// C++ side cannot disagree about its stride. `count == 0` means the sun casts no cascaded
// shadows this frame, which is also the answer when the feature is off or the sun is
// authored without shadows.
public struct ShadowData
{
    public ShadowCascade cascades[4];
    public uint  count;
    public uint  mapWidth;
    public uint  mapHeight;
    public uint  _pad;
};

// Mirrors FragmentDataGPU in OpaquePass.cpp; the pass fills the same push-constant block for
// every material shader. `sun` is appended at the end: a shader compiled before the
// directional light existed ignores it, and the block grows without moving the fields it
// already reads.
public struct FragmentData
{
    public Camera*     camera;
    public PointLight* lights;
    public uint        lightCount;
    public uint        _pad[3];
    public float4      ambientColor;
    public float4      viewPos;
    public DirectionalLight sun;
    // Negative bias on every material texture sample while the scene is rendered below the
    // target resolution. A smaller render target makes screen-space derivatives larger, so
    // the hardware picks a coarser mip and the upscaler gets detail that is already gone;
    // log2(render / target) puts the level back where it was at native resolution.
    public float       mipBias;
    // Resolution of the scene render target, in pixels. Screen-space effects that belong to
    // the material (ambient occlusion) address their textures by normalized screen
    // coordinates, and SV_Position is in these pixels.
    public float2      screenSize;
    // Alignment padding: the shadow block starts at offset 112 in C++, where the mirrored
    // struct is 16-byte aligned. Keeping the two bytes here is what makes the offsets equal
    // without a second padding rule on the C++ side.
    public float2      _tail;
    public ShadowData  shadow;
    // Atmosphere, weather, night sky and aurora of this frame. A pointer because the same
    // 52-byte block is read by the sky pass and the ray tracer, and a BDA keeps this struct
    // from growing with it; the tail padding keeps the C++ mirror 16-byte sized.
    public SkySettings* sky;
    public float2       _skyTail;
};

public struct DrawPushConstants<TFragmentData>
{
    public ObjectData*    objects;
    public TFragmentData* fragment;
};

[vk::push_constant] public DrawPushConstants<FragmentData> pc;

// --- Generic vertex stage ---

public interface IVertexOutput
{
    static This assemble(VertexContext ctx);
};

// `objectIndex` is the object's slot in the frame's object array. A plain draw passes 0 and the
// push constant already points at that one object; a batched draw would pass its instance index.
public TOutput vsMainGeneric<TOutput : IVertexOutput>(uint vertexID, uint objectIndex)
{
    ObjectData* obj = &pc.objects[objectIndex];
    Camera* camera = pc.fragment->camera;

    VertexContext ctx = VertexContext.create(vertexID, obj, camera);
    return TOutput.assemble(ctx);
}

public struct PBRVSOutput : IVertexOutput
{
    public float3 outFragPos  : TEXCOORD1;
    public float3 outNormal   : NORMAL;
    public float2 outTexCoord : TEXCOORD0;
    // Clip positions of this vertex now and in the previous frame, both without the sub-pixel
    // jitter (see `screenMotion`). Interpolated, they hand the fragment its own motion; the
    // jittered projection never appears here, which is what NGX wants.
    public float4 outCurClip  : TEXCOORD2;
    public float4 outPrevClip : TEXCOORD3;

    public float4 position    : SV_Position;

    public static PBRVSOutput assemble(VertexContext ctx)
    {
        PBRVSOutput output;

        float4 worldPos = ctx.getWorldPosition();
        output.outFragPos  = worldPos.xyz;
        output.outNormal   = ctx.getNormal();
        output.outTexCoord = ctx.getTexCoord0();
        output.outCurClip  = mul(worldPos, ctx.camera->viewProj);
        output.outPrevClip = mul(ctx.getPrevWorldPosition(), ctx.camera->prevViewProj);
        output.position    = ctx.getClipPosition(worldPos);

        return output;
    }
};
