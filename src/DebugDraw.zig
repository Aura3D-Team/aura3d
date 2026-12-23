//! Lines in the world, to see what a technique is doing: bounds, light ranges, frustums, axes. Shapes are kept until
//! `draw`, which empties the list; the lines live in the frame's upload ring.
//!
//! ```zig
//! var debug: aura3d.DebugDraw = try .init(&gpu, gpa, .{ .color = gpu.surfaceFormat(), .depth = .depth32_float });
//! defer debug.deinit(&gpu);
//! // each frame:
//! try debug.box(mesh.bounds.box, model, aura3d.DebugDraw.green);
//! try debug.sphere(light.position, light.range, aura3d.DebugDraw.yellow);
//! // in the scene's pass, after the opaque meshes:
//! try debug.draw(&gpu, &pass, camera.viewProjection());
//! ```
//!
//! With a depth format, lines hide behind what is in front of them and write no depth. Without one, or with
//! `is_on_top`, they show through everything. Lines are one pixel wide.

const DebugDraw = @This();

const std = @import("std");
const zender = @import("zender");
const shaders = @import("shaders");
const math = @import("math.zig");

const Handle = zender.Handle;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;

allocator: std.mem.Allocator,
vertices: std.ArrayList(Vertex),
layout: Handle(.bind_group_layout),
pipeline: Handle(.graphics_pipeline),
group: ?Handle(.bind_group),

/// Mirrors `Vertex` in `shaders/debug_draw.wgsl`.
const Vertex = extern struct { position: [3]f32, color: [4]u8 };

/// Linear, with straight alpha.
pub const Color = [4]f32;
pub const white: Color = .{ 1, 1, 1, 1 };
pub const red: Color = .{ 1, 0.05, 0.05, 1 };
pub const green: Color = .{ 0.05, 1, 0.1, 1 };
pub const blue: Color = .{ 0.1, 0.25, 1, 1 };
pub const yellow: Color = .{ 1, 0.8, 0.05, 1 };

/// Vertices the shader sees at once: 64 KiB, the size every backend can bind. Even, so no line is cut in two.
const chunk = 4096;

/// Of the pass the lines are drawn in.
pub const Target = struct {
    color: zender.TextureFormat,
    depth: ?zender.TextureFormat = null,
    samples: u32 = 1,
    is_on_top: bool = false,
};

pub fn init(gpu: anytype, allocator: std.mem.Allocator, target: Target) !DebugDraw {
    const layout = try gpu.createBindGroupLayout(.{
        .entries = &.{ .{ .uniform = .{ .dynamic = true } }, .{ .storage = .{ .dynamic = true } } },
        .label = "debug lines",
    });
    errdefer gpu.destroy(layout) catch {};
    const pipeline = try gpu.createGraphicsPipeline(.{
        .shader = shaders.debug_draw,
        .topology = .line_list,
        .raster = .{
            .colors = &.{.{ .format = target.color, .blend = .premultiplied }},
            .depth = if (target.depth) |format| .{
                .format = format,
                .write = false,
                // Lines on a surface, such as a box around a cube, show.
                .compare = if (target.is_on_top) .always else .greater_or_equal,
            } else null,
            .samples = target.samples,
            .cull = .none,
        },
        .bind_group_layouts = &.{layout},
        .label = "debug lines",
    });
    return .{ .allocator = allocator, .vertices = .empty, .layout = layout, .pipeline = pipeline, .group = null };
}

pub fn deinit(self: *DebugDraw, gpu: anytype) void {
    if (self.group) |group| gpu.destroy(group) catch {};
    gpu.destroy(self.pipeline) catch {};
    gpu.destroy(self.layout) catch {};
    self.vertices.deinit(self.allocator);
    self.* = undefined;
}

/// One line, until the next `draw`.
pub fn line(self: *DebugDraw, from: Vec3, to: Vec3, color: Color) std.mem.Allocator.Error!void {
    var bytes: [4]u8 = undefined;
    for (&bytes, color) |*byte, channel| byte.* = @intFromFloat(@round(std.math.clamp(channel, 0, 1) * 255));
    try self.vertices.appendSlice(self.allocator, &.{
        .{ .position = from, .color = bytes },
        .{ .position = to, .color = bytes },
    });
}

/// The edges of `bounds`, moved by `transform`: `Mat4.identity` for bounds already in the world.
pub fn box(self: *DebugDraw, bounds: math.Aabb, transform: Mat4, color: Color) std.mem.Allocator.Error!void {
    if (bounds.isEmpty()) return;
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| corner.* = transform.transformPoint(.{
        if (i & 1 == 0) bounds.min[0] else bounds.max[0],
        if (i & 2 == 0) bounds.min[1] else bounds.max[1],
        if (i & 4 == 0) bounds.min[2] else bounds.max[2],
    });
    try self.edges(corners, color);
}

/// Three circles, one around each axis.
pub fn sphere(self: *DebugDraw, center: Vec3, radius: f32, color: Color) std.mem.Allocator.Error!void {
    try self.circle(center, .{ 1, 0, 0 }, .{ 0, 1, 0 }, radius, color);
    try self.circle(center, .{ 0, 1, 0 }, .{ 0, 0, 1 }, radius, color);
    try self.circle(center, .{ 0, 0, 1 }, .{ 1, 0, 0 }, radius, color);
}

/// Around `center`, in the plane of `u` and `v`: two directions of length 1 at a right angle.
pub fn circle(self: *DebugDraw, center: Vec3, u: Vec3, v: Vec3, radius: f32, color: Color) std.mem.Allocator.Error!void {
    const segments = 48;
    var previous = center + math.scale(u, radius);
    for (1..segments + 1) |i| {
        const angle = @as(f32, @floatFromInt(i)) / segments * 2 * std.math.pi;
        const next = center + math.scale(u, radius * @cos(angle)) + math.scale(v, radius * @sin(angle));
        try self.line(previous, next, color);
        previous = next;
    }
}

/// A spot light's reach: `angle` from the axis, `length` along `direction` (length 1).
pub fn cone(self: *DebugDraw, tip: Vec3, direction: Vec3, length: f32, angle: f32, color: Color) std.mem.Allocator.Error!void {
    const aside: Vec3 = if (@abs(direction[1]) < 0.99) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    const u = math.normalize(math.cross(direction, aside));
    const v = math.cross(direction, u);
    const center = tip + math.scale(direction, length * @cos(angle));
    const radius = length * @sin(angle);
    try self.circle(center, u, v, radius, color);
    for ([4]Vec3{ u, -u, v, -v }) |side| try self.line(tip, center + math.scale(side, radius), color);
}

/// Red, green and blue along the X, Y and Z of `transform`.
pub fn axes(self: *DebugDraw, transform: Mat4, length: f32) std.mem.Allocator.Error!void {
    const origin = transform.transformPoint(.{ 0, 0, 0 });
    try self.line(origin, transform.transformPoint(.{ length, 0, 0 }), red);
    try self.line(origin, transform.transformPoint(.{ 0, length, 0 }), green);
    try self.line(origin, transform.transformPoint(.{ 0, 0, length }), blue);
}

/// What the camera of `view_projection` sees. One without a far plane is cut `reach` past its near plane.
pub fn frustum(self: *DebugDraw, view_projection: Mat4, reach: f32, color: Color) std.mem.Allocator.Error!void {
    const inverse = view_projection.inverse();
    var corners: [8]Vec3 = undefined;
    for (0..4) |i| {
        const x: f32 = if (i & 1 == 0) -1 else 1;
        const y: f32 = if (i & 2 == 0) -1 else 1;
        // Reversed depth: near is 1, far is 0. An infinite far plane lands on w = 0, a direction rather than a point.
        const near = project(inverse, .{ x, y, 1, 1 }).?;
        corners[i] = near;
        corners[i + 4] = project(inverse, .{ x, y, 0, 1 }) orelse blk: {
            const halfway = project(inverse, .{ x, y, 0.5, 1 }).?;
            break :blk near + math.scale(math.normalize(halfway - near), reach);
        };
    }
    try self.edges(corners, color);
}

/// Lines every meter on the ground around the origin, `half_size` to each side.
pub fn grid(self: *DebugDraw, half_size: u32, color: Color) std.mem.Allocator.Error!void {
    const reach: f32 = @floatFromInt(half_size);
    for (0..2 * half_size + 1) |i| {
        const at = @as(f32, @floatFromInt(i)) - reach;
        try self.line(.{ at, 0, -reach }, .{ at, 0, reach }, color);
        try self.line(.{ -reach, 0, at }, .{ reach, 0, at }, color);
    }
}

/// Records every line added since the last call into `pass`, which must match the `Target` of `init`, and empties the
/// list.
pub fn draw(self: *DebugDraw, gpu: anytype, pass: anytype, view_projection: Mat4) !void {
    defer self.vertices.clearRetainingCapacity();
    if (self.vertices.items.len == 0) return;
    const camera = try gpu.upload(view_projection.toArray());
    if (self.group == null) self.group = try gpu.createBindGroup(.{ .layout = self.layout, .entries = &.{
        .{ .buffer = .{ .buffer = camera.buffer, .size = @sizeOf([16]f32) } },
        .{ .buffer = .{ .buffer = camera.buffer, .size = chunk * @sizeOf(Vertex) } },
    }, .label = "debug lines" });
    try pass.setPipeline(self.pipeline);
    var rest: []const Vertex = self.vertices.items;
    while (rest.len > 0) {
        const count = @min(rest.len, chunk);
        // A whole chunk, though the last is not full: the size bound is fixed.
        const slice = try gpu.alloc(Vertex, chunk);
        @memcpy(slice.items[0..count], rest[0..count]);
        // lint: allow(missing_errdefer) this memory belongs to the frame
        try pass.setBindGroup(0, self.group.?, &.{ camera.offset, slice.offset });
        pass.draw(.{ .vertices = @intCast(count) });
        rest = rest[count..];
    }
}

/// The 12 edges between corners numbered by their bits: 1 for x, 2 for y, 4 for z.
fn edges(self: *DebugDraw, corners: [8]Vec3, color: Color) std.mem.Allocator.Error!void {
    for (0..8) |i| for ([3]usize{ 1, 2, 4 }) |bit| {
        if (i & bit == 0) try self.line(corners[i], corners[i | bit], color);
    };
}

/// Null for a point at infinity.
fn project(matrix: Mat4, point: math.Vec4) ?Vec3 {
    const out = matrix.mulVec(point);
    if (@abs(out[3]) < 1e-6) return null;
    return math.scale(math.xyz(out), 1 / out[3]);
}

test "a frustum without a far plane ends at its reach" {
    const allocator = std.testing.allocator;
    var debug: DebugDraw = .{ .allocator = allocator, .vertices = .empty, .layout = .none, .pipeline = .none, .group = null };
    defer debug.vertices.deinit(allocator);
    try debug.frustum(.perspective(math.radians(90), 1, 0.5, std.math.inf(f32)), 10, white);
    try std.testing.expectEqual(24, debug.vertices.items.len);
    var deepest: f32 = 0;
    for (debug.vertices.items) |vertex| {
        try std.testing.expect(std.math.isFinite(vertex.position[2]) and vertex.position[2] < 0);
        deepest = @min(deepest, vertex.position[2]);
    }
    // Along the corner of a 90 degree view, 10 meters go 10 / sqrt(3) deep.
    try std.testing.expectApproxEqAbs(-0.5 - 10.0 / @sqrt(3.0), deepest, 1e-3);
}
