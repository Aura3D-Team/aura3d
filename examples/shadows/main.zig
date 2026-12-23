//! Cascaded shadow maps with percentage-closer filtering: a field of pillars and spheres under a turning sun, as far as
//! the eye goes. `C` tints each cascade, `P` pauses the sun; right mouse and WASD to fly.
//!
//! How it works, in the order a frame runs:
//! 1. The view, from the camera's near plane to `shadow_distance`, is cut into four slices: closer slices are thinner,
//!    so texels near the eye are smaller (`splitDistances`).
//! 2. Each slice gets an orthographic box from the sun that holds it: a sphere around the slice, so the box keeps its
//!    size as the camera turns, and moves by whole texels, so the shadows do not crawl as the camera moves (`fit`).
//! 3. One depth-only pass per cascade draws every caster into a layer of a depth array (`shadow_depth.wgsl`).
//! 4. The lit pass picks a point's cascade by its view depth, and compares its depth from the sun with the map's,
//!    3x3 times with hardware filtering (`shadows.wgsl`).
//!
//! Acne, a surface shadowing itself, is held off three ways: the depth pass draws back faces only, with a slope-scaled
//! depth bias (negative: depth is reversed, so away from the sun is smaller), and the lit pass moves each point along its
//! normal by about a texel.
//!
//! See <https://learn.microsoft.com/en-us/windows/win32/dxtecharts/cascaded-shadow-maps> and
//! <https://learn.microsoft.com/en-us/windows/win32/dxtecharts/common-techniques-to-improve-shadow-depth-maps>.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const Handle = zender.Handle;

pub fn main(init: std.process.Init) !void {
    try host.run(Shadows, init, .{ .window = .{ .title = "Aura3D: cascaded shadows" } });
}

const cascade_count = 4;
/// Texels on a side of each cascade.
const map_size = 2048;
/// Where shadows end, in meters from the eye.
const shadow_distance = 80;
/// Between 0 (even slices) and 1 (logarithmic: each slice twice as deep as the one before, for a fixed ratio).
const split_lambda = 0.8;
/// How far behind a slice casters still cast into it, in meters.
const caster_reach = 60;

/// Mirrors `Shadow` in `shadows.wgsl`.
const Shadow = extern struct {
    cascades: [cascade_count][16]f32,
    splits: [cascade_count]f32,
    texel: [cascade_count]f32,
    show_cascades: u32,
    normal_offset: f32 = 1.5,
    map_size: f32 = map_size,
    padding: f32 = 0,
};

const Item = struct { shape: common.Lit.Shape, material: u8, model: Mat4 };

const Shadows = struct {
    lit: common.Lit,
    cascade_layout: Handle(.bind_group_layout),
    cascade_group: ?Handle(.bind_group) = null,
    lit_pipeline: Handle(.graphics_pipeline),
    depth_pipeline: Handle(.graphics_pipeline),
    shadow_map: Handle(.texture),
    shadow_sampler: Handle(.sampler),
    /// The ground first, then the stones.
    palette: [5]common.Material,
    items: std.MultiArrayList(Item) = .empty,
    camera: aura3d.Camera,
    fly: host.FlyCamera,
    show_cascades: bool = false,
    is_sun_paused: bool = false,
    sun_angle: f32 = 0.6,

    pub fn init(context: *host.Context) !Shadows {
        const gpu = context.gpu;
        const allocator = context.allocator;
        const lit: common.Lit = try .init(gpu, allocator, &.{
            .{ .uniform = .{ .dynamic = true } },
            .{ .texture = .{ .sample = .depth, .shape = .array } },
            .{ .sampler = .comparison },
        });
        const cascade_layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .uniform = .{ .dynamic = true } }}, .label = "cascade" });
        const depth_pipeline = try gpu.createGraphicsPipeline(.{
            .shader = shaders.shadow_depth,
            .fragment_entry = null,
            // Back faces only: every caster here is closed, so a lit surface is a whole object's thickness in front of
            // what the map holds, and cannot shadow itself. Only edges facing away from the sun come close.
            .raster = .{ .depth = .{ .slope_bias = -1.5 }, .cull = .front },
            .bind_group_layouts = &.{ lit.mesh_layout, cascade_layout, lit.instance_layout },
            .label = "shadow depth",
        });
        const shadow_map = try gpu.createTexture(.{
            .format = .depth32_float,
            .width = map_size,
            .height = map_size,
            .depth = cascade_count,
            .shape = .array,
            .target = true,
            .label = "shadow map",
        });
        // Linear filtering compares the four nearest texels and blends the results: the first step of the PCF.
        const shadow_sampler = try gpu.sampler(.{
            .filter = .linear,
            .mipmap = .nearest,
            .address = .clamp_to_edge,
            .compare = .greater_or_equal,
        });

        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect(), .fov_y = math.radians(60) });
        camera.setPosition(.{ 0, 6, 16 });
        camera.lookAt(.{ 0, 1, 0 });
        var self: Shadows = .{
            .lit = lit,
            .cascade_layout = cascade_layout,
            .lit_pipeline = try lit.createPipeline(gpu, shaders.shadows, gpu.surfaceFormat(), .static),
            .depth_pipeline = depth_pipeline,
            .shadow_map = shadow_map,
            .shadow_sampler = shadow_sampler,
            .palette = undefined,
            .camera = camera,
            .fly = .init(&camera),
        };
        const colors = [5][4]f32{ .{ 0.55, 0.55, 0.5, 1 }, .{ 0.8, 0.3, 0.2, 1 }, .{ 0.25, 0.5, 0.8, 1 }, .{ 0.85, 0.75, 0.4, 1 }, .{ 0.4, 0.7, 0.35, 1 } };
        for (&self.palette, colors, 0..) |*material, color, i| {
            material.* = try lit.materials.create(gpu, .{
                .base_color = color,
                .roughness = if (i == 0) 0.9 else 0.6,
                .metallic = if (i == 3) 0.8 else 0,
            }, .{});
        }
        try self.buildScene(allocator);
        std.log.scoped(.shadows).info("C tints the cascades, P pauses the sun", .{});
        return self;
    }

    pub fn deinit(self: *Shadows, context: *host.Context) void {
        const gpu = context.gpu;
        self.items.deinit(context.allocator);
        for (&self.palette) |*material| material.deinit(gpu);
        gpu.destroy(self.shadow_map) catch {};
        if (self.cascade_group) |group| gpu.destroy(group) catch {};
        gpu.destroy(self.lit_pipeline) catch {};
        gpu.destroy(self.depth_pipeline) catch {};
        gpu.destroy(self.cascade_layout) catch {};
        self.lit.deinit(gpu);
    }

    pub fn update(self: *Shadows, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
        if (context.input.wasPressed(.c)) self.show_cascades = !self.show_cascades;
        if (context.input.wasPressed(.p)) self.is_sun_paused = !self.is_sun_paused;
        if (!self.is_sun_paused) self.sun_angle += context.dt * 0.15;
    }

    pub fn render(self: *Shadows, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        const gpu = context.gpu;
        // Low in the sky, so shadows are long, and turning.
        const sun_direction = math.normalize(Vec3{ @cos(self.sun_angle), -0.7, @sin(self.sun_angle) });
        const lighting: common.Lighting = .init(&.{
            .directional(sun_direction, .{ 1, 0.95, 0.85 }, 2),
            .ambient(.{ 0.55, 0.65, 0.9 }, 0.3),
        });

        var shadow: Shadow = .{ .cascades = undefined, .splits = undefined, .texel = undefined, .show_cascades = @intFromBool(self.show_cascades) };
        const perspective = self.camera.projection.perspective;
        const splits = splitDistances(perspective.near, shadow_distance);
        var cascade_offsets: [cascade_count]u32 = undefined;
        for (0..cascade_count) |i| {
            const near = if (i == 0) perspective.near else splits[i - 1];
            const box = fit(self.camera, near, splits[i], sun_direction);
            shadow.cascades[i] = box.view_projection.toArray();
            shadow.splits[i] = splits[i];
            shadow.texel[i] = box.texel;
            const uploaded = try gpu.upload(box.view_projection.toArray());
            cascade_offsets[i] = uploaded.offset;
            if (self.cascade_group == null) self.cascade_group = try gpu.createBindGroup(.{ .layout = self.cascade_layout, .entries = &.{
                .{ .buffer = .{ .buffer = uploaded.buffer, .size = @sizeOf([16]f32) } },
            }, .label = "cascade" });
        }

        // Each item's matrices go up once, for every pass to read.
        const placed = try self.lit.place(gpu, self.items.items(.model));

        for (0..cascade_count) |i| {
            var pass = try encoder.renderPass(.{
                .depth = .{ .texture = self.shadow_map, .layer = @intCast(i), .load = .{ .clear = 0 }, .store = true },
                .label = "shadow cascade",
            });
            defer pass.end();
            try pass.setPipeline(self.depth_pipeline);
            try pass.setBindGroup(1, self.cascade_group.?, &.{cascade_offsets[i]});
            try pass.setBindGroup(2, self.lit.instance_group.?, &.{});
            for (self.items.items(.shape), placed.first..) |shape, instance| {
                // The ground casts onto nothing.
                if (shape == .plane) continue;
                const buffers = self.lit.shapes.getPtrConst(shape);
                try pass.setBindGroup(0, buffers.group, &.{});
                try buffers.draw(&pass, .{ .first = @intCast(instance) });
            }
        }

        const shadow_uniform = try gpu.upload(shadow);
        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.45, 0.6, 0.85, 1 } } }},
            .depth = .{ .texture = try self.lit.depth.fit(gpu, context.size) },
            .label = "lit",
        });
        defer pass.end();
        try pass.setPipeline(self.lit_pipeline);
        try self.lit.begin(gpu, &pass, &self.camera, &lighting, &.{
            .{ .buffer = .{ .buffer = shadow_uniform.buffer, .size = @sizeOf(Shadow) } },
            .{ .texture = self.shadow_map },
            .{ .sampler = self.shadow_sampler },
        }, &.{shadow_uniform.offset});
        for (self.items.items(.shape), self.items.items(.material), placed.first..) |shape, material, instance| {
            try self.lit.draw(&pass, self.lit.shapes.getPtrConst(shape), &self.palette[material], .{ .first = @intCast(instance) });
        }
    }

    /// A floor of 200 m, and pillars and spheres scattered over it, nearer ones smaller.
    fn buildScene(self: *Shadows, allocator: std.mem.Allocator) !void {
        try self.items.append(allocator, .{ .shape = .plane, .material = 0, .model = .scaling(.{ 200, 1, 200 }) });
        var random: std.Random.DefaultPrng = .init(17);
        const rng = random.random();
        for (0..160) |i| {
            // Rings outwards from the start, so every cascade has something in it.
            const ring = 4 + @as(f32, @floatFromInt(i)) * 0.45;
            const angle = rng.float(f32) * 2 * std.math.pi;
            const x = ring * @cos(angle);
            const z = ring * @sin(angle);
            const material: u8 = @intCast(1 + i % 4);
            if (i % 3 == 0) {
                const radius = 0.5 + rng.float(f32) * 1.0;
                try self.items.append(allocator, .{ .shape = .sphere, .material = material, .model = .trs(.{ x, radius, z }, .identity, @splat(radius * 2)) });
            } else {
                const width = 0.6 + rng.float(f32) * 1.2;
                const height = 1 + rng.float(f32) * 6;
                const spin: math.Quat = .fromAxisAngle(.{ 0, 1, 0 }, rng.float(f32) * std.math.pi);
                try self.items.append(allocator, .{ .shape = .cube, .material = material, .model = .trs(.{ x, height / 2, z }, spin, .{ width, height, width }) });
            }
        }
        // An arch near the start, whose shadow falls on itself and the ground.
        try self.items.append(allocator, .{ .shape = .cube, .material = 3, .model = .trs(.{ -2, 2, 0 }, .identity, .{ 0.6, 4, 0.6 }) });
        try self.items.append(allocator, .{ .shape = .cube, .material = 3, .model = .trs(.{ 2, 2, 0 }, .identity, .{ 0.6, 4, 0.6 }) });
        try self.items.append(allocator, .{ .shape = .cube, .material = 3, .model = .trs(.{ 0, 4.3, 0 }, .identity, .{ 4.6, 0.6, 0.6 }) });
    }
};

/// Where each cascade ends: a blend of even and logarithmic slices, the "practical split scheme" of parallel-split
/// shadow maps (Zhang et al., 2006).
fn splitDistances(near: f32, far: f32) [cascade_count]f32 {
    var splits: [cascade_count]f32 = undefined;
    for (&splits, 1..) |*split, i| {
        const p = @as(f32, @floatFromInt(i)) / cascade_count;
        const logarithmic = near * std.math.pow(f32, far / near, p);
        const even = near + (far - near) * p;
        split.* = split_lambda * logarithmic + (1 - split_lambda) * even;
    }
    return splits;
}

const Box = struct { view_projection: Mat4, texel: f32 };

/// The sun's box around the slice of the view from `near` to `far`.
fn fit(camera: aura3d.Camera, near: f32, far: f32, sun_direction: Vec3) Box {
    const perspective = camera.projection.perspective;
    const forward = camera.forward();
    const right = camera.right();
    const up = math.cross(right, forward);
    const tan_y = @tan(perspective.fov_y / 2);
    const tan_x = tan_y * perspective.aspect;

    // A sphere around the slice's eight corners. Its radius depends on the slice only, not on where the camera looks,
    // so the box keeps its size as the camera turns. Rounded up, so float noise cannot change it either.
    var center: Vec3 = @splat(0);
    var corners: [8]Vec3 = undefined;
    for (0..8) |i| {
        const distance = if (i < 4) near else far;
        const sx: f32 = if (i & 1 == 0) -1 else 1;
        const sy: f32 = if (i & 2 == 0) -1 else 1;
        corners[i] = camera.position + math.scale(forward, distance) + math.scale(right, sx * distance * tan_x) + math.scale(up, sy * distance * tan_y);
        center += corners[i];
    }
    center = math.scale(center, 1.0 / 8.0);
    var radius: f32 = 0;
    for (corners) |corner| radius = @max(radius, math.distance(corner, center));
    radius = @ceil(radius * 16) / 16;

    const sun_up: Vec3 = if (@abs(sun_direction[1]) > 0.99) .{ 0, 0, 1 } else .{ 0, 1, 0 };
    const eye = center - math.scale(sun_direction, radius + caster_reach);
    const view: Mat4 = .lookAt(eye, center, sun_up);
    var projection: Mat4 = .orthographic(-radius, radius, -radius, radius, 0, 2 * radius + caster_reach);

    // Moves the box by whole texels only: where the world's origin lands in the map is rounded to a texel, and so is
    // everything else, so a shadow edge stays on the same texels as the camera moves.
    const origin = projection.mul(view).mulVec(.{ 0, 0, 0, 1 });
    const half = @as(f32, map_size) / 2;
    const snapped_x = (@round(origin[0] * half) - origin[0] * half) / half;
    const snapped_y = (@round(origin[1] * half) - origin[1] * half) / half;
    projection.cols[3][0] += snapped_x;
    projection.cols[3][1] += snapped_y;
    return .{ .view_projection = projection.mul(view), .texel = 2 * radius / map_size };
}
