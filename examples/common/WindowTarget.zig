//! A texture as large as the window to draw into, such as a depth buffer, made again when the window changes.

const WindowTarget = @This();

const std = @import("std");
const zender = @import("zender");

const Handle = zender.Handle(.texture);

format: zender.TextureFormat = .depth32_float,
/// More than one for smooth edges: the pass then resolves it into the window's image.
samples: u32 = 1,
texture: Handle = .none,
size: [2]u32 = .{ 0, 0 },

pub fn deinit(self: *WindowTarget, gpu: anytype) void {
    if (self.texture != Handle.none) gpu.destroy(self.texture) catch {};
    self.texture = .none;
    self.size = .{ 0, 0 };
}

/// The texture for a window of `size` pixels.
pub fn fit(self: *WindowTarget, gpu: anytype, size: [2]u32) !Handle {
    if (std.mem.eql(u32, &self.size, &size)) return self.texture;
    self.deinit(gpu);
    self.texture = try gpu.createTexture(.{
        .format = self.format,
        .width = size[0],
        .height = size[1],
        .samples = self.samples,
        .sampled = false,
        .target = true,
        .label = "window target",
    });
    self.size = size;
    return self.texture;
}
