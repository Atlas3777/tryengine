// Depth prepass with world normals, drawn from the same object table and the same vertex
// path as the material shaders (`vsMainGeneric<PBRVSOutput>`): the opaque pass tests depth
// with EQUAL afterwards, so its SV_Position has to be bit-identical to this one, and reusing
// the interface is what keeps it so when the standard vertex assembly changes.
//
// One color target (the normal) plus the depth attachment. SSAO runs on that pair: it needs
// surfaces the shading pass has not visited yet, which is why the prepass is a pass of its
// own and not a mode of `Opaque`.
//
// The normal is world space; `Ssao.slang` takes it to view space with the camera matrix.

import engine.geometry;
import engine.opaque;

// Not a material: this shader writes depth and a normal, not colour, and the editor must
// never offer it in the material picker.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

struct FSOutput
{
    float4 normal : SV_Target0;
};

[shader("vertex")]
PBRVSOutput vsMain(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

[shader("fragment")]
FSOutput fsMain(PBRVSOutput input)
{
    FSOutput output;

    float3 n = input.outNormal;
    float len2 = dot(n, n);
    // A degenerate triangle interpolates a zero normal; normalizing it would put NaN into
    // the SSAO hemisphere and take the whole neighbourhood with it.
    n = len2 > 1e-12 ? n * rsqrt(len2) : float3(0.0, 0.0, 1.0);

    // Alpha carries linear view depth, in metres. SSAO reads it from this same texel, so the
    // normal and the depth can never come from two different surfaces at a silhouette — the
    // separate depth target stays for the depth test, TAA and the editor grid only.
    float4 view = mul(float4(input.outFragPos, 1.0), pc.fragment->camera->view);
    output.normal = float4(n, -view.z);
    return output;
}
