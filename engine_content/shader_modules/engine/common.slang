// Camera block shared by shaders that take the view/projection through a BDA pointer.
//
// Shader modules are plain sources: they have no .meta, no guid and no artifact. The editor
// adds engine_content/shader_modules to the Slang session's search paths, so a shader imports
// this file as `import engine.common;`.
//
// Every declaration an importing shader uses must be public. Unlike a shader file compiled as
// a standalone module, a module's top-level declarations and struct members are internal by
// default.

public struct Camera
{
    public float4x4 view;
    // Projection of the current frame with the sub-pixel jitter folded in. Rendering reads
    // this one: the jitter is what gives the upscaler its extra samples.
    public float4x4 proj;
    // The same projection without the jitter, and the previous frame's version of it. Motion
    // vectors are computed from these two, so they describe where the surface was rather
    // than where the sample point hopped: NGX wants unjittered vectors and removes the
    // jitter itself, through the offset it is given at Evaluate.
    public float4x4 viewProj;
    public float4x4 prevViewProj;
};

// Screen motion of a clip position, previous to current, in normalized device coordinates.
// NGX turns that into pixels with the scale it is given (half the render size per axis), so
// the shader needs no resolution of its own. Vulkan's NDC has +Y down, the same as the pixel
// space NGX expects, so neither axis is flipped here.
public float2 screenMotion(float4 curClip, float4 prevClip)
{
    // A plane that reaches behind the eye has vertices whose w is at (or across) zero. After
    // clipping the ratio is still evaluated at the near plane, but a fragment can land on a w
    // that is not finite; one NaN then covers the whole surface and the temporal history
    // rejects it everywhere. A surface that cannot be projected has not moved as far as the
    // reprojection is concerned.
    if (curClip.x != curClip.x || curClip.y != curClip.y || curClip.w != curClip.w ||
        prevClip.x != prevClip.x || prevClip.y != prevClip.y || prevClip.w != prevClip.w ||
        abs(curClip.w) < 1e-6 || abs(prevClip.w) < 1e-6)
        return float2(0.0, 0.0);
    return prevClip.xy / prevClip.w - curClip.xy / curClip.w;
}

// The scene's directional light (the sun). Declared here rather than in engine.opaque
// because the sky shader has its own push-constant root and therefore cannot import
// engine.opaque; both shaders read the same 28-byte block.
//
// `direction.xyz` points from the surface toward the light (the shading vector), and
// `direction.w` is 1 when the scene has a sun. `params.x` is the shadow flag.
public struct DirectionalLight
{
    public float4 direction;    // xyz points toward the light, w = 1 when the scene has a sun
    public uint   color;        // RGBA8, sRGB-encoded (see engine/color.slang)
    public float  intensity;
    public float  castShadows;  // 1 = the sun casts ray-query shadows
};

// Material-field attributes. The importer reads them from Slang reflection and the material
// editor turns them into widgets; they never reach SPIR-V.
//
// Slang resolves a user attribute by name in the module that declares its type, so an
// imported declaration is not enough — these two must be declared in the module that uses
// them. They live here anyway because every material shader already imports
// `engine.common`, and imports make an attribute visible one level deep: keep the names
// lowercase (`colorAttribute`, not `ColorAttribute`), otherwise `[color]` is not resolved.
[__AttributeUsage(_AttributeTargets.Var)]
public struct colorAttribute {}

//! `[range(min, max)]` on a float or int uniform: the editor shows a bounded widget.
//!
//! The optional third argument is the widget's curve: the slider position travels as
//! `(value - min) / (max - min)` raised to that power, while the stored value stays linear for
//! the shader. Roughness uses 2, because the eye sees `alpha = roughness²`, so a linear slider
//! spends most of its travel in a range that barely changes the image.
[__AttributeUsage(_AttributeTargets.Var)]
public struct rangeAttribute
{
    public float min;
    public float max;
    public float curve = 1.0;
};
