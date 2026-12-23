//! The data of `pbr.wgsl` and `lit.wgsl`: lights and materials.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");

const Handle = zender.Handle;

/// Mirrors `Light` in `pbr.wgsl`.
pub const Light = extern struct {
    position_range: [4]f32 = .{ 0, 0, 0, 10 },
    color_intensity: [4]f32 = .{ 1, 1, 1, 1 },
    direction_cos_outer: [4]f32 = .{ 0, -1, 0, -2 },
    cos_inner: f32 = 1,
    kind: Kind = .directional,
    padding: [2]u32 = .{ 0, 0 },

    pub const Kind = enum(u32) { directional, point, spot, ambient };

    /// Light from far away, along `direction`.
    pub fn directional(direction: [3]f32, color: [3]f32, intensity: f32) Light {
        const d = aura3d.math.normalize(@as(aura3d.math.Vec3, direction));
        return .{ .kind = .directional, .color_intensity = withW(color, intensity), .direction_cos_outer = .{ d[0], d[1], d[2], -2 } };
    }

    /// Light from a point, fading to nothing at `range`.
    pub fn point(position: [3]f32, range: f32, color: [3]f32, intensity: f32) Light {
        return .{ .kind = .point, .position_range = withW(position, range), .color_intensity = withW(color, intensity) };
    }

    /// A point light in a cone along `direction`, full inside `inner` and gone past `outer` (radians from the axis).
    pub fn spot(position: [3]f32, direction: [3]f32, range: f32, inner: f32, outer: f32, color: [3]f32, intensity: f32) Light {
        const d = aura3d.math.normalize(@as(aura3d.math.Vec3, direction));
        return .{
            .kind = .spot,
            .position_range = withW(position, range),
            .color_intensity = withW(color, intensity),
            .direction_cos_outer = .{ d[0], d[1], d[2], @cos(outer) },
            .cos_inner = @cos(inner),
        };
    }

    /// The same light from everywhere: a stand-in for the sky and bounces.
    pub fn ambient(color: [3]f32, intensity: f32) Light {
        return .{ .kind = .ambient, .color_intensity = withW(color, intensity) };
    }

    fn withW(v: [3]f32, w: f32) [4]f32 {
        return .{ v[0], v[1], v[2], w };
    }
};

/// Mirrors `Lighting` in `pbr.wgsl`.
pub const Lighting = extern struct {
    count: u32 = 0,
    padding: [3]u32 = .{ 0, 0, 0 },
    lights: [max_lights]Light = @splat(.{}),

    pub const max_lights = 8;

    comptime {
        // Where `pbr.wgsl` reads them.
        std.debug.assert(@offsetOf(Lighting, "lights") == 16 and @sizeOf(Light) == 64);
    }

    pub fn init(lights: []const Light) Lighting {
        var lighting: Lighting = .{ .count = @intCast(@min(lights.len, max_lights)) };
        @memcpy(lighting.lights[0..lighting.count], lights[0..lighting.count]);
        return lighting;
    }
};

/// Mirrors `Material` in `lit.wgsl`.
pub const MaterialUniform = extern struct {
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    emissive: [3]f32 = .{ 0, 0, 0 },
    roughness: f32 = 1,
    metallic: f32 = 0,
    normal_scale: f32 = 1,
    /// 0 keeps every pixel: what `opaque` and `blend` materials want.
    alpha_cutoff: f32 = 0,
    /// `Materials.create` sets it: the shader skips the maps that are not there.
    maps: packed struct(u32) { base_color: bool = false, metallic_roughness: bool = false, normal: bool = false, emissive: bool = false, unused: u28 = 0 } = .{},
};

/// One material on the GPU: its factors and textures in one bind group, as `lit.wgsl` reads them at group 1.
pub const Material = struct {
    uniform: Handle(.buffer),
    group: Handle(.bind_group),

    pub fn deinit(self: *Material, gpu: anytype) void {
        gpu.destroy(self.group) catch {};
        gpu.destroy(self.uniform) catch {};
    }
};

/// The textures of one material.
pub const Maps = struct {
    base_color: ?Handle(.texture) = null,
    metallic_roughness: ?Handle(.texture) = null,
    normal: ?Handle(.texture) = null,
    emissive: ?Handle(.texture) = null,
};

/// The layout and the sampler that every material shares, and a texture to bind where a material has none.
pub const Materials = struct {
    layout: Handle(.bind_group_layout),
    sampler: Handle(.sampler),
    white: Handle(.texture),

    pub fn init(gpu: anytype, allocator: std.mem.Allocator) !Materials {
        const layout = try gpu.createBindGroupLayout(.{ .entries = &.{
            .{ .uniform = .{} },
            .{ .texture = .{} },
            .{ .texture = .{} },
            .{ .texture = .{} },
            .{ .texture = .{} },
            .{ .sampler = .filtering },
        }, .label = "material" });
        errdefer gpu.destroy(layout) catch {};
        var white_image = try aura3d.Image.solid(allocator, 1, 1, aura3d.Image.white);
        defer white_image.deinit(allocator);
        return .{
            .layout = layout,
            .sampler = try gpu.sampler(.{ .anisotropy = 8 }),
            .white = try white_image.upload(gpu, .{ .role = .data, .mips = false, .label = "white" }),
        };
    }

    pub fn deinit(self: *Materials, gpu: anytype) void {
        gpu.destroy(self.white) catch {};
        gpu.destroy(self.layout) catch {};
    }

    pub fn create(self: *const Materials, gpu: anytype, uniform: MaterialUniform, maps: Maps) !Material {
        var filled = uniform;
        inline for (@typeInfo(Maps).@"struct".field_names) |name| @field(filled.maps, name) = @field(maps, name) != null;
        const buffer = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&filled), .label = "material" });
        errdefer gpu.destroy(buffer) catch {};
        return .{ .uniform = buffer, .group = try gpu.createBindGroup(.{ .layout = self.layout, .entries = &.{
            .{ .buffer = .{ .buffer = buffer } },
            .{ .texture = maps.base_color orelse self.white },
            .{ .texture = maps.metallic_roughness orelse self.white },
            .{ .texture = maps.normal orelse self.white },
            .{ .texture = maps.emissive orelse self.white },
            .{ .sampler = self.sampler },
        }, .label = "material" }) };
    }
};
