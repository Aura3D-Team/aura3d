//! What a camera sees: six planes facing inward, for culling.

const Frustum = @This();

const std = @import("std");
const vector = @import("vector.zig");
const Mat4 = @import("Mat4.zig");
const Plane = @import("Plane.zig");
const Aabb = @import("Aabb.zig");
const Sphere = @import("Sphere.zig");

/// Left, right, bottom, top, near, far.
planes: [6]Plane,

/// From `projection * view`, for clip-space depth from 0 to 1 with near at 1 (reversed), as `Mat4.perspective`
/// makes it. In world space; give `projection` alone for view space. Gribb and Hartmann's method: each plane is a sum
/// of rows of the matrix.
pub fn fromMatrix(view_projection: Mat4) Frustum {
    const t = view_projection.transpose().cols; // the rows
    return .{
        .planes = .{
            .fromCoefficients(t[3] + t[0]),
            .fromCoefficients(t[3] - t[0]),
            .fromCoefficients(t[3] + t[1]),
            .fromCoefficients(t[3] - t[1]),
            // Reversed depth: near is depth <= 1, far is depth >= 0.
            .fromCoefficients(t[3] - t[2]),
            .fromCoefficients(t[2]),
        },
    };
}

/// Whether `p` is inside or on the border.
pub fn containsPoint(self: Frustum, p: vector.Vec3) bool {
    for (self.planes) |plane| {
        if (plane.distance(p) < 0) return false;
    }
    return true;
}

/// Whether any of the sphere may be visible. Conservative: near a corner it can say yes for one that is not.
pub fn intersectsSphere(self: Frustum, sphere: Sphere) bool {
    for (self.planes) |plane| {
        if (plane.distance(sphere.center) < -sphere.radius) return false;
    }
    return true;
}

/// Whether any of the box may be visible: for each plane, tests the corner farthest along its normal.
pub fn intersectsAabb(self: Frustum, box: Aabb) bool {
    for (self.planes) |plane| {
        const positive = @select(f32, plane.normal >= @as(vector.Vec3, @splat(0)), box.max, box.min);
        if (plane.distance(positive) < 0) return false;
    }
    return true;
}

/// `intersectsAabb` for many boxes, 8 at a time: several times faster. `visible` is as long as `boxes`.
pub fn cull(self: Frustum, boxes: []const Aabb, visible: []bool) void {
    const Lanes = @Vector(8, f32);
    var i: usize = 0;
    while (i + 8 <= boxes.len) : (i += 8) {
        // One vector per axis, with that coordinate of all 8.
        var min: [3]Lanes = undefined;
        var max: [3]Lanes = undefined;
        inline for (0..3) |axis| inline for (0..8) |lane| {
            min[axis][lane] = boxes[i + lane].min[axis];
            max[axis][lane] = boxes[i + lane].max[axis];
        };
        var inside: @Vector(8, bool) = @splat(true);
        for (self.planes) |plane| {
            var distance: Lanes = @splat(plane.d);
            inline for (0..3) |axis| {
                const positive = if (plane.normal[axis] >= 0) max[axis] else min[axis];
                distance += positive * @as(Lanes, @splat(plane.normal[axis]));
            }
            // As above, so that a box that is not a number stays visible here too.
            inside = inside & !(distance < @as(Lanes, @splat(0)));
        }
        visible[i..][0..8].* = inside;
    }
    for (boxes[i..], visible[i..]) |box, *is_visible| is_visible.* = self.intersectsAabb(box);
}

test "a frustum keeps what is in front of the camera" {
    const projection: Mat4 = .perspective(std.math.pi / 2.0, 1, 0.1, 100);
    const view: Mat4 = .lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    const frustum = fromMatrix(projection.mul(view));
    try std.testing.expect(frustum.containsPoint(.{ 0, 0, 0 }));
    try std.testing.expect(!frustum.containsPoint(.{ 0, 0, 20 })); // behind the camera
    try std.testing.expect(!frustum.containsPoint(.{ 0, 0, -200 })); // past far
    try std.testing.expect(!frustum.intersectsSphere(.{ .center = .{ 50, 0, 0 }, .radius = 1 }));
    try std.testing.expect(frustum.intersectsAabb(.{ .min = .{ 9, -1, -1 }, .max = .{ 12, 1, 1 } })); // straddles the edge
}
