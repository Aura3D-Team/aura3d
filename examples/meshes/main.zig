//! A cube, a sphere and a floor from `aura3d.Mesh`, drawn through a camera with a depth buffer, and with smooth edges:
//! each pixel is four samples, averaged into the window's image at the end of the pass (MSAA). Right mouse and WASD to
//! fly around.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;
const Handle = zender.Handle;

pub fn main(init: std.process.Init) !void {
    try host.run(Meshes, init, .{ .window = .{ .title = "Aura3D: meshes" } });
}

/// Every GPU has 4 for the window's format and for depth.
const samples = 4;

/// What the shader's `Draw` holds.
const Draw = extern struct {
    view_projection: [16]f32,
    model: [16]f32,
    normal: [16]f32,
    color: [4]f32,
};

const Object = struct { buffers: aura3d.Mesh.Buffers, model: math.Mat4, color: [4]f32 };

const Meshes = struct {
    mesh_layout: Handle(.bind_group_layout),
    draw_layout: Handle(.bind_group_layout),
    /// Made at the first draw: it points into the upload ring, which `gpu.upload` names.
    draw_group: ?Handle(.bind_group),
    pipeline: Handle(.graphics_pipeline),
    color: common.WindowTarget,
    depth: common.WindowTarget,
    objects: [3]Object,
    camera: aura3d.Camera,
    fly: host.FlyCamera,

    pub fn init(context: *host.Context) !Meshes {
        const gpu = context.gpu;
        const mesh_layout = try aura3d.Mesh.createLayout(gpu);
        const draw_layout = try gpu.createBindGroupLayout(.{
            .entries = &.{.{ .uniform = .{ .dynamic = true } }},
            .label = "draw",
        });
        const pipeline = try gpu.createGraphicsPipeline(.{
            .shader = shaders.meshes,
            .raster = .{ .colors = &.{.{ .format = gpu.surfaceFormat() }}, .depth = .{}, .samples = samples },
            .bind_group_layouts = &.{ mesh_layout, draw_layout },
            .label = "meshes",
        });

        var objects: [3]Object = undefined;
        const makers = .{ aura3d.Mesh.cube, sphereOf2, aura3d.Mesh.plane };
        const places = [3]math.Mat4{
            .translation(.{ -1, 0.5, 0 }),
            .translation(.{ 1, 0.6, 0 }),
            .scaling(.{ 8, 1, 8 }),
        };
        const colors = [3][4]f32{ .{ 0.9, 0.4, 0.2, 1 }, .{ 0.2, 0.6, 0.9, 1 }, .{ 0.7, 0.7, 0.7, 1 } };
        inline for (makers, 0..) |make, i| {
            var mesh = try make(context.allocator);
            defer mesh.deinit(context.allocator);
            objects[i] = .{ .buffers = try mesh.upload(gpu, mesh_layout), .model = places[i], .color = colors[i] };
        }

        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect() });
        camera.setPosition(.{ 0, 2.5, 5 });
        camera.lookAt(.{ 0, 0.5, 0 });
        return .{
            .mesh_layout = mesh_layout,
            .draw_layout = draw_layout,
            .draw_group = null,
            .pipeline = pipeline,
            .color = .{ .format = gpu.surfaceFormat(), .samples = samples },
            .depth = .{ .samples = samples },
            .objects = objects,
            .camera = camera,
            .fly = .init(&camera),
        };
    }

    pub fn deinit(self: *Meshes, context: *host.Context) void {
        const gpu = context.gpu;
        for (&self.objects) |*object| object.buffers.deinit(gpu);
        self.color.deinit(gpu);
        self.depth.deinit(gpu);
        if (self.draw_group) |group| gpu.destroy(group) catch {};
        gpu.destroy(self.pipeline) catch {};
        gpu.destroy(self.draw_layout) catch {};
        gpu.destroy(self.mesh_layout) catch {};
    }

    pub fn update(self: *Meshes, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
        // The cube turns, so the light moves across its faces.
        const spin: math.Quat = .fromAxisAngle(.{ 0, 1, 0 }, @floatCast(context.time));
        self.objects[0].model = .trs(.{ -1, 0.5, 0 }, spin, .{ 1, 1, 1 });
    }

    pub fn render(self: *Meshes, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        const gpu = context.gpu;
        const view_projection = self.camera.viewProjection().toArray();

        var pass = try encoder.renderPass(.{
            .colors = &.{.{
                .texture = try self.color.fit(gpu, context.size),
                .load = .{ .clear = .{ 0.05, 0.06, 0.09, 1 } },
                // Only the average is kept.
                .store = false,
                .resolve = target,
            }},
            .depth = .{ .texture = try self.depth.fit(gpu, context.size) },
            .label = "meshes",
        });
        defer pass.end();
        try pass.setPipeline(self.pipeline);
        for (&self.objects) |*object| {
            const draw = try gpu.upload(Draw{
                .view_projection = view_projection,
                .model = object.model.toArray(),
                .normal = math.Mat4.fromMat3(object.model.normalMatrix()).toArray(),
                .color = object.color,
            });
            if (self.draw_group == null) self.draw_group = try gpu.createBindGroup(.{
                .layout = self.draw_layout,
                .entries = &.{.{ .buffer = .{ .buffer = draw.buffer, .size = @sizeOf(Draw) } }},
                .label = "draw",
            });
            try pass.setBindGroup(0, object.buffers.group, &.{});
            try pass.setBindGroup(1, self.draw_group.?, &.{draw.offset});
            try object.buffers.draw(&pass, .{});
        }
    }
};

fn sphereOf2(allocator: std.mem.Allocator) !aura3d.Mesh {
    return aura3d.Mesh.sphere(allocator, 2);
}
