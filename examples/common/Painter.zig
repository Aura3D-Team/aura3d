//! Draws a zui interface with zender: one pipeline, and one instanced draw for each run of the list with the same image.
//! Copy it with `painter.wgsl` into an app of your own, and `Interface.zig` for the events.
//!
//! ```zig
//! var painter: Painter = try .init(gpu, allocator, gpu.surfaceFormat());
//! defer painter.deinit(gpu);
//!
//! var pass = try encoder.renderPass(.{ .colors = &.{.{ .texture = target, .load = .keep }} });
//! try painter.draw(gpu, &pass, try ui.paint(), context.size);
//! pass.end();
//! ```

const Painter = @This();

const std = @import("std");
const zender = @import("zender");
const zui = @import("zui");
const Gpu = @import("aura3d").host.Gpu;
const shaders = @import("shaders");

const Handle = zender.Handle;
const GlyphCache = zui.text.GlyphCache;
const Image = zui.draw.List.Image;
const Instance = zui.draw.List.Instance;

allocator: std.mem.Allocator,
pipeline: Handle(.graphics_pipeline),
layout: Handle(.bind_group_layout),
sampler: Handle(.sampler),
/// The glyphs of the list, and how much of them it has.
glyphs: Handle(.texture),
glyph_revision: u32 = 0,
/// Holds `Header`, then the instances.
buffer: ?Handle(.buffer) = null,
/// One per image. They name `buffer`, so they go with it.
groups: std.AutoArrayHashMapUnmanaged(?Image, Handle(.bind_group)) = .empty,
/// Instances that fit in `buffer`.
capacity: usize = 0,
/// What `buffer` holds now.
version: u64 = 0,
size: [2]f32 = .{ 0, 0 },

/// What the shader reads before the instances: 16 bytes, where WGSL starts the array.
const Header = extern struct { size: [2]f32, unused: [2]f32 = .{ 0, 0 } };

/// For targets of `format`. An `_srgb` one: the colors are linear.
pub fn init(gpu: *Gpu, allocator: std.mem.Allocator, format: zender.TextureFormat) !Painter {
    const layout = try gpu.createBindGroupLayout(.{ .entries = &.{
        .{ .storage = .{} },
        .{ .texture = .{} },
        .{ .texture = .{} },
        .{ .sampler = .filtering },
    }, .label = "zui" });
    errdefer gpu.destroy(layout) catch {};
    const pipeline = try gpu.createGraphicsPipeline(.{
        .shader = shaders.painter,
        .topology = .triangle_strip,
        .raster = .{ .colors = &.{.{ .format = format, .blend = .premultiplied }}, .cull = .none },
        .bind_group_layouts = &.{layout},
        .label = "zui",
    });
    errdefer gpu.destroy(pipeline) catch {};
    return .{
        .allocator = allocator,
        .layout = layout,
        .pipeline = pipeline,
        .sampler = try gpu.sampler(.{ .address = .clamp_to_edge }),
        .glyphs = try gpu.createTexture(.{ .format = .r8_unorm, .width = GlyphCache.size, .height = GlyphCache.size, .label = "glyphs" }),
    };
}

pub fn deinit(self: *Painter, gpu: *Gpu) void {
    self.dropBuffer(gpu);
    self.groups.deinit(self.allocator);
    gpu.destroy(self.glyphs) catch {};
    gpu.destroy(self.pipeline) catch {};
    gpu.destroy(self.layout) catch {};
    self.* = undefined;
}

/// What zui calls `texture`, for `List.image`. Colors with straight alpha.
pub fn image(texture: Handle(.texture)) Image {
    return @fromBackingInt(@as(u32, @bitCast(texture)));
}

/// To call before a texture that was drawn is destroyed.
pub fn forgetImage(self: *Painter, gpu: *Gpu, texture: Handle(.texture)) void {
    const entry = self.groups.fetchSwapRemove(image(texture)) orelse return;
    gpu.destroy(entry.value) catch {}; // gone already
}

/// Into an open pass on a target of the format given to `init`, `size` pixels large, over what is there. Sends
/// the list to the GPU only when it changed, so one `Painter` draws one list.
pub fn draw(self: *Painter, gpu: *Gpu, pass: *Gpu.RenderPass, list: *const zui.draw.List, size: [2]u32) !void {
    const instances = list.instances.items;
    if (instances.len == 0) return;
    if (list.glyphs.upload(&self.glyph_revision)) |rows| {
        try gpu.writeTexture(self.glyphs, .{ .y = rows.row, .size = .{ GlyphCache.size, rows.count, 1 } }, rows.texels);
    }
    const pixels: [2]f32 = .{ @floatFromInt(size[0]), @floatFromInt(size[1]) };
    if (list.version != self.version or !std.meta.eql(pixels, self.size)) {
        if (instances.len > self.capacity) try self.grow(gpu, instances.len);
        try gpu.writeBuffer(self.buffer.?, 0, std.mem.asBytes(&Header{ .size = pixels }));
        try gpu.writeBuffer(self.buffer.?, @sizeOf(Header), std.mem.sliceAsBytes(instances));
        self.version = list.version;
        self.size = pixels;
    }
    try pass.setPipeline(self.pipeline);
    for (list.batches.items) |batch| {
        try pass.setBindGroup(0, try self.groupOf(gpu, batch.image), &.{});
        pass.draw(.{ .vertices = 4, .instances = batch.count, .first_instance = batch.first });
    }
}

fn groupOf(self: *Painter, gpu: *Gpu, which: ?Image) !Handle(.bind_group) {
    const entry = try self.groups.getOrPut(self.allocator, which);
    if (entry.found_existing) return entry.value_ptr.*;
    errdefer self.groups.swapRemoveAt(entry.index);
    // Any texture will do where no instance reads one.
    const texture: Handle(.texture) = if (which) |given| @bitCast(@backingInt(given)) else self.glyphs;
    entry.value_ptr.* = try gpu.createBindGroup(.{ .layout = self.layout, .entries = &.{
        .{ .buffer = .{ .buffer = self.buffer.? } },
        .{ .texture = self.glyphs },
        .{ .texture = texture },
        .{ .sampler = self.sampler },
    }, .label = "zui" });
    return entry.value_ptr.*;
}

fn grow(self: *Painter, gpu: *Gpu, count: usize) !void {
    const capacity = std.math.ceilPowerOfTwoAssert(usize, @max(count, 64));
    const buffer = try gpu.createBuffer(.{ .size = @sizeOf(Header) + capacity * @sizeOf(Instance), .label = "zui" });
    self.dropBuffer(gpu);
    self.buffer = buffer;
    self.capacity = capacity;
}

fn dropBuffer(self: *Painter, gpu: *Gpu) void {
    for (self.groups.values()) |group| gpu.destroy(group) catch {}; // gone already
    self.groups.clearRetainingCapacity();
    if (self.buffer) |buffer| gpu.destroy(buffer) catch {}; // gone already
}
