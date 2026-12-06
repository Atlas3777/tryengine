import engine.common;
import engine.geometry;

// Picking is an editor pass over a generated object table, not a mesh material.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

// Mirrors `PickingObjectGPU` in PickingPass.cpp. `geometry` is `engine.geometry`'s
// `GeometryPointers`, so the attribute unpack helpers apply here too.
struct PickingObjectData
{
    float4x4    model;
    uint64_t    entity_id;
    GeometryPointers geometry;
    float4x4*   palette;
    uint        jointCount;
    uint        _pad;
};

struct PushConstants
{
    PickingObjectData* objects;
    Camera*            camera;
};

[vk::push_constant] PushConstants pc;

struct VSOutput
{
    nointerpolation uint64_t entity_id : ENTITY_ID;
    float4          position  : SV_Position;
};

[shader("vertex")]
VSOutput mainVS(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    PickingObjectData obj = pc.objects[objectIndex];
    Camera camera = *pc.camera;

    float4 p = float4(obj.geometry.positions[vertexID], 1.0);

    // A skinned mesh is picked where it is drawn, not in its bind pose: the palette is the
    // same one the opaque pass uses, and the model matrix is identity for those draws.
    if (obj.jointCount > 0u)
    {
        uint flags  = obj.geometry.attribute_flags;
        uint base   = vertexID * (obj.geometry.attribute_stride >> 2u);
        uint jointWord  = obj.geometry.attributes[base + getAttributeDwordOffset(flags, ATTR_BIT_JOINTS0)];
        uint weightWord = obj.geometry.attributes[base + getAttributeDwordOffset(flags, ATTR_BIT_WEIGHTS0)];

        uint4 j = uint4(jointWord & 0xFFu, (jointWord >> 8u) & 0xFFu,
                        (jointWord >> 16u) & 0xFFu, (jointWord >> 24u) & 0xFFu);
        float4 w = unpackUnorm4x8(weightWord);
        float  sum = w.x + w.y + w.z + w.w;
        if (sum > 1e-5) w *= 1.0 / sum;

        float4x4 skin = w.x * obj.palette[j.x] + w.y * obj.palette[j.y]
                      + w.z * obj.palette[j.z] + w.w * obj.palette[j.w];
        p = mul(p, skin);
    }

    float4 worldPos = mul(p, obj.model);

    VSOutput output;
    output.position = mul(mul(worldPos, camera.view), camera.proj);
    output.entity_id = obj.entity_id;
    return output;
}

[shader("fragment")]
uint2 mainFS(VSOutput input) : SV_Target
{
    // Раскладываем uint64_t на два uint32_t для формата R32G32_UINT
    uint low  = uint(input.entity_id & 0xFFFFFFFF);
    uint high = uint(input.entity_id >> 32);

    return uint2(low, high);
}
