//! A bounding sphere: cheaper to test than a box, looser around long shapes.

const Sphere = @This();

const vector = @import("vector.zig");
const Aabb = @import("Aabb.zig");
const Mat4 = @import("Mat4.zig");
const Vec3 = vector.Vec3;

center: Vec3,
radius: f32,

/// The sphere through the corners of `box`.
pub fn fromAabb(box: Aabb) Sphere {
    return .{ .center = box.center(), .radius = vector.length(box.extent()) };
}

/// Around `points`: centered on their box, wide enough for the farthest one. Not the smallest, but close and fast.
pub fn fromPoints(points: []const Vec3) Sphere {
    const c = Aabb.fromPoints(points).center();
    var radius_squared: f32 = 0;
    for (points) |p| radius_squared = @max(radius_squared, vector.lengthSquared(p - c));
    return .{ .center = c, .radius = @sqrt(radius_squared) };
}

/// After `m`, with the radius scaled by its largest axis, so a non-uniform scale still fits inside.
pub fn transform(self: Sphere, m: Mat4) Sphere {
    var largest: f32 = 0;
    inline for (0..3) |c| largest = @max(largest, vector.lengthSquared(vector.xyz(m.cols[c])));
    return .{ .center = m.transformPoint(self.center), .radius = self.radius * @sqrt(largest) };
}
