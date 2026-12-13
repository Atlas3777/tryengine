// Depth-only pass of the sun's cascaded shadow map.
//
// It draws the frame's object list with the same vertex path as the material shaders, once
// per cascade, into one layer of a depth array. No color target and no fragment work: the
// shadow map holds distances to the sun, and the shading pass does the comparing.
//
// The cascade transform arrives as the camera block of the push constants, so the vertex path
// is the one `vsMainGeneric<PBRVSOutput>` already implements: `CsmPass` fills `camera->view`
// with the light view and `camera->proj` with the cascade's orthographic projection. That is
// the whole trick, and it is why this shader and `Depth.slang` cannot drift apart from the
// material vertex stage.
//
// Not a material: the editor must never offer it in the material picker.

import engine.geometry;
import engine.opaque;

// Not a material: the editor must never offer it in the material picker, and the mask below
// is the "not a material for a mesh" value the importer knows.
public static const uint MESH_ATTRIBUTES = 0xFFFFFFFEu;

[shader("vertex")]
PBRVSOutput vsMain(uint vertexID : SV_VertexID, uint objectIndex : SV_InstanceID)
{
    return vsMainGeneric<PBRVSOutput>(vertexID, objectIndex);
}

// No color attachments: the fragment stage writes the depth it was rasterized at and nothing
// else. Slang still needs the entry point, because the target is compiled as a full graphics
// program.
[shader("fragment")]
void fsMain(PBRVSOutput input)
{
}
