//! Thousands of flat, textured rectangles in one draw: sprites, particles, tiles. The app writes them once, straight into
//! memory the GPU reads.
//!
//! ```zig
//! const batch = try Quads.alloc(gpu, 1000);
//! for (batch.items) |*quad| quad.* = .{ .position = .{ 10, 20 }, .size = .{ 16, 16 }, .color = .{ 240, 170, 120, 255 } };
//! try self.quads.draw(gpu, &pass, batch, context.size);
//! ```

const Quads = @This();

const std = @import("std");
const zender = @import("zender");
const Gpu = @import("aura3d").host.Gpu;
const shaders = @import("shaders");

const Handle = zender.Handle;

layout: Handle(.bind_group_layout),
pipeline: Handle(.graphics_pipeline),
texture: Handle(.texture),
sampler: Handle(.sampler),
/// Made at the first draw: it names the upload buffer, which `alloc` tells.
group: ?Handle(.bind_group) = null,

/// Mirrors `Quad` in quads.wgsl. In pixels, from the window's top left corner. Small on purpose: at thousands of them,
/// writing them over the bus is all that costs.
pub const Quad = extern struct {
    position: [2]f32,
    size: [2]f16,
    /// sRGB, as a color picker gives it, and alpha, not multiplied.
    color: [4]u8,
    /// Left, top, right, bottom in the texture. 65535 is 1.
    uv: [4]u16 = .{ 0, 0, 65535, 65535 },
};

/// Quads of one frame.
pub const Batch = struct {
    /// Write all of them, and never read them.
    items: []Quad,
    buffer: Handle(.buffer),
    /// Counts from the start of `buffer`.
    first: u32,
};

pub fn alloc(gpu: *Gpu, count: usize) !Batch {
    // One more, so that the first can start at a whole number of them: the shader sees the buffer as one array.
    const slice = try gpu.alloc(Quad, count + 1);
    const first = std.math.divCeil(u32, slice.offset, @sizeOf(Quad)) catch unreachable; // it has a size
    const bytes = std.mem.sliceAsBytes(slice.items)[first * @sizeOf(Quad) - slice.offset ..];
    return .{ .items = @ptrCast(@alignCast(bytes[0 .. count * @sizeOf(Quad)])), .buffer = slice.buffer, .first = first };
}

/// Draws with `texture`, which stays the caller's.
pub fn init(gpu: *Gpu, format: zender.TextureFormat, texture: Handle(.texture)) !Quads {
    const layout = try gpu.createBindGroupLayout(.{ .entries = &.{
        .{ .storage = .{} },
        .{ .uniform = .{ .dynamic = true } },
        .{ .texture = .{} },
        .{ .sampler = .filtering },
    }, .label = "quads" });
    errdefer gpu.destroy(layout) catch {};
    return .{
        .layout = layout,
        .pipeline = try gpu.createGraphicsPipeline(.{
            .shader = shaders.quads,
            .topology = .triangle_strip,
            .raster = .{ .colors = &.{.{ .format = format, .blend = .alpha_blend }}, .cull = .none },
            .bind_group_layouts = &.{layout},
            .label = "quads",
        }),
        .texture = texture,
        .sampler = try gpu.sampler(.{}),
    };
}

pub fn deinit(self: *Quads, gpu: *Gpu) void {
    if (self.group) |group| gpu.destroy(group) catch {};
    gpu.destroy(self.pipeline) catch {};
    gpu.destroy(self.layout) catch {};
}

/// `batch` is of this frame. `size` is the target's.
pub fn draw(self: *Quads, gpu: *Gpu, pass: *Gpu.RenderPass, batch: Batch, size: [2]u32) !void {
    const scale = try gpu.upload([4]f32{ 2 / @as(f32, @floatFromInt(size[0])), -2 / @as(f32, @floatFromInt(size[1])), 0, 0 });
    if (self.group == null) self.group = try gpu.createBindGroup(.{ .layout = self.layout, .entries = &.{
        .{ .buffer = .{ .buffer = batch.buffer } },
        .{ .buffer = .{ .buffer = scale.buffer, .size = 16 } },
        .{ .texture = self.texture },
        .{ .sampler = self.sampler },
    }, .label = "quads" });
    try pass.setPipeline(self.pipeline);
    try pass.setBindGroup(0, self.group.?, &.{scale.offset});
    pass.draw(.{ .vertices = 4, .instances = @intCast(batch.items.len), .first_instance = batch.first });
}
