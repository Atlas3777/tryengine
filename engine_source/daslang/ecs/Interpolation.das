options gen2
options relaxed_assign = false

module Interpolation shared public

//! The render side of the fixed-step scheme: `WorldTransform` holds the pose of the last
//! logical step, and this pass blends it towards the pose of the step before by `alpha` — the
//! fraction of a step already elapsed (`Physics::FixedAlpha`). The picture then moves with the
//! display instead of jumping once per 60 Hz tick.
//!
//! The blend lands inside `WorldTransform`, so Render, skinning and picking keep reading one
//! type. The next frame overwrites it again: the frame starts with `UpdateWorldTransforms`,
//! which composes the pose from `Transform` and thereby drops the blend.
//!
//! The two endpoints are a step apart, not a frame apart, and only a fixed tick may move them:
//! `SnapshotPrevWorldTransforms` runs inside the fixed loop, before the tick. Stamping the
//! previous pose on every frame instead makes it equal to the current pose on every frame
//! without a tick — the blend collapses into an identity, and the object stands still for a
//! whole step and then jumps. The order is the caller's contract:
//!
//! ```
//! UpdateWorldTransforms()
//! while (Physics::NextFixedStep()) {
//!     SnapshotPrevWorldTransforms()
//!     <gameplay, Physics::Step()>
//!     UpdateWorldTransforms()
//! }
//! UpdateRenderTransforms(Physics::FixedAlpha())
//! ```
//!
//! `alpha = 1` draws the current pose, which is what the editor asks for while nothing is
//! simulating.
//!
//! Motion vectors must reproject to where the pixel was **last frame**, and that is the blend
//! of the previous frame, not `PrevWorldTransform`, which holds a logical step. The pass
//! therefore shifts the drawn poses one frame forward: this frame's blend becomes
//! `LastDrawnTransform`, and what it held becomes `PrevRenderTransform` — the pose the renderer
//! reports as the previous one. Without the carry an object would report zero motion, because
//! the pose it was drawn with is also the pose it is drawn with now.

require math
require tryengine/ecs/Ecs
require tryengine/core/Profiling
require tryengine/ecs/Types

//! Between the previous pose and the current one, `alpha` of the way.
def private Blend(prev : PrevWorldTransform; world : WorldTransform; alpha : float) : WorldTransform {
    return WorldTransform(position = prev.position + (world.position - prev.position) * alpha,
                          rotation = quat_slerp(alpha, prev.rotation, world.rotation),
                          scale = prev.scale + (world.scale - prev.scale) * alpha)
}

//! Blends every entity that has both poses by `alpha` and shifts the drawn-pose history.
//! Neither interpolation endpoint changes: the previous pose belongs to the fixed loop, and the
//! current one is recomposed from `Transform`.
[profile]
def UpdateRenderTransforms(alpha : float) {
    query() $(eid : EntityId; world : WorldTransform; prev : PrevWorldTransform; drawn : PrevRenderTransform;
              last : LastDrawnTransform) {
        let blended = Blend(prev, world, alpha)
        drawn.position = last.position
        drawn.rotation = last.rotation
        drawn.scale = last.scale
        last.position = blended.position
        last.rotation = blended.rotation
        last.scale = blended.scale
        world.position = blended.position
        world.rotation = blended.rotation
        world.scale = blended.scale
    }
}
