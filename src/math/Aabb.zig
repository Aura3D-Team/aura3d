//! An axis-aligned box: the bounds of a mesh, for culling and for fitting a camera.

const Aabb = @This();

const std = @import("std");
const vector = @import("vector.zig");
const Mat4 = @import("Mat4.zig");
const Vec3 = vector.Vec3;

min: Vec3,
max: Vec3,

/// Holds nothing: `extend` it with the first point.
pub const empty: Aabb = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };

/// Whether it holds no point, not even one.
pub fn isEmpty(self: Aabb) bool {
    return @reduce(.Or, self.min > self.max);
}

/// The smallest box around `points`.
pub fn fromPoints(points: []const Vec3) Aabb {
    var box = empty;
    for (points) |p| box = box.extend(p);
    return box;
}

/// Large enough for `p` too.
pub fn extend(self: Aabb, p: Vec3) Aabb {
    return .{ .min = @min(self.min, p), .max = @max(self.max, p) };
}

/// Large enough for both.
pub fn merge(self: Aabb, other: Aabb) Aabb {
    return .{ .min = @min(self.min, other.min), .max = @max(self.max, other.max) };
}

/// The point in the middle.
pub fn center(self: Aabb) Vec3 {
    return vector.scale(self.min + self.max, 0.5);
}

/// Half the size on each axis.
pub fn extent(self: Aabb) Vec3 {
    return vector.scale(self.max - self.min, 0.5);
}

/// Whether `p` is inside or on the surface.
pub fn contains(self: Aabb, p: Vec3) bool {
    return @reduce(.And, p >= self.min) and @reduce(.And, p <= self.max);
}

/// The box around this one after `m`: the corners transformed, from the center and extent (Arvo's method).
pub fn transform(self: Aabb, m: Mat4) Aabb {
    if (self.isEmpty()) return self;
    const new_center = m.transformPoint(self.center());
    const e = self.extent();
    var new_extent: Vec3 = @splat(0);
    inline for (0..3) |c| new_extent += @abs(vector.scale(vector.xyz(m.cols[c]), e[c]));
    return .{ .min = new_center - new_extent, .max = new_center + new_extent };
}
