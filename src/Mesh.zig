//! Geometry on the CPU, ready for the GPU: one stream per attribute and 32-bit indices, as shaders pull vertices from
//! storage buffers by index (zender has no vertex layouts). Positions are packed as `[3]f32`; in WGSL read them as
//! `array<f32>` at `3 * index`, since `array<vec3<f32>>` would pad each one to 16 bytes.
//!
//! ```zig
//! const layout = try aura3d.Mesh.createLayout(&gpu); // once, for every mesh
//! var cube = try aura3d.Mesh.cube(gpa);
//! defer cube.deinit(gpa);
//! var buffers = try cube.upload(&gpu, layout);
//! defer buffers.deinit(&gpu);
//! // in a pass: pass.setBindGroup(0, buffers.group, &.{}), then buffers.draw(&pass)
//! ```
//!
//! Vertex shaders read the streams with `src/shaders/mesh.wgsl`.
//!
//! Counter-clockwise triangles face out, as zender culls. UV (0, 0) is the top-left of an image.

const Mesh = @This();

const std = @import("std");
const zender = @import("zender");
const math = @import("math.zig");
const Vec3 = math.Vec3;

positions: [][3]f32,
/// One per position, length 1.
normals: [][3]f32,
/// One per position.
uvs: [][2]f32,
/// One per position, or empty for white.
colors: [][4]f32,
/// Three per triangle.
indices: []u32,
bounds: Bounds,

/// The same points in a box and in a sphere, in the mesh's own space.
pub const Bounds = struct { box: math.Aabb, sphere: math.Sphere };

/// Which copies of a mesh a draw makes: the shader's `instance_index` counts from `first`.
pub const Instances = struct { first: u32 = 0, count: u32 = 1 };

/// The streams on the GPU.
pub const Buffers = struct {
    positions: zender.Handle(.buffer),
    normals: zender.Handle(.buffer),
    uvs: zender.Handle(.buffer),
    colors: zender.Handle(.buffer),
    indices: zender.Handle(.buffer),
    /// The streams, as `shaders/mesh.wgsl` reads them at group 0.
    group: zender.Handle(.bind_group),
    index_count: u32,
    bounds: Bounds,

    /// Through `gpu.destroy`, so frames still in flight keep them until they are done.
    pub fn deinit(self: *Buffers, gpu: anytype) void {
        gpu.destroy(self.group) catch {};
        inline for (.{ self.positions, self.normals, self.uvs, self.colors, self.indices }) |handle| gpu.destroy(handle) catch {};
        self.* = undefined;
    }

    /// Every triangle of each instance. The pipeline and `group` must be set.
    pub fn draw(self: *const Buffers, pass: anytype, instances: Instances) !void {
        try pass.setIndexBuffer(self.indices, 0, .uint32);
        pass.drawIndexed(.{ .indices = self.index_count, .instances = instances.count, .first_instance = instances.first });
    }
};

/// The layout of `Buffers.group`: positions, normals, UVs and colors, read-only storage at bindings 0 to 3. One for
/// every mesh; destroy it with `gpu.destroy` after them.
pub fn createLayout(gpu: anytype) !zender.Handle(.bind_group_layout) {
    return gpu.createBindGroupLayout(.{
        .entries = &@as([4]zender.bind_group.Layout.Entry, @splat(.{ .storage = .{} })),
        .label = "mesh streams",
    });
}

/// Takes ownership of the streams, which must come from `allocator`, and computes the bounds.
pub fn fromOwned(
    positions: [][3]f32,
    normals: [][3]f32,
    uvs: [][2]f32,
    colors: [][4]f32,
    indices: []u32,
) Mesh {
    var mesh: Mesh = .{
        .positions = positions,
        .normals = normals,
        .uvs = uvs,
        .colors = colors,
        .indices = indices,
        .bounds = undefined,
    };
    mesh.bounds = mesh.computeBounds();
    return mesh;
}

pub fn deinit(self: *Mesh, allocator: std.mem.Allocator) void {
    allocator.free(self.positions);
    allocator.free(self.normals);
    allocator.free(self.uvs);
    allocator.free(self.colors);
    allocator.free(self.indices);
    self.* = undefined;
}

/// The length of every stream.
pub fn vertexCount(self: Mesh) usize {
    return self.positions.len;
}

/// Creates one GPU buffer per stream, filled now, and their group for `layout` (from `createLayout`). The caller calls
/// `Buffers.deinit`.
pub fn upload(self: Mesh, gpu: anytype, layout: zender.Handle(.bind_group_layout)) !Buffers {
    const positions = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(self.positions), .label = "positions" });
    errdefer gpu.destroy(positions) catch {};
    const normals = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(self.normals), .label = "normals" });
    errdefer gpu.destroy(normals) catch {};
    const uvs = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(self.uvs), .label = "uvs" });
    errdefer gpu.destroy(uvs) catch {};
    // A buffer cannot be empty: one white entry says that there are none. See `meshColor` in mesh.wgsl.
    const shown: []const [4]f32 = if (self.colors.len > 0) self.colors else &.{.{ 1, 1, 1, 1 }};
    const colors = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(shown), .label = "colors" });
    errdefer gpu.destroy(colors) catch {};
    const indices = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(self.indices), .label = "indices" });
    errdefer gpu.destroy(indices) catch {};
    const group = try gpu.createBindGroup(.{ .layout = layout, .entries = &.{
        .{ .buffer = .{ .buffer = positions } },
        .{ .buffer = .{ .buffer = normals } },
        .{ .buffer = .{ .buffer = uvs } },
        .{ .buffer = .{ .buffer = colors } },
    }, .label = "mesh streams" });
    return .{
        .positions = positions,
        .normals = normals,
        .uvs = uvs,
        .colors = colors,
        .indices = indices,
        .group = group,
        .index_count = @intCast(self.indices.len),
        .bounds = self.bounds,
    };
}

/// From the positions as they are now. After changing them, store the result in `bounds`.
pub fn computeBounds(self: Mesh) Bounds {
    var box: math.Aabb = .empty;
    for (self.positions) |p| box = box.extend(p);
    if (box.isEmpty()) return .{ .box = box, .sphere = .{ .center = @splat(0), .radius = 0 } };
    const center = box.center();
    var radius_squared: f32 = 0;
    for (self.positions) |p| radius_squared = @max(radius_squared, math.lengthSquared(@as(Vec3, p) - center));
    return .{ .box = box, .sphere = .{ .center = center, .radius = @sqrt(radius_squared) } };
}

/// Smooth normals from the triangles: each vertex gets the sum of its faces' normals, weighted by their area.
pub fn generateNormals(self: *Mesh) void {
    @memset(self.normals, .{ 0, 0, 0 });
    var i: usize = 0;
    while (i + 2 < self.indices.len) : (i += 3) {
        const corners = self.indices[i..][0..3];
        if (@max(corners[0], corners[1], corners[2]) >= self.positions.len) continue;
        const p0: Vec3 = self.positions[corners[0]];
        const face = math.cross(@as(Vec3, self.positions[corners[1]]) - p0, @as(Vec3, self.positions[corners[2]]) - p0);
        for (corners) |corner| self.normals[corner] = @as(Vec3, self.normals[corner]) + face;
    }
    for (self.normals) |*normal| {
        const n: Vec3 = normal.*;
        normal.* = if (math.length(n) > 0) math.normalize(n) else .{ 0, 1, 0 };
    }
}

/// A cube of size 1 centered on the origin, with a normal and full UVs per face.
pub fn cube(allocator: std.mem.Allocator) std.mem.Allocator.Error!Mesh {
    const Face = struct { normal: [3]f32, corners: [4][3]f32 };
    const faces = [6]Face{
        .{ .normal = .{ 0, 0, 1 }, .corners = .{ .{ -0.5, -0.5, 0.5 }, .{ 0.5, -0.5, 0.5 }, .{ 0.5, 0.5, 0.5 }, .{ -0.5, 0.5, 0.5 } } },
        .{ .normal = .{ 0, 0, -1 }, .corners = .{ .{ 0.5, -0.5, -0.5 }, .{ -0.5, -0.5, -0.5 }, .{ -0.5, 0.5, -0.5 }, .{ 0.5, 0.5, -0.5 } } },
        .{ .normal = .{ -1, 0, 0 }, .corners = .{ .{ -0.5, -0.5, -0.5 }, .{ -0.5, -0.5, 0.5 }, .{ -0.5, 0.5, 0.5 }, .{ -0.5, 0.5, -0.5 } } },
        .{ .normal = .{ 1, 0, 0 }, .corners = .{ .{ 0.5, -0.5, 0.5 }, .{ 0.5, -0.5, -0.5 }, .{ 0.5, 0.5, -0.5 }, .{ 0.5, 0.5, 0.5 } } },
        .{ .normal = .{ 0, 1, 0 }, .corners = .{ .{ -0.5, 0.5, 0.5 }, .{ 0.5, 0.5, 0.5 }, .{ 0.5, 0.5, -0.5 }, .{ -0.5, 0.5, -0.5 } } },
        .{ .normal = .{ 0, -1, 0 }, .corners = .{ .{ -0.5, -0.5, -0.5 }, .{ 0.5, -0.5, -0.5 }, .{ 0.5, -0.5, 0.5 }, .{ -0.5, -0.5, 0.5 } } },
    };
    var builder = try Builder.init(allocator, 24, 36);
    errdefer builder.deinit();
    for (faces) |face| {
        const base = builder.count;
        for (face.corners, quad_uvs) |corner, uv| builder.vertex(corner, face.normal, uv);
        builder.quad(base);
    }
    return builder.finish();
}

/// A sphere of diameter 1 centered on the origin: latitude and longitude rings, 8 * `detail` and 16 * `detail` of
/// them. UVs wrap once around, with the seam at +X.
pub fn sphere(allocator: std.mem.Allocator, detail: u32) std.mem.Allocator.Error!Mesh {
    const level = @max(detail, 1);
    const stacks = 8 * level;
    const sectors = 16 * level;
    var builder = try Builder.init(allocator, (stacks + 1) * (sectors + 1), 6 * stacks * sectors);
    errdefer builder.deinit();
    for (0..stacks + 1) |i| {
        const v = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(stacks));
        const phi = std.math.pi * (0.5 - v);
        for (0..sectors + 1) |j| {
            const u = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(sectors));
            const theta = 2 * std.math.pi * u;
            const normal: [3]f32 = .{ @cos(phi) * @cos(theta), @sin(phi), @cos(phi) * @sin(theta) };
            builder.vertex(math.scale(@as(Vec3, normal), 0.5), normal, .{ u, v });
        }
    }
    for (0..stacks) |i| {
        for (0..sectors) |j| {
            const top: u32 = @intCast(i * (sectors + 1) + j);
            const bottom: u32 = top + sectors + 1;
            // The rings at the poles shrink to a point: one triangle per sector there.
            if (i != 0) builder.triangle(top, top + 1, bottom);
            if (i != stacks - 1) builder.triangle(top + 1, bottom + 1, bottom);
        }
    }
    return builder.finish();
}

/// A square of size 1 on the XZ plane, facing +Y: a floor.
pub fn plane(allocator: std.mem.Allocator) std.mem.Allocator.Error!Mesh {
    var builder = try Builder.init(allocator, 4, 6);
    errdefer builder.deinit();
    const corners = [4][3]f32{ .{ -0.5, 0, 0.5 }, .{ 0.5, 0, 0.5 }, .{ 0.5, 0, -0.5 }, .{ -0.5, 0, -0.5 } };
    for (corners, quad_uvs) |corner, uv| builder.vertex(corner, .{ 0, 1, 0 }, uv);
    builder.quad(0);
    return builder.finish();
}

/// A square of size 1 on the XY plane, facing +Z: a sprite or a screen.
pub fn quad(allocator: std.mem.Allocator) std.mem.Allocator.Error!Mesh {
    var builder = try Builder.init(allocator, 4, 6);
    errdefer builder.deinit();
    const corners = [4][3]f32{ .{ -0.5, -0.5, 0 }, .{ 0.5, -0.5, 0 }, .{ 0.5, 0.5, 0 }, .{ -0.5, 0.5, 0 } };
    for (corners, quad_uvs) |corner, uv| builder.vertex(corner, .{ 0, 0, 1 }, uv);
    builder.quad(0);
    return builder.finish();
}

/// For corners in counter-clockwise order from the bottom-left: the bottom of an image is v = 1.
const quad_uvs = [4][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } };

/// Fills the streams of a primitive whose sizes are known in advance.
const Builder = struct {
    allocator: std.mem.Allocator,
    positions: [][3]f32,
    normals: [][3]f32,
    uvs: [][2]f32,
    indices: []u32,
    count: u32 = 0,
    index_count: usize = 0,

    fn init(allocator: std.mem.Allocator, vertices: usize, indices: usize) std.mem.Allocator.Error!Builder {
        const positions = try allocator.alloc([3]f32, vertices);
        errdefer allocator.free(positions);
        const normals = try allocator.alloc([3]f32, vertices);
        errdefer allocator.free(normals);
        const uvs = try allocator.alloc([2]f32, vertices);
        errdefer allocator.free(uvs);
        return .{
            .allocator = allocator,
            .positions = positions,
            .normals = normals,
            .uvs = uvs,
            .indices = try allocator.alloc(u32, indices),
        };
    }

    fn deinit(self: *Builder) void {
        self.allocator.free(self.indices);
        self.allocator.free(self.uvs);
        self.allocator.free(self.normals);
        self.allocator.free(self.positions);
    }

    fn vertex(self: *Builder, position: [3]f32, normal: [3]f32, uv: [2]f32) void {
        self.positions[self.count] = position;
        self.normals[self.count] = normal;
        self.uvs[self.count] = uv;
        self.count += 1;
    }

    fn triangle(self: *Builder, a: u32, b: u32, c: u32) void {
        self.indices[self.index_count..][0..3].* = .{ a, b, c };
        self.index_count += 3;
    }

    /// Two triangles over four corners in counter-clockwise order.
    fn quad(self: *Builder, base: u32) void {
        self.triangle(base, base + 1, base + 2);
        self.triangle(base + 2, base + 3, base);
    }

    /// Gives back what was not used, so `Mesh.deinit` frees the right lengths.
    fn finish(self: *Builder) std.mem.Allocator.Error!Mesh {
        const indices = try self.allocator.realloc(self.indices, self.index_count);
        return .fromOwned(self.positions, self.normals, self.uvs, &.{}, indices);
    }
};

test "primitives face out and fit their bounds" {
    const allocator = std.testing.allocator;
    inline for (.{ "cube", "plane", "quad" }) |name| {
        var mesh = try @field(Mesh, name)(allocator);
        defer mesh.deinit(allocator);
        try expectFacingOut(mesh);
    }
    var ball = try sphere(allocator, 1);
    defer ball.deinit(allocator);
    try expectFacingOut(ball);
    try std.testing.expectApproxEqAbs(0.5, ball.bounds.sphere.radius, 1e-5);
}

/// Each triangle's winding agrees with its vertices' normals.
fn expectFacingOut(mesh: Mesh) !void {
    var i: usize = 0;
    while (i < mesh.indices.len) : (i += 3) {
        const a: Vec3 = mesh.positions[mesh.indices[i]];
        const face = math.cross(@as(Vec3, mesh.positions[mesh.indices[i + 1]]) - a, @as(Vec3, mesh.positions[mesh.indices[i + 2]]) - a);
        if (math.length(face) < 1e-9) continue;
        try std.testing.expect(math.dot(face, mesh.normals[mesh.indices[i]]) > 0);
    }
}
