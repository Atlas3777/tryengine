// Packed colours.
//
// A colour crosses the C++ boundary as one 32-bit word: four channels, eight bits each,
// RGBA, sRGB-encoded. The material UBO, the light records and the trace material all store
// it that way, so the decode lives here and nowhere else. Alpha is opacity and stays linear;
// only the colour channels go through the sRGB transfer function.

public float3 SrgbToLinear(float3 srgb)
{
    float3 low = srgb / 12.92;
    float3 high = pow((srgb + 0.055) / 1.055, 2.4);
    // step() is 1 below the knee, so the lerp picks the low branch there.
    return lerp(high, low, step(srgb, float3(0.04045)));
}

//! RGBA8 word to linear RGBA. `srgb` is the byte value over 255; alpha is already linear.
public float4 UnpackColor(uint rgba)
{
    float4 srgb = float4(float(rgba & 0xFFu), float((rgba >> 8u) & 0xFFu), float((rgba >> 16u) & 0xFFu),
                         float((rgba >> 24u) & 0xFFu)) *
                  (1.0 / 255.0);
    return float4(SrgbToLinear(srgb.rgb), srgb.a);
}

//! The colour without the opacity, the common case for lights and albedo tints.
public float3 UnpackColorRgb(uint rgba)
{
    return UnpackColor(rgba).rgb;
}
