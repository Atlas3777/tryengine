options gen2
options relaxed_assign = false

module Tweens shared public

//! Built-in value tweens: one entity per running tween, the value in its own component. A
//! tween is started once and advanced by `Schedule::Tick`; the value type only has to provide
//! `Lerp`. Custom types use `[Tweened]` from `Schedule` the same way.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros
require tryengine/ecs/Schedule

[Tweened, Component(transient)]
struct TweenFloat {
    value : float = 0.0f
}

[Tweened, Component(transient)]
struct TweenFloat2 {
    value : float2 = float2(0.0f, 0.0f)
}

[Tweened, Component(transient)]
struct TweenFloat3 {
    value : float3 = float3(0.0f, 0.0f, 0.0f)
}

//! Starts a float tween between two values; returns its duration so a sequence can await it.
def public Tween(owner : Entity; from : float; to : float; seconds : float;
                 curve : int = Schedule::kTweenLinear; id : int = 0) : float {
    StartTweenFloat(owner, from, to, seconds, curve, id)
    return seconds
}

//! Starts a float2 tween (a bar, a UV, a 2D direction).
def public Tween(owner : Entity; from : float2; to : float2; seconds : float;
                 curve : int = Schedule::kTweenLinear; id : int = 0) : float {
    StartTweenFloat2(owner, from, to, seconds, curve, id)
    return seconds
}

//! Starts a float3 tween (position, scale, direction, color as three lanes).
def public Tween(owner : Entity; from : float3; to : float3; seconds : float;
                 curve : int = Schedule::kTweenLinear; id : int = 0) : float {
    StartTweenFloat3(owner, from, to, seconds, curve, id)
    return seconds
}
