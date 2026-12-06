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
    public float4x4 proj;
};

// The scene's directional light (the sun). Declared here rather than in engine.opaque
// because the sky shader has its own push-constant root and therefore cannot import
// engine.opaque; both shaders read the same 48-byte block.
//
// `direction.xyz` points from the surface toward the light (the shading vector), and
// `direction.w` is 1 when the scene has a sun. `params.x` is the shadow flag.
public struct DirectionalLight
{
    public float4 direction;
    public float4 colorIntensity;
    public float4 params;
};
