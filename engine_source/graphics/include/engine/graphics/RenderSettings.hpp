#pragma once

namespace tryengine::graphics {

//! Display switches of the renderer that are not a property of any object and are not a
//! per-material effect. They live in one system so a pass reads them from the engine instead
//! of every consumer re-plumbing a flag through the frame.
struct RenderSettings {
    //! Draw opaque geometry as polygon edges instead of filled triangles. Needs the
    //! `fillModeNonSolid` device feature; the editor toggles it from the View menu, and the
    //! lab uses it as the "draw in lines" mode of the primitive zoo.
    bool wireframe = false;

    //! Replace the raster image with a ray-traced preview of the same scene. A full-screen
    //! trace at a low sample count: a viewing mode, not the game path.
    bool ray_trace = false;

    //! Blend the traced preview into a persistent history instead of showing one frame. The
    //! image then refines while the camera stands still, at the cost of a lag while it moves,
    //! so it is off unless asked for: the tracer on its own is the interactive view.
    bool ray_trace_accumulate = false;
};

}  // namespace tryengine::graphics
