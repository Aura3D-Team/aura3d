//! Vectors are `@Vector`s, so `a + b`, `a * b` and `a * @as(Vec3, @splat(2))` work element by element. The functions
//! here take any length: `math.dot(a, b)` for a `Vec2` and a `Vec4` alike.

const std = @import("std");

/// Points, directions and colors.
pub const Vec2 = @Vector(2, f32);
pub const Vec3 = @Vector(3, f32);
pub const Vec4 = @Vector(4, f32);

/// For vectors of length 1, the cosine of the angle between them.
pub fn dot(a: anytype, b: @TypeOf(a)) f32 {
    return @reduce(.Add, a * b);
}

/// Right-handed: `cross(x, y) == z`.
pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// The square root is the cost: compare `lengthSquared` where that is enough.
pub fn length(v: anytype) f32 {
    return @sqrt(dot(v, v));
}

/// `length` before the square root.
pub fn lengthSquared(v: anytype) f32 {
    return dot(v, v);
}

/// From one point to another.
pub fn distance(a: anytype, b: @TypeOf(a)) f32 {
    return length(a - b);
}

/// `v` scaled to length 1. A zero vector stays zero instead of becoming NaN.
pub fn normalize(v: anytype) @TypeOf(v) {
    const len = length(v);
    return if (len > 0) v / @as(@TypeOf(v), @splat(len)) else v;
}

/// `a` at `t == 0`, `b` at `t == 1`.
pub fn lerp(a: anytype, b: @TypeOf(a), t: f32) @TypeOf(a) {
    return a + (b - a) * @as(@TypeOf(a), @splat(t));
}

/// Every component times `factor`.
pub fn scale(v: anytype, factor: f32) @TypeOf(v) {
    return v * @as(@TypeOf(v), @splat(factor));
}

/// The first three components.
pub fn xyz(v: Vec4) Vec3 {
    return .{ v[0], v[1], v[2] };
}

/// `v` with a fourth component.
pub fn withW(v: Vec3, w: f32) Vec4 {
    return .{ v[0], v[1], v[2], w };
}

/// Whether every component of `a` is within `tolerance` of `b`'s.
pub fn approxEqual(a: anytype, b: @TypeOf(a), tolerance: f32) bool {
    return @reduce(.And, @abs(a - b) <= @as(@TypeOf(a), @splat(tolerance)));
}

/// From degrees.
pub fn radians(deg: f32) f32 {
    return deg * std.math.pi / 180;
}

/// From radians.
pub fn degrees(rad: f32) f32 {
    return rad * 180 / std.math.pi;
}
