//! What every lit example needs around its shader: the bindings of `lit.wgsl`, the basic shapes, materials and a depth
//! buffer.
//!
//! ```zig
//! const crates = try lit.place(gpu, models); // once per frame, for as many passes as draw them
//! try pass.setPipeline(pipeline);
//! try lit.begin(gpu, &pass, &camera, &lighting, &.{}, &.{});
//! try lit.draw(&pass, lit.shapes.getPtrConst(.cube), &material, crates);
//! ```
//!
//! Objects of one mesh and material are cheapest together, in one `place` and one `draw`: `Batch` sorts them so.

const Lit = @This();

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const pbr = @import("pbr.zig");
const WindowTarget = @import("WindowTarget.zig");

const Gpu = aura3d.host.Gpu;
const Handle = zender.Handle;
const Mat4 = aura3d.math.Mat4;
const Buffers = aura3d.Mesh.Buffers;
const LayoutEntry = zender.bind_group.Layout.Entry;
const GroupEntry = zender.bind_group.Group.Entry;

mesh_layout: Handle(.bind_group_layout),
frame_layout: Handle(.bind_group_layout),
instance_layout: Handle(.bind_group_layout),
skin_layout: Handle(.bind_group_layout),
/// Made at the first use: they point into the upload ring, which `gpu.upload` names.
frame_group: ?Handle(.bind_group) = null,
/// Every object of `place`, also for passes with a shader of their own.
instance_group: ?Handle(.bind_group) = null,
materials: pbr.Materials,
shapes: std.enums.EnumArray(Shape, Buffers),
depth: WindowTarget = .{},

pub const Shape = enum { cube, sphere, plane };

const Frame = extern struct { view_projection: [16]f32, camera_position: [4]f32 };
/// Room for the matrices of this frame's objects: the first is the instance `first`.
pub const Room = struct { models: []Mat4, first: u32 };

/// Group 2 has the camera and the lights at 0 and 1. The shader's own bindings there follow: `extras`.
const max_extras = 6;

pub fn init(gpu: *Gpu, allocator: std.mem.Allocator, extras: []const LayoutEntry) !Lit {
    const dynamic: LayoutEntry = .{ .uniform = .{ .dynamic = true } };
    var frame_entries: [2 + max_extras]LayoutEntry = undefined;
    frame_entries[0..2].* = .{ dynamic, dynamic };
    @memcpy(frame_entries[2..][0..extras.len], extras);
    const mesh_layout = try aura3d.Mesh.createLayout(gpu);

    var shapes: std.enums.EnumArray(Shape, Buffers) = .initUndefined();
    inline for (.{ .cube, .sphere, .plane }, .{ .{}, .{3}, .{} }) |shape, detail| {
        var mesh = try @call(.auto, @field(aura3d.Mesh, @tagName(shape)), .{allocator} ++ detail);
        defer mesh.deinit(allocator);
        shapes.set(shape, try mesh.upload(gpu, mesh_layout));
    }
    return .{
        .mesh_layout = mesh_layout,
        .frame_layout = try gpu.createBindGroupLayout(.{ .entries = frame_entries[0 .. 2 + extras.len], .label = "frame" }),
        .instance_layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .storage = .{} }}, .label = "instances" }),
        .skin_layout = try gpu.createBindGroupLayout(.{ .entries = &.{
            .{ .storage = .{ .dynamic = true } },
            .{ .storage = .{} },
            .{ .storage = .{} },
        }, .label = "skinned draw" }),
        .materials = try .init(gpu, allocator),
        .shapes = shapes,
    };
}

pub fn deinit(self: *Lit, gpu: *Gpu) void {
    self.depth.deinit(gpu);
    for (&self.shapes.values) |*buffers| buffers.deinit(gpu);
    if (self.frame_group) |group| gpu.destroy(group) catch {};
    if (self.instance_group) |group| gpu.destroy(group) catch {};
    self.materials.deinit(gpu);
    for ([_]Handle(.bind_group_layout){ self.skin_layout, self.instance_layout, self.frame_layout, self.mesh_layout }) |layout| {
        gpu.destroy(layout) catch {};
    }
}

/// `skinned` moves vertices by the joints of a skin: see `GltfScene`.
pub fn createPipeline(self: *const Lit, gpu: *Gpu, shader: zender.Shader, format: zender.TextureFormat, vertices: enum { static, skinned }) !Handle(.graphics_pipeline) {
    return gpu.createGraphicsPipeline(.{
        .shader = shader,
        .vertex_entry = if (vertices == .skinned) "vs_skinned" else "vs_main",
        .raster = .{ .colors = &.{.{ .format = format }}, .depth = .{} },
        .bind_group_layouts = &.{
            // Next to each other what changes most: groups that change together are bound in one call.
            self.mesh_layout,
            self.materials.layout,
            self.frame_layout,
            if (vertices == .skinned) self.skin_layout else self.instance_layout,
        },
        .label = "lit",
    });
}

/// Binds the camera, the lights and the shader's own `extras`, with an offset for each dynamic one. The extras must
/// name the same resources every frame.
pub fn begin(
    self: *Lit,
    gpu: *Gpu,
    pass: *Gpu.RenderPass,
    camera: *const aura3d.Camera,
    lighting: *const pbr.Lighting,
    extras: []const GroupEntry,
    extra_offsets: []const u32,
) !void {
    const eye = camera.position;
    const frame = try gpu.upload(Frame{ .view_projection = camera.viewProjection().toArray(), .camera_position = .{ eye[0], eye[1], eye[2], 1 } });
    const lights = try gpu.upload(lighting.*);
    if (self.frame_group == null) {
        var entries: [2 + max_extras]GroupEntry = undefined;
        entries[0..2].* = .{
            .{ .buffer = .{ .buffer = frame.buffer, .size = @sizeOf(Frame) } },
            .{ .buffer = .{ .buffer = lights.buffer, .size = @sizeOf(pbr.Lighting) } },
        };
        @memcpy(entries[2..][0..extras.len], extras);
        self.frame_group = try gpu.createBindGroup(.{ .layout = self.frame_layout, .entries = entries[0 .. 2 + extras.len], .label = "frame" });
    }
    var offsets: [2 + max_extras]u32 = undefined;
    offsets[0..2].* = .{ frame.offset, lights.offset };
    @memcpy(offsets[2..][0..extra_offsets.len], extra_offsets);
    try pass.setBindGroup(2, self.frame_group.?, offsets[0 .. 2 + extra_offsets.len]);
    try pass.setBindGroup(3, try self.instancesIn(gpu, frame.buffer), &.{});
}

/// Sends the matrices of objects for this frame.
pub fn place(self: *Lit, gpu: *Gpu, models: []const Mat4) !aura3d.Mesh.Instances {
    const room = try self.reserve(gpu, models.len);
    @memcpy(room.models, models);
    return .{ .first = room.first, .count = @intCast(models.len) };
}

/// `place` for matrices the caller writes. Reading them back is slow.
pub fn reserve(self: *Lit, gpu: *Gpu, count: usize) !Room {
    // Allocations start at a multiple of a matrix, so the one binding finds them by index.
    comptime std.debug.assert(zender.Capabilities.alignment % @sizeOf(Mat4) == 0);
    const slice = try gpu.alloc(Mat4, count);
    _ = try self.instancesIn(gpu, slice.buffer);
    return .{ .models = slice.items, .first = slice.offset / @sizeOf(Mat4) };
}

/// The group with every placed object. `uploads` is the upload buffer.
fn instancesIn(self: *Lit, gpu: *Gpu, uploads: Handle(.buffer)) !Handle(.bind_group) {
    if (self.instance_group == null) self.instance_group = try gpu.createBindGroup(.{ .layout = self.instance_layout, .entries = &.{
        .{ .buffer = .{ .buffer = uploads } },
    }, .label = "instances" });
    return self.instance_group.?;
}

/// After `begin`. With a skinned pipeline, group 3 is the skin's and `instances` one.
pub fn draw(_: *const Lit, pass: *Gpu.RenderPass, buffers: *const Buffers, material: *const pbr.Material, instances: aura3d.Mesh.Instances) !void {
    try pass.setBindGroup(0, buffers.group, &.{});
    try pass.setBindGroup(1, material.group, &.{});
    try buffers.draw(pass, instances);
}
