//! Physically based materials and punctual lights. Without arguments: a grid of spheres from smooth to rough
//! (left to right) and from dielectric to metal (bottom to top), and a textured crate, under a sun, two moving point
//! lights, a spot and some ambient light. With a path to a `.glb` or `.gltf`, that model with its own materials.
//!
//! `zig build run-pbr -- DamagedHelmet.glb`. Right mouse and WASD to fly around, `G` shows
//! bounds and light ranges.
//!
//! The shading is `examples/common/pbr.wgsl`: Cook-Torrance GGX, as in the glTF specification's BRDF appendix.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;
const Handle = zender.Handle;

pub fn main(init: std.process.Init) !void {
    try host.run(Pbr, init, .{ .window = .{ .title = "Aura3D: PBR" } });
}

const Pbr = struct {
    lit: common.Lit,
    pipelines: common.GltfScene.Pipelines,
    /// The built-in scene, when no model was given.
    crate: ?Handle(.texture) = null,
    /// `grid_count` of them are set.
    grid: [25]common.Material = undefined,
    grid_count: usize = 0,
    crate_material: ?common.Material = null,
    /// The model to load, until `update` asks for it.
    path: ?[]const u8 = null,
    /// The model, once it is here.
    scene: ?common.GltfScene = null,
    camera: aura3d.Camera,
    fly: host.FlyCamera,
    debug: aura3d.DebugDraw,
    is_debug_shown: bool = false,

    pub fn init(context: *host.Context) !Pbr {
        const gpu = context.gpu;
        const lit: common.Lit = try .init(gpu, context.allocator, &.{});
        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect() });
        camera.setPosition(.{ 0, 1.5, 8 });
        camera.lookAt(.{ 0, 0.5, 0 });
        var self: Pbr = .{
            .lit = lit,
            .pipelines = .{
                .static = try lit.createPipeline(gpu, shaders.pbr, gpu.surfaceFormat(), .static),
                .skinned = try lit.createPipeline(gpu, shaders.pbr, gpu.surfaceFormat(), .skinned),
            },
            .camera = camera,
            .fly = .init(&camera),
            .debug = try .init(gpu, context.allocator, .{ .color = gpu.surfaceFormat(), .depth = .depth32_float }),
        };
        if (context.args.len > 1) self.path = context.args[1] else try self.buildGrid(context);
        return self;
    }

    pub fn deinit(self: *Pbr, context: *host.Context) void {
        const gpu = context.gpu;
        self.debug.deinit(gpu);
        if (self.scene) |*scene| scene.deinit(gpu);
        for (self.grid[0..self.grid_count]) |*material| material.deinit(gpu);
        if (self.crate_material) |*material| material.deinit(gpu);
        if (self.crate) |texture| gpu.destroy(texture) catch {};
        gpu.destroy(self.pipelines.static) catch {};
        gpu.destroy(self.pipelines.skinned) catch {};
        self.lit.deinit(gpu);
    }

    pub fn update(self: *Pbr, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
        if (self.path) |path| {
            self.path = null;
            log("loading {s}", .{path});
            try context.loader.submit(aura3d.gltf.Model, Request{ .self = self, .context = context, .path = path }, Request.load, Request.done);
        }
        if (context.input.wasPressed(.g)) self.is_debug_shown = !self.is_debug_shown;
        if (self.scene) |*scene| scene.update(context.time);
    }

    pub fn render(self: *Pbr, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        const gpu = context.gpu;

        const t: f32 = @floatCast(context.time);
        const lighting: common.Lighting = .init(&.{
            .directional(.{ -0.4, -1, -0.5 }, .{ 1, 0.96, 0.9 }, 2.5),
            .point(.{ 3 * @cos(t), 1.5, 3 * @sin(t) }, 8, .{ 1, 0.4, 0.2 }, 12),
            .point(.{ -3 * @cos(t * 0.7), 2.5, 2 }, 8, .{ 0.2, 0.5, 1 }, 12),
            .spot(.{ 0, 5, 3 }, .{ 0, -1, -0.5 }, 12, 0.25, 0.45, .{ 1, 1, 1 }, 20),
            .ambient(.{ 0.6, 0.7, 1 }, 0.08),
        });

        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.02, 0.025, 0.035, 1 } } }},
            .depth = .{ .texture = try self.lit.depth.fit(gpu, context.size) },
            .label = "pbr",
        });
        defer pass.end();
        if (self.scene) |*scene| {
            try scene.draw(gpu, &pass, &self.lit, self.pipelines, &self.camera, &lighting);
            if (self.is_debug_shown) for (scene.model.nodes, scene.world) |node, model| {
                const mesh = scene.model.meshes[node.mesh orelse continue];
                for (mesh.primitives) |primitive| try self.debug.box(primitive.mesh.bounds.box, model, aura3d.DebugDraw.green);
            };
        } else if (self.grid_count > 0) {
            try pass.setPipeline(self.pipelines.static);
            try self.lit.begin(gpu, &pass, &self.camera, &lighting, &.{}, &.{});
            for (0..5) |row| for (0..5) |column| {
                const position: math.Vec3 = .{ (@as(f32, @floatFromInt(column)) - 2) * 1.2, @as(f32, @floatFromInt(row)) * 1.2 - 1, -2 };
                try self.drawShape(gpu, &pass, .sphere, &self.grid[row * 5 + column], .translation(position));
            };
            const spin: math.Quat = .fromAxisAngle(.{ 0, 1, 0 }, t * 0.5);
            try self.drawShape(gpu, &pass, .cube, &self.crate_material.?, .trs(.{ 0, 0.2, 2 }, spin, .{ 1.2, 1.2, 1.2 }));
        }
        if (self.is_debug_shown) for (lighting.lights[0..lighting.count]) |light| {
            const at: math.Vec3 = light.position_range[0..3].*;
            const color = light.color_intensity[0..3].* ++ .{1};
            switch (light.kind) {
                .point => {
                    try self.debug.sphere(at, 0.1, color);
                    try self.debug.sphere(at, light.position_range[3], color);
                },
                .spot => try self.debug.cone(at, light.direction_cos_outer[0..3].*, light.position_range[3], std.math.acos(light.direction_cos_outer[3]), color),
                .directional, .ambient => {},
            }
        };
        try self.debug.draw(gpu, &pass, self.camera.viewProjection());
    }

    fn drawShape(self: *Pbr, gpu: *host.Gpu, pass: *host.Gpu.RenderPass, shape: common.Lit.Shape, material: *const common.Material, model: math.Mat4) !void {
        const buffers = self.lit.shapes.getPtrConst(shape);
        try self.lit.draw(pass, buffers, material, try self.lit.place(gpu, &.{model}));
        if (self.is_debug_shown) try self.debug.box(buffers.bounds.box, model, aura3d.DebugDraw.green);
    }

    fn buildGrid(self: *Pbr, context: *host.Context) !void {
        const gpu = context.gpu;
        const allocator = context.allocator;
        for (0..5) |row| for (0..5) |column| {
            self.grid[row * 5 + column] = try self.lit.materials.create(gpu, .{
                .base_color = .{ 0.9, 0.25, 0.15, 1 },
                .metallic = @as(f32, @floatFromInt(row)) / 4,
                .roughness = 0.05 + 0.95 * @as(f32, @floatFromInt(column)) / 4,
            }, .{});
            self.grid_count += 1;
        };
        var crate_image = try aura3d.Image.decode(allocator, @embedFile("crate.png"));
        defer crate_image.deinit(allocator);
        self.crate = try crate_image.upload(gpu, .{ .role = .color, .label = "crate" });
        self.crate_material = try self.lit.materials.create(gpu, .{ .roughness = 0.7 }, .{ .base_color = self.crate });
    }

    /// Reads and decodes on another thread, while the frames go on.
    const Request = struct {
        self: *Pbr,
        context: *host.Context,
        path: []const u8,

        fn load(request: Request, io: std.Io, allocator: std.mem.Allocator) !aura3d.gltf.Model {
            return aura3d.gltf.load(allocator, io, request.path);
        }

        fn done(request: Request, result: anyerror!aura3d.gltf.Model) void {
            const model = result catch |err| {
                if (err != error.Canceled) std.log.scoped(.pbr).err("{s}: {t}", .{ request.path, err });
                return;
            };
            request.self.show(request.context, model) catch |err| std.log.scoped(.pbr).err("{s}: {t}", .{ request.path, err });
        }
    };

    /// Takes the model, puts it on the GPU and turns the camera to it.
    fn show(self: *Pbr, context: *host.Context, model: aura3d.gltf.Model) !void {
        self.scene = try .init(context.gpu, context.allocator, model, &self.lit);
        log("{d} meshes, {d} materials, {d} nodes, {d} animations", .{ model.meshes.len, model.materials.len, model.nodes.len, model.animations.len });
        const bounds = model.computeBounds(self.scene.?.world);
        if (bounds.isEmpty()) return;
        const center = bounds.center();
        const radius = @max(math.distance(bounds.max, center), 1e-3);
        self.camera.setPosition(center + math.scale(math.normalize(math.Vec3{ 0.5, 0.35, 1 }), 2.2 * radius));
        self.camera.lookAt(center);
        self.fly = .init(&self.camera);
        self.fly.speed = radius;
    }
};

fn log(comptime fmt: []const u8, args: anytype) void {
    std.log.scoped(.pbr).info(fmt, args);
}
