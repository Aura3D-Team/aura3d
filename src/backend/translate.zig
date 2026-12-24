//! What both backends translate alike between zender and zvkpu, which do not know each other.

const std = @import("std");
const zender = @import("zender");
const zvkpu = @import("zvkpu");

/// The app's window, for zvkpu.
pub fn window(from: zender.surface.NativeWindow) zvkpu.surface.NativeWindow {
    return switch (from) {
        .wayland => |w| .{ .wayland = .{ .display = w.display, .surface = w.surface } },
        .xlib => |w| .{ .xlib = .{ .display = w.display, .window = w.window } },
        .xcb => |w| .{ .xcb = .{ .connection = w.connection, .window = w.window } },
        .win32 => |w| .{ .win32 = .{ .hinstance = w.hinstance, .hwnd = w.hwnd } },
        .android => |w| .{ .android = w },
        .metal_layer => |layer| .{ .metal_layer = layer },
        .canvas => |selector| .{ .canvas = selector },
    };
}

/// Replaces what `to` holds. Both of zvkpu's profilers give the same results.
pub fn timings(
    allocator: std.mem.Allocator,
    to: *std.ArrayList(zender.desc.Timing),
    results: []const zvkpu.Profiler.Result,
) std.mem.Allocator.Error!void {
    to.clearRetainingCapacity();
    try to.ensureUnusedCapacity(allocator, results.len);
    for (results) |result| to.appendAssumeCapacity(.{
        .name = result.name,
        .depth = result.depth,
        .start_ns = result.start_ns,
        .duration_ns = result.duration_ns,
    });
}
