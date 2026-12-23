//! The first triangle, in a window: the smallest program on the app host.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const shaders = @import("shaders");

const host = aura3d.host;

pub fn main(init: std.process.Init) !void {
    try host.run(Triangle, init, .{ .window = .{ .title = "Aura3D: triangle" } });
}

const Triangle = struct {
    pipeline: zender.Handle(.graphics_pipeline),

    pub fn init(context: *host.Context) !Triangle {
        return .{ .pipeline = try context.gpu.createGraphicsPipeline(.{
            .shader = shaders.triangle,
            .raster = .{ .colors = &.{.{ .format = context.gpu.surfaceFormat() }} },
            .label = "triangle",
        }) };
    }

    pub fn deinit(self: *Triangle, context: *host.Context) void {
        context.gpu.destroy(self.pipeline) catch {};
    }

    pub fn render(self: *Triangle, _: *host.Context, encoder: *host.Gpu.Encoder, target: zender.Handle(.texture)) !void {
        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.02, 0.02, 0.05, 1 } } }},
            .label = "triangle",
        });
        try pass.setPipeline(self.pipeline);
        pass.draw(.{ .vertices = 3 });
        pass.end();
    }
};
