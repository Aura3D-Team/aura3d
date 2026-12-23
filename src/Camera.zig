//! A camera: where it is, where it looks, and how it projects. Input stays in the app, which moves the camera with
//! `setPosition`, `lookAt`, `setRotation` or `orbit`.
//!
//! ```zig
//! var camera: aura3d.Camera = .perspective(.{ .aspect = 16.0 / 9.0 });
//! camera.setPosition(.{ 0, 5, 10 });
//! camera.lookAt(.{ 0, 0, 0 });
//! const view_projection = camera.viewProjection(); // to the shader, with each model matrix
//! ```
//!
//! Two ways to aim, and the latest call decides:
//! - Target: `lookAt` fixes a point, and the camera keeps facing it as it moves. `orbit` turns around it.
//! - Free look: `setRotation(yaw, pitch)`, as a first-person camera. Yaw -pi/2 with pitch 0 faces -Z.
//!
//! Angles are radians. One clip space for every backend (see `math.zig`), so there is nothing to set per backend.

const Camera = @This();

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;

position: Vec3,
aim: Aim,
/// The world's up, for building the view. Must not be parallel to the view direction.
up: Vec3,
projection: Projection,

/// Pitch stays this far from straight up or down, where yaw would mean nothing and the view would flip.
pub const max_pitch = std.math.pi / 2.0 - 0.0017;

/// What decides where the camera looks.
pub const Aim = union(enum) {
    target: Vec3,
    free: struct { yaw: f32, pitch: f32 },
};

/// How the view becomes flat.
pub const Projection = union(enum) {
    perspective: Perspective,
    orthographic: Orthographic,
};

/// Things shrink with distance.
pub const Perspective = struct {
    /// Vertical, in radians.
    fov_y: f32 = math.radians(60),
    /// Width / height.
    aspect: f32,
    /// Must be above 0. Larger is more precise.
    near: f32 = 0.1,
    /// Infinity by default, which reversed depth keeps precise.
    far: f32 = std.math.inf(f32),
};

/// No shrinking: 2D, UI, isometric views and shadow maps. A box in view space.
pub const Orthographic = struct {
    left: f32,
    right: f32,
    bottom: f32,
    top: f32,
    /// Distances in front of the camera; negative is behind it.
    near: f32 = -1,
    far: f32 = 1,
};

/// At the origin, looking down -Z.
pub fn perspective(options: Perspective) Camera {
    return .{ .position = @splat(0), .aim = .{ .target = .{ 0, 0, -1 } }, .up = .{ 0, 1, 0 }, .projection = .{
        .perspective = options,
    } };
}

/// At the origin, looking down -Z.
pub fn orthographic(options: Orthographic) Camera {
    return .{ .position = @splat(0), .aim = .{ .target = .{ 0, 0, -1 } }, .up = .{ 0, 1, 0 }, .projection = .{
        .orthographic = options,
    } };
}

/// A new width / height, as after a resize. Keeps the field of view and the depth range. An orthographic camera
/// keeps its box: set `projection` for a new one.
pub fn setAspect(self: *Camera, aspect: f32) void {
    switch (self.projection) {
        .perspective => |*p| p.aspect = aspect,
        .orthographic => {},
    }
}

/// In target mode the camera keeps facing its target from here.
pub fn setPosition(self: *Camera, position: Vec3) void {
    self.position = position;
}

/// Faces `target` from now on, however the camera moves.
pub fn lookAt(self: *Camera, target: Vec3) void {
    self.aim = .{ .target = target };
}

/// Free look: `yaw` around the world's Y, `pitch` up from the horizon, in radians. Pitch is clamped to `max_pitch`.
pub fn setRotation(self: *Camera, yaw: f32, pitch: f32) void {
    self.aim = .{ .free = .{ .yaw = yaw, .pitch = std.math.clamp(pitch, -max_pitch, max_pitch) } };
}

/// Turns around the target, keeping the distance: `yaw` around the world's Y, `pitch` up. A free-look camera first
/// takes the point one unit ahead as its target.
pub fn orbit(self: *Camera, yaw: f32, pitch: f32) void {
    const target = self.targetOrAhead();
    const offset = self.position - target;
    const radius = math.length(offset);
    if (radius == 0) return;
    const current_pitch = std.math.asin(std.math.clamp(offset[1] / radius, -1, 1));
    const current_yaw = std.math.atan2(offset[2], offset[0]);
    const new_pitch = std.math.clamp(current_pitch + pitch, -max_pitch, max_pitch);
    const new_yaw = current_yaw + yaw;
    const direction: Vec3 = .{ @cos(new_pitch) * @cos(new_yaw), @sin(new_pitch), @cos(new_pitch) * @sin(new_yaw) };
    self.position = target + math.scale(direction, radius);
    self.aim = .{ .target = target };
}

/// Moves toward the target by `amount` (away when negative), never through it.
pub fn dolly(self: *Camera, amount: f32) void {
    const target = self.targetOrAhead();
    const offset = self.position - target;
    const radius = math.length(offset);
    const new_radius = @max(radius - amount, 1e-3);
    if (radius > 0) self.position = target + math.scale(offset, new_radius / radius);
}

/// Where the camera looks, length 1.
pub fn forward(self: Camera) Vec3 {
    return switch (self.aim) {
        .target => |target| blk: {
            const delta = target - self.position;
            break :blk if (math.length(delta) > std.math.floatEps(f32)) math.normalize(delta) else .{ 0, 0, -1 };
        },
        .free => |angles| math.normalize(Vec3{
            @cos(angles.pitch) * @cos(angles.yaw),
            @sin(angles.pitch),
            @cos(angles.pitch) * @sin(angles.yaw),
        }),
    };
}

/// To the right of `forward`, level with the world, length 1.
pub fn right(self: Camera) Vec3 {
    return math.normalize(math.cross(self.forward(), self.up));
}

/// World to view space.
pub fn view(self: Camera) Mat4 {
    return .lookAt(self.position, self.position + self.forward(), self.up);
}

/// View to clip space.
pub fn projectionMatrix(self: Camera) Mat4 {
    return switch (self.projection) {
        .perspective => |p| .perspective(p.fov_y, p.aspect, p.near, p.far),
        .orthographic => |o| .orthographic(o.left, o.right, o.bottom, o.top, o.near, o.far),
    };
}

/// World to clip space: `projectionMatrix() * view()`.
pub fn viewProjection(self: Camera) Mat4 {
    return self.projectionMatrix().mul(self.view());
}

/// What the camera sees, in world space, for culling.
pub fn frustum(self: Camera) math.Frustum {
    return .fromMatrix(self.viewProjection());
}

fn targetOrAhead(self: Camera) Vec3 {
    return switch (self.aim) {
        .target => |target| target,
        .free => self.position + self.forward(),
    };
}

test "free look at yaw -pi/2 faces -Z" {
    var camera: Camera = .perspective(.{ .aspect = 1 });
    camera.setRotation(-std.math.pi / 2.0, 0);
    try std.testing.expect(math.approxEqual(camera.forward(), .{ 0, 0, -1 }, 1e-6));
    camera.setRotation(0, 10);
    try std.testing.expect(camera.aim.free.pitch < std.math.pi / 2.0);
}

test "orbit keeps the distance and the target" {
    var camera: Camera = .perspective(.{ .aspect = 1 });
    camera.setPosition(.{ 0, 0, 5 });
    camera.lookAt(.{ 0, 0, 0 });
    camera.orbit(std.math.pi / 2.0, 0.3);
    try std.testing.expectApproxEqAbs(5, math.length(camera.position), 1e-4);
    try std.testing.expect(camera.frustum().containsPoint(.{ 0, 0, 0 }));
    camera.dolly(2);
    try std.testing.expectApproxEqAbs(3, math.length(camera.position), 1e-4);
}
