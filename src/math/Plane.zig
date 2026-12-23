//! The points `p` with `dot(normal, p) + d == 0`. Positive distances are on the side the normal points to.

const Plane = @This();

const vector = @import("vector.zig");
const Vec3 = vector.Vec3;
const Vec4 = vector.Vec4;

normal: Vec3,
d: f32,

/// Through `point`, facing `normal`, which need not be normalized.
pub fn fromPointNormal(point: Vec3, normal: Vec3) Plane {
    const n = vector.normalize(normal);
    return .{ .normal = n, .d = -vector.dot(n, point) };
}

/// From `{ a, b, c, d }`, scaled so the normal has length 1. A zero normal stays as it is: a plane every point is in
/// front of, as the far plane of an infinite projection.
pub fn fromCoefficients(c: Vec4) Plane {
    const n = vector.xyz(c);
    const len = vector.length(n);
    if (len < 1e-12) return .{ .normal = n, .d = c[3] };
    return .{ .normal = vector.scale(n, 1 / len), .d = c[3] / len };
}

/// Signed: positive in front.
pub fn distance(self: Plane, p: Vec3) f32 {
    return vector.dot(self.normal, p) + self.d;
}
