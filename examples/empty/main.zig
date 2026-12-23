//! The smallest example: starts the GPU without a window, says which one, and stops. If this builds and runs, the
//! workspace reaches zender and zvkpu.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");

pub fn main(init: std.process.Init) !void {
    inline for (zender.backend.available) |Backend| {
        if (zender.Gpu(Backend).init(init.gpa, init.io, .{})) |gpu_value| {
            var gpu = gpu_value;
            defer gpu.deinit();
            const view: aura3d.math.Mat4 = .lookAt(.{ 0, 0, 3 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
            std.log.info("{s} is up; the origin is {d} in front of the camera", .{
                @typeName(Backend), -view.transformPoint(.{ 0, 0, 0 })[2],
            });
            return;
        } else |err| std.log.warn("{s}: {t}", .{ @typeName(Backend), err });
    }
    return error.NoBackend;
}
