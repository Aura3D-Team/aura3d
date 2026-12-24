//! An HDR pipeline: the scene is lit into a half-float target with no ceiling on brightness, bloom spreads what is
//! brightest, and the last pass exposes and tone maps it for the window. Glowing spheres over a dark, glossy floor.
//!
//! `1` Khronos PBR Neutral, `2` ACES, `3` AgX, `4` none (clipped). `-` and `=` change the exposure, `B` turns bloom off
//! and on. Right mouse and WASD to fly.
//!
//! A frame:
//! 1. `scene.wgsl` draws into `hdr` (rgba16_float): values far above 1 survive, where an 8-bit target would clip them.
//! 2. Bloom, in compute: `bloom_down.wgsl` halves the image again and again (13 taps; the first step with a Karis average
//!    against fireflies), then `bloom_up.wgsl` climbs back, each level adding its tent-blurred smaller one. Every level
//!    is its own texture, so no dispatch reads what it writes.
//! 3. `present.wgsl` mixes a little bloom into the scene, multiplies by the exposure, and tone maps.
//!
//! See <https://www.iryoku.com/next-generation-post-processing-in-call-of-duty-advanced-warfare/> and
//! <https://github.com/KhronosGroup/ToneMapping>.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;
const Mat4 = math.Mat4;
const Handle = zender.Handle;

pub fn main(init: std.process.Init) !void {
    try host.run(Hdr, init, .{ .window = .{ .title = "Aura3D: HDR and bloom" } });
}

/// The most levels of the bloom chain. Fewer when the window is small: the last is at least 8 pixels.
const max_levels = 6;
const hdr_format: zender.TextureFormat = .rgba16_float;
const tone_mapper_names = [_][]const u8{ "Khronos PBR Neutral", "ACES (fitted)", "AgX", "none (clipped)" };

/// Mirrors `Step` in `bloom_down.wgsl`.
const DownStep = extern struct { source_texel: [2]f32, karis: u32, padding: u32 = 0 };
/// Mirrors `Step` in `bloom_up.wgsl`.
const UpStep = extern struct { smaller_texel: [2]f32, padding: [2]f32 = .{ 0, 0 } };
/// Mirrors `Present` in `present.wgsl`.
const Present = extern struct { exposure: f32, bloom_strength: f32, bloom_levels: f32, tone_mapper: u32 };

const Item = struct { shape: common.Lit.Shape, material: u8, model: Mat4 };

/// What depends on the window's size: made again when it changes.
const Targets = struct {
    size: [2]u32,
    hdr: Handle(.texture),
    level_count: u32,
    /// `down[i]` is the scene at 1 / 2^(i+1) of its size.
    down: [max_levels]Handle(.texture) = undefined,
    /// `up[i]`, the same size as `down[i]`, holds it plus everything smaller, blurred. The smallest level has none:
    /// `down` stands for it.
    up: [max_levels - 1]Handle(.texture) = undefined,
    /// What each step reads and writes. `fitTargets` sets them once the textures are there.
    down_groups: [max_levels]Handle(.bind_group) = undefined,
    up_groups: [max_levels - 1]Handle(.bind_group) = undefined, // as above
    present_group: Handle(.bind_group) = undefined, // as above

    fn levelSize(self: *const Targets, level: u32) [2]u32 {
        const shift: u5 = @intCast(level + 1);
        return .{ @max(1, self.size[0] >> shift), @max(1, self.size[1] >> shift) };
    }

    /// What `present.wgsl` reads as bloom: the top of the up chain.
    fn bloom(self: *const Targets) Handle(.texture) {
        return if (self.level_count > 1) self.up[0] else self.down[0];
    }

    fn deinit(self: *Targets, gpu: *host.Gpu) void {
        gpu.destroy(self.present_group) catch {};
        for (self.up_groups[0 .. self.level_count - 1], self.up[0 .. self.level_count - 1]) |group, texture| {
            gpu.destroy(group) catch {};
            gpu.destroy(texture) catch {};
        }
        for (self.down_groups[0..self.level_count], self.down[0..self.level_count]) |group, texture| {
            gpu.destroy(group) catch {};
            gpu.destroy(texture) catch {};
        }
        gpu.destroy(self.hdr) catch {};
    }
};

const Hdr = struct {
    lit: common.Lit,
    down_layout: Handle(.bind_group_layout),
    up_layout: Handle(.bind_group_layout),
    present_layout: Handle(.bind_group_layout),
    scene_pipeline: Handle(.graphics_pipeline),
    down_pipeline: Handle(.compute_pipeline),
    up_pipeline: Handle(.compute_pipeline),
    present_pipeline: Handle(.graphics_pipeline),
    linear_sampler: Handle(.sampler),
    palette: [7]common.Material,
    items: std.ArrayList(Item) = .empty,
    batch: common.Batch,
    targets: ?Targets = null,
    camera: aura3d.Camera,
    fly: host.FlyCamera,
    tone_mapper: u32 = 0,
    exposure: f32 = 1,
    is_bloom_on: bool = true,

    pub fn init(context: *host.Context) !Hdr {
        const gpu = context.gpu;
        const allocator = context.allocator;
        const lit: common.Lit = try .init(gpu, allocator, &.{});
        const down_layout = try gpu.createBindGroupLayout(.{ .entries = &.{
            .{ .texture = .{} },
            .{ .sampler = .filtering },
            .{ .storage_texture = .{ .format = hdr_format } },
            .{ .uniform = .{ .dynamic = true } },
        }, .label = "bloom down" });
        const up_layout = try gpu.createBindGroupLayout(.{ .entries = &.{
            .{ .texture = .{} },
            .{ .texture = .{} },
            .{ .sampler = .filtering },
            .{ .storage_texture = .{ .format = hdr_format } },
            .{ .uniform = .{ .dynamic = true } },
        }, .label = "bloom up" });
        const present_layout = try gpu.createBindGroupLayout(.{ .entries = &.{
            .{ .texture = .{} },
            .{ .texture = .{} },
            .{ .sampler = .filtering },
            .{ .uniform = .{ .dynamic = true } },
        }, .label = "present" });
        const down_pipeline = try gpu.createComputePipeline(.{
            .shader = shaders.bloom_down,
            .workgroup_size = .{ 8, 8, 1 },
            .bind_group_layouts = &.{down_layout},
            .label = "bloom down",
        });
        const up_pipeline = try gpu.createComputePipeline(.{
            .shader = shaders.bloom_up,
            .workgroup_size = .{ 8, 8, 1 },
            .bind_group_layouts = &.{up_layout},
            .label = "bloom up",
        });
        const present_pipeline = try gpu.createGraphicsPipeline(.{
            .shader = shaders.present,
            .raster = .{ .colors = &.{.{ .format = gpu.surfaceFormat() }}, .cull = .none },
            .bind_group_layouts = &.{present_layout},
            .label = "present",
        });

        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect() });
        camera.setPosition(.{ 0, 2.5, 9 });
        camera.lookAt(.{ 0, 1, 0 });
        var self: Hdr = .{
            .lit = lit,
            .down_layout = down_layout,
            .up_layout = up_layout,
            .present_layout = present_layout,
            .scene_pipeline = try lit.createPipeline(gpu, shaders.scene, hdr_format, .static),
            .down_pipeline = down_pipeline,
            .up_pipeline = up_pipeline,
            .present_pipeline = present_pipeline,
            .linear_sampler = try gpu.sampler(.{ .address = .clamp_to_edge, .mipmap = .nearest }),
            .palette = undefined,
            .batch = .init(allocator),
            .camera = camera,
            .fly = .init(&camera),
        };
        // A dark glossy floor, dull stone, and five lamps whose emission is far above 1: what bloom is for.
        const uniforms = [_]common.MaterialUniform{
            .{ .base_color = .{ 0.05, 0.05, 0.06, 1 }, .roughness = 0.25, .metallic = 0.6 },
            .{ .base_color = .{ 0.6, 0.6, 0.62, 1 }, .roughness = 0.7 },
            .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 12, 2.5, 1 } },
            .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 1, 8, 3 } },
            .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 1.5, 3, 14 } },
            .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 10, 8, 2 } },
            .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 40, 40, 40 } },
        };
        for (&self.palette, uniforms) |*material, uniform| material.* = try lit.materials.create(gpu, uniform, .{});
        try self.buildScene(allocator);
        std.log.scoped(.hdr).info("1 Neutral, 2 ACES, 3 AgX, 4 none; - and = exposure; B bloom", .{});
        return self;
    }

    pub fn deinit(self: *Hdr, context: *host.Context) void {
        const gpu = context.gpu;
        if (self.targets) |*targets| targets.deinit(gpu);
        self.items.deinit(context.allocator);
        self.batch.deinit();
        for (&self.palette) |*material| material.deinit(gpu);
        gpu.destroy(self.scene_pipeline) catch {};
        gpu.destroy(self.down_pipeline) catch {};
        gpu.destroy(self.up_pipeline) catch {};
        gpu.destroy(self.present_pipeline) catch {};
        self.lit.deinit(gpu);
        for ([_]Handle(.bind_group_layout){ self.present_layout, self.up_layout, self.down_layout }) |layout| {
            gpu.destroy(layout) catch {};
        }
    }

    pub fn update(self: *Hdr, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
        const input = context.input;
        const keys = [_]host.Input.Key{ .@"1", .@"2", .@"3", .@"4" };
        for (keys, 0..) |key, i| {
            if (!input.wasPressed(key)) continue;
            self.tone_mapper = @intCast(i);
            std.log.scoped(.hdr).info("tone mapping: {s}", .{tone_mapper_names[i]});
        }
        if (input.wasPressed(.minus)) self.exposure /= std.math.sqrt2;
        if (input.wasPressed(.equals)) self.exposure *= std.math.sqrt2;
        if (input.wasPressed(.minus) or input.wasPressed(.equals)) std.log.scoped(.hdr).info("exposure {d:.2}", .{self.exposure});
        if (input.wasPressed(.b)) self.is_bloom_on = !self.is_bloom_on;
    }

    pub fn render(self: *Hdr, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        const gpu = context.gpu;
        try self.fitTargets(gpu, context.size);
        const targets = &self.targets.?;
        const t: f32 = @floatCast(context.time);

        // The lamps' light, matched to their glow, and a faint sky.
        const lighting: common.Lighting = .init(&.{
            .point(lampPosition(0, t), 10, .{ 1, 0.2, 0.08 }, 6),
            .point(lampPosition(1, t), 10, .{ 0.1, 1, 0.35 }, 6),
            .point(lampPosition(2, t), 10, .{ 0.1, 0.2, 1 }, 6),
            .point(lampPosition(3, t), 10, .{ 1, 0.8, 0.2 }, 6),
            .point(.{ 0, 4.5, 0 }, 14, .{ 1, 1, 1 }, 10),
            .ambient(.{ 0.4, 0.5, 0.9 }, 0.02),
        });

        {
            var pass = try encoder.renderPass(.{
                .colors = &.{.{ .texture = targets.hdr, .load = .{ .clear = .{ 0.002, 0.002, 0.004, 1 } } }},
                .depth = .{ .texture = try self.lit.depth.fit(gpu, context.size) },
                .label = "scene",
            });
            defer pass.end();
            try pass.setPipeline(self.scene_pipeline);
            try self.lit.begin(gpu, &pass, &self.camera, &lighting, &.{}, &.{});
            self.batch.clear();
            for (self.items.items, 0..) |item, i| {
                var model = item.model;
                // The four coloured lamps circle; the white one stays above.
                if (i >= 2 and i < 6) model = .trs(lampPosition(@intCast(i - 2), t), .identity, @splat(0.5));
                try self.batch.add(self.lit.shapes.getPtrConst(item.shape), &self.palette[item.material], model);
            }
            try self.batch.place(gpu, &self.lit, self.camera.frustum());
            try self.batch.draw(&pass, &self.lit);
        }

        if (self.is_bloom_on) {
            var pass = encoder.computePass("bloom");
            defer pass.end();
            try pass.setPipeline(self.down_pipeline);
            for (0..targets.level_count) |level| {
                const source = if (level == 0) context.size else targets.levelSize(@intCast(level - 1));
                const step = try gpu.upload(DownStep{
                    .source_texel = .{ 1 / @as(f32, @floatFromInt(source[0])), 1 / @as(f32, @floatFromInt(source[1])) },
                    .karis = @intFromBool(level == 0),
                });
                const size = targets.levelSize(@intCast(level));
                try pass.setBindGroup(0, targets.down_groups[level], &.{step.offset});
                pass.dispatchItems(.{ size[0], size[1], 1 });
            }
            try pass.setPipeline(self.up_pipeline);
            var level = targets.level_count - 1;
            while (level > 0) {
                level -= 1;
                const smaller = targets.levelSize(level + 1);
                const step = try gpu.upload(UpStep{ .smaller_texel = .{ 1 / @as(f32, @floatFromInt(smaller[0])), 1 / @as(f32, @floatFromInt(smaller[1])) } });
                const size = targets.levelSize(level);
                try pass.setBindGroup(0, targets.up_groups[level], &.{step.offset});
                pass.dispatchItems(.{ size[0], size[1], 1 });
            }
        }

        const present = try gpu.upload(Present{
            .exposure = self.exposure,
            .bloom_strength = if (self.is_bloom_on) 0.15 else 0,
            .bloom_levels = @floatFromInt(targets.level_count),
            .tone_mapper = self.tone_mapper,
        });
        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .discard }},
            .label = "present",
        });
        defer pass.end();
        try pass.setPipeline(self.present_pipeline);
        try pass.setBindGroup(0, targets.present_group, &.{present.offset});
        pass.draw(.{ .vertices = 3 });
    }

    /// Items 2 to 5 are the moving lamps, and 6 the white one: `render` relies on the order.
    fn buildScene(self: *Hdr, allocator: std.mem.Allocator) !void {
        try self.items.append(allocator, .{ .shape = .plane, .material = 0, .model = .scaling(.{ 40, 1, 40 }) });
        try self.items.append(allocator, .{ .shape = .cube, .material = 1, .model = .trs(.{ 0, 0.75, 0 }, .identity, .{ 1.5, 1.5, 1.5 }) });
        for (0..4) |i| try self.items.append(allocator, .{ .shape = .sphere, .material = @intCast(2 + i), .model = .identity });
        try self.items.append(allocator, .{ .shape = .sphere, .material = 6, .model = .trs(.{ 0, 4.5, 0 }, .identity, @splat(0.3)) });
        // Pillars around, to catch the light.
        for (0..10) |i| {
            const angle = @as(f32, @floatFromInt(i)) / 10 * 2 * std.math.pi;
            try self.items.append(allocator, .{ .shape = .cube, .material = 1, .model = .trs(.{ 7 * @cos(angle), 1.5, 7 * @sin(angle) }, .identity, .{ 0.6, 3, 0.6 }) });
        }
    }

    fn fitTargets(self: *Hdr, gpu: *host.Gpu, size: [2]u32) !void {
        if (self.targets) |*targets| {
            if (std.mem.eql(u32, &targets.size, &size)) return;
            targets.deinit(gpu);
            self.targets = null;
        }
        var targets: Targets = .{
            .size = size,
            .hdr = try gpu.createTexture(.{ .format = hdr_format, .width = size[0], .height = size[1], .target = true, .label = "hdr" }),
            .level_count = 0,
        };
        // Halves until the next level would be under 8 pixels.
        while (targets.level_count < max_levels) {
            const next = targets.levelSize(targets.level_count);
            if (@min(next[0], next[1]) < 8) break;
            targets.level_count += 1;
        }
        targets.level_count = @max(targets.level_count, 1);
        const step_size = @max(@sizeOf(DownStep), @sizeOf(UpStep));
        // Any upload: the dynamic offset picks the step. Its buffer stays the same.
        const any_step = try gpu.upload(std.mem.zeroes([step_size]u8));
        for (0..targets.level_count) |level| {
            const level_size = targets.levelSize(@intCast(level));
            targets.down[level] = try gpu.createTexture(.{ .format = hdr_format, .width = level_size[0], .height = level_size[1], .storage = true, .label = "bloom down" });
            targets.down_groups[level] = try gpu.createBindGroup(.{ .layout = self.down_layout, .entries = &.{
                .{ .texture = if (level == 0) targets.hdr else targets.down[level - 1] },
                .{ .sampler = self.linear_sampler },
                .{ .storage_texture = .{ .texture = targets.down[level] } },
                .{ .buffer = .{ .buffer = any_step.buffer, .size = @sizeOf(DownStep) } },
            }, .label = "bloom down" });
        }
        var level = targets.level_count - 1;
        while (level > 0) {
            level -= 1;
            const level_size = targets.levelSize(level);
            targets.up[level] = try gpu.createTexture(.{ .format = hdr_format, .width = level_size[0], .height = level_size[1], .storage = true, .label = "bloom up" });
            const smaller = if (level + 1 == targets.level_count - 1) targets.down[level + 1] else targets.up[level + 1];
            targets.up_groups[level] = try gpu.createBindGroup(.{ .layout = self.up_layout, .entries = &.{
                .{ .texture = smaller },
                .{ .texture = targets.down[level] },
                .{ .sampler = self.linear_sampler },
                .{ .storage_texture = .{ .texture = targets.up[level] } },
                .{ .buffer = .{ .buffer = any_step.buffer, .size = @sizeOf(UpStep) } },
            }, .label = "bloom up" });
        }
        targets.present_group = try gpu.createBindGroup(.{ .layout = self.present_layout, .entries = &.{
            .{ .texture = targets.hdr },
            .{ .texture = targets.bloom() },
            .{ .sampler = self.linear_sampler },
            .{ .buffer = .{ .buffer = any_step.buffer, .size = @sizeOf(Present) } },
        }, .label = "present" });
        self.targets = targets;
    }
};

/// Where lamp `i` of four is at time `t`: circling the cube, bobbing.
fn lampPosition(i: u32, t: f32) math.Vec3 {
    const angle = t * 0.4 + @as(f32, @floatFromInt(i)) * std.math.pi / 2;
    return .{ 3.2 * @cos(angle), 1.2 + 0.4 * @sin(t * 1.3 + @as(f32, @floatFromInt(i))), 3.2 * @sin(angle) };
}
