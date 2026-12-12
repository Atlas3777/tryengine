options gen2
options relaxed_assign = false

module BenchSpline shared public

//! The benchmark camera path: a closed Catmull-Rom loop through control points, sampled by a
//! normalized parameter. It is authored in code, not loaded, because the path is part of the
//! measurement: an identical path on every run is what makes two numbers comparable.
//!
//! Sampling is uniform in the loop parameter, not by arc length. The benchmark wants a fixed
//! sequence of camera positions, not a constant speed, so a cheaper curve is the correct one.

require math
require daslib/math_boost

struct public SplinePath {
    points : array<float3>
}

//! A ring of `count` points at `radius` (x/y) around `center`, with the height waving between
//! `base_z` and `base_z + rise`. A ring keeps the scene in view from every side, and the wave
//! gives the depth buffer and the shadow rays both a near and a far pass.
def public Ring(center : float3; radius : float; rise : float; count : int) : SplinePath {
    var path : SplinePath
    let total = max(3, count)
    for (i in range(total)) {
        let angle = 2.0 * PI * float(i) / float(total)
        let height = center.z + rise * 0.5 * (1.0 + sin(2.0 * angle))
        path.points |> push(float3(center.x + radius * cos(angle), center.y + radius * sin(angle), height))
    }
    return <- path
}

//! The curve point at `t`, wrapped into the loop. One segment is one Catmull-Rom span, so a
//! non-integer `t` lands between two control points.
def public Sample(path : SplinePath; t : float) : float3 {
    let count = length(path.points)
    if (count == 0) {
        return float3(0.0, 0.0, 0.0)
    }
    if (count == 1) {
        return path.points[0]
    }

    let wrapped = t - floor(t)
    let scaled = wrapped * float(count)
    let index = int(floor(scaled))
    let f = scaled - float(index)
    let i0 = (index - 1 + count) % count
    let i1 = index % count
    let i2 = (index + 1) % count
    let i3 = (index + 2) % count

    let p0 = path.points[i0]
    let p1 = path.points[i1]
    let p2 = path.points[i2]
    let p3 = path.points[i3]

    let f2 = f * f
    let f3 = f2 * f
    return 0.5 * (2.0 * p1 + (p2 - p0) * f + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * f2 +
                  (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * f3)
}

//! Rotation that makes the entity's local +Y (the camera forward, as `FillCamera` reads it)
//! point from `from` toward `to`, with local +Z as up. Two axis rotations in the order the
//! transform composition expects: pitch around local X first, then yaw around the world +Z.
def public LookRotation(from : float3; to : float3) : float4 {
    let delta = to - from
    let length_xy = sqrt(delta.x * delta.x + delta.y * delta.y)
    let yaw = atan2(-delta.x, delta.y)
    let pitch = length_xy > 0.0001 ? atan2(delta.z, length_xy) : 0.0
    let q_yaw = quat_from_unit_vec_ang(float3(0.0, 0.0, 1.0), yaw)
    let q_pitch = quat_from_unit_vec_ang(float3(1.0, 0.0, 0.0), pitch)
    return normalize(quat_mul(q_yaw, q_pitch))
}
