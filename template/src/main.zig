//! A lit, turning cube and a camera to fly. Start here and change it.

const std = @import("std");
const aura3d = @import("aura3d");
const zender = @import("zender");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;

pub fn main(init: std.process.Init) !void {
    try host.run(App, init, .{ .window = .{ .title = "My app: right mouse and WASD to fly" } });
}

/// Mirrors `Draw` in lit.wgsl.
const Draw = extern struct { view_projection: [16]f32, model: [16]f32, color: [4]f32 };

const App = struct {
    mesh_layout: zender.Handle(.bind_group_layout),
    draw_layout: zender.Handle(.bind_group_layout),
    draw_group: ?zender.Handle(.bind_group) = null,
    pipeline: zender.Handle(.graphics_pipeline),
    cube: aura3d.Mesh.Buffers,
    depth: zender.Handle(.texture) = .none,
    depth_size: [2]u32 = .{ 0, 0 },
    camera: aura3d.Camera,
    fly: host.FlyCamera,

    pub fn init(context: *host.Context) !App {
        const gpu = context.gpu;
        const mesh_layout = try aura3d.Mesh.createLayout(gpu);
        const draw_layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .uniform = .{ .dynamic = true } }} });
        var cube = try aura3d.Mesh.cube(context.allocator);
        defer cube.deinit(context.allocator);

        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect() });
        camera.setPosition(.{ 0, 1.5, 4 });
        camera.lookAt(.{ 0, 0, 0 });
        return .{
            .mesh_layout = mesh_layout,
            .draw_layout = draw_layout,
            .pipeline = try gpu.createGraphicsPipeline(.{
                .shader = shaders.lit,
                .raster = .{ .colors = &.{.{ .format = gpu.surfaceFormat() }}, .depth = .{} },
                .bind_group_layouts = &.{ mesh_layout, draw_layout },
            }),
            .cube = try cube.upload(gpu, mesh_layout),
            .camera = camera,
            .fly = .init(&camera),
        };
    }

    /// The host destroys what is left on the GPU when it ends.
    pub fn deinit(_: *App, _: *host.Context) void {}

    pub fn update(self: *App, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
    }

    pub fn render(self: *App, context: *host.Context, encoder: *host.Gpu.Encoder, target: zender.Handle(.texture)) !void {
        const gpu = context.gpu;
        if (!std.mem.eql(u32, &self.depth_size, &context.size)) {
            if (self.depth_size[0] > 0) try gpu.destroy(self.depth);
            self.depth = try gpu.createTexture(.{ .format = .depth32_float, .width = context.size[0], .height = context.size[1], .sampled = false, .target = true });
            self.depth_size = context.size;
        }

        const spin: math.Quat = .fromAxisAngle(.{ 0, 1, 0 }, @floatCast(context.time));
        const draw = try gpu.upload(Draw{
            .view_projection = self.camera.viewProjection().toArray(),
            .model = math.Mat4.trs(.{ 0, 0, 0 }, spin, .{ 1, 1, 1 }).toArray(),
            .color = .{ 0.9, 0.4, 0.2, 1 },
        });
        // Once: `upload` hands out offsets of one buffer.
        if (self.draw_group == null) self.draw_group = try gpu.createBindGroup(.{ .layout = self.draw_layout, .entries = &.{
            .{ .buffer = .{ .buffer = draw.buffer, .size = @sizeOf(Draw) } },
        } });

        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.02, 0.03, 0.05, 1 } } }},
            .depth = .{ .texture = self.depth },
            .label = "scene",
        });
        defer pass.end();
        try pass.setPipeline(self.pipeline);
        try pass.setBindGroup(0, self.cube.group, &.{});
        try pass.setBindGroup(1, self.draw_group.?, &.{draw.offset});
        try self.cube.draw(&pass, .{});
    }
};
