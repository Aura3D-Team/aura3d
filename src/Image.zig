//! Pixels on the CPU: 8-bit RGBA, rows from the top, decoded from PNG, JPEG, TGA or BMP bytes, or made up. `upload`
//! puts them in a zender texture, with mips.
//!
//! ```zig
//! var image = try aura3d.Image.decode(gpa, @embedFile("crate.png"));
//! defer image.deinit(gpa);
//! const texture = try image.upload(&gpu, .{ .role = .color });
//! ```
//!
//! The framework does not read files: the app does, with `std.Io`, or embeds them. The same bytes then work on every
//! platform, Android's packaged assets included.

const Image = @This();

const std = @import("std");
const zender = @import("zender");
const stb = @import("stb.zig");

const log = std.log.scoped(.aura3d_image);

/// `width * height * 4` bytes.
pixels: []u8,
width: u32,
height: u32,

pub const Error = error{
    /// Not an image stb can read, or a damaged one. The reason is in the log.
    InvalidImage,
} || std.mem.Allocator.Error;

/// What a texture holds, which decides its format: colors are sRGB and become linear when sampled; normals and data
/// (roughness, metalness, masks) are stored as they are.
pub const Role = enum {
    color,
    normal,
    data,

    /// sRGB for colors, plain for the rest.
    pub fn format(role: Role) zender.TextureFormat {
        return if (role == .color) .rgba8_srgb else .rgba8_unorm;
    }
};

/// How the pixels are used on the GPU.
pub const Upload = struct {
    role: Role = .color,
    /// The full chain down to 1x1, made on the GPU. Without it, distant surfaces shimmer.
    mips: bool = true,
    label: []const u8 = "",
};

/// Decodes `bytes` to RGBA. The caller owns the result.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Image {
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const len = std.math.cast(c_int, bytes.len) orelse return error.InvalidImage;
    const decoded = stb.stbi_load_from_memory(bytes.ptr, len, &width, &height, &channels, 4) orelse {
        log.warn("cannot decode the image: {s}", .{stb.stbi_failure_reason() orelse "unknown reason"});
        return error.InvalidImage;
    };
    defer stb.stbi_image_free(decoded);
    const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
    return .{
        .pixels = try allocator.dupe(u8, decoded[0..size]),
        .width = @intCast(width),
        .height = @intCast(height),
    };
}

/// Every pixel `color`, as the 1x1 defaults are made: `solid(gpa, 1, 1, .{ 128, 128, 255, 255 })` is a flat normal.
pub fn solid(allocator: std.mem.Allocator, width: u32, height: u32, color: [4]u8) std.mem.Allocator.Error!Image {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (std.mem.bytesAsSlice([4]u8, pixels)) |*pixel| pixel.* = color;
    return .{ .pixels = pixels, .width = width, .height = height };
}

/// A `size` x `size` board of `cells` x `cells` squares: magenta and black by default, the color of a missing texture.
pub fn checkerboard(
    allocator: std.mem.Allocator,
    size: u32,
    cells: u32,
    a: [4]u8,
    b: [4]u8,
) std.mem.Allocator.Error!Image {
    const side = @max(size, 2);
    const cell = @max(side / @max(cells, 1), 1);
    const image = try solid(allocator, side, side, a);
    const pixels = std.mem.bytesAsSlice([4]u8, image.pixels);
    for (0..side) |y| for (0..side) |x| {
        if ((x / cell + y / cell) % 2 == 1) pixels[y * side + x] = b;
    };
    return image;
}

/// For `solid`.
pub const magenta: [4]u8 = .{ 255, 0, 255, 255 };
pub const black: [4]u8 = .{ 0, 0, 0, 255 };
pub const white: [4]u8 = .{ 255, 255, 255, 255 };
/// A normal pointing straight out of the surface, in a normal map.
pub const flat_normal: [4]u8 = .{ 128, 128, 255, 255 };

pub fn deinit(self: *Image, allocator: std.mem.Allocator) void {
    allocator.free(self.pixels);
    self.* = undefined;
}

/// A sampled texture with these pixels, and its mips. The pixels may be freed right after. Free the texture with
/// `gpu.destroy`.
pub fn upload(self: Image, gpu: anytype, options: Upload) !zender.Handle(.texture) {
    const format = options.role.format();
    // Integer, depth and compressed formats cannot be filtered into mips; RGBA8 can wherever it can be sampled.
    const mips = options.mips and gpu.supportsFormat(format, .sampled);
    const texture = try gpu.createTexture(.{
        .format = format,
        .width = self.width,
        .height = self.height,
        .mip_levels = if (mips) zender.desc.Texture.mipCount(self.width, self.height) else 1,
        // WebGPU draws the mips, so the texture must be one passes can draw into.
        .target = mips,
        .contents = self.pixels,
        .label = options.label,
    });
    errdefer gpu.destroy(texture) catch {};
    if (mips) try gpu.generateMips(texture);
    return texture;
}

/// Pixels with high dynamic range: 32-bit float RGBA, linear, from Radiance `.hdr` files. For environment lighting.
pub const Hdr = struct {
    pixels: [][4]f32,
    width: u32,
    height: u32,

    /// The caller owns the result.
    pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Hdr {
        var width: c_int = 0;
        var height: c_int = 0;
        var channels: c_int = 0;
        const len = std.math.cast(c_int, bytes.len) orelse return error.InvalidImage;
        const decoded = stb.stbi_loadf_from_memory(bytes.ptr, len, &width, &height, &channels, 4) orelse {
            log.warn("cannot decode the HDR image: {s}", .{stb.stbi_failure_reason() orelse "unknown reason"});
            return error.InvalidImage;
        };
        defer stb.stbi_image_free(decoded);
        const count: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height));
        const pixels = try allocator.alloc([4]f32, count);
        @memcpy(std.mem.sliceAsBytes(pixels), std.mem.sliceAsBytes(decoded[0 .. count * 4]));
        return .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    }

    pub fn deinit(self: *Hdr, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }
};

test "a PNG decodes to RGBA" {
    // 1x1 opaque red, as stb_image_write makes it.
    const png = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41, 0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d, 0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
        0x44, 0xae, 0x42, 0x60, 0x82,
    };
    var image = try decode(std.testing.allocator, &png);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, image.width);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, image.pixels);
    try std.testing.expectError(error.InvalidImage, decode(std.testing.allocator, "not an image"));
}
