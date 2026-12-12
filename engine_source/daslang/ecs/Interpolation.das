options gen2
options relaxed_assign = false

module Interpolation shared public

//! The render side of the fixed-step scheme: every world transform is blended towards the pose
//! of the previous logical frame, so the picture moves with the display instead of jumping once
//! per 60 Hz tick.
//!
//! `UpdateWorldTransforms` composes the current pose; this pass then moves it back towards the
//! previous pose by `alpha` — the fraction of a step left in the accumulator
//! (`Physics::FixedAlpha`) — and keeps the current pose as the previous one for the next frame.
//!
//! The order is the caller's contract: exactly once per frame, after `UpdateWorldTransforms`
//! and before render. `alpha = 1` draws the current pose, which is what the editor asks for
//! while nothing is simulating.
//!
//! The blend lands inside `WorldTransform`, so Render, skinning and picking keep reading one
//! type. An application that never calls this pass still renders — just without interpolation.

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

//! Blends every entity that has both poses; the current one becomes the previous one.
[profile]
def UpdateRenderTransforms(alpha : float) {
    query() $(eid : EntityId; world : WorldTransform; prev : PrevWorldTransform) {
        let blended = Blend(prev, world, alpha)
        prev.position = world.position
        prev.rotation = world.rotation
        prev.scale = world.scale
        world.position = blended.position
        world.rotation = blended.rotation
        world.scale = blended.scale
    }
}
