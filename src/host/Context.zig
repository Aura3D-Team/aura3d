//! What an example gets from the host: the GPU, the window, this frame's input and timing.

const Context = @This();

const std = @import("std");
const Gpu = @import("gpu.zig").Gpu;
const Input = @import("Input.zig");
const Window = @import("Window.zig");
const AssetLoader = @import("../AssetLoader.zig");

gpu: *Gpu,
window: *Window,
input: *const Input,
/// Reads and decodes off the frame. The host polls it before `update`. Submit from `update`, not `init`, what points at
/// the example: it moves when `init` returns.
loader: *AssetLoader,
allocator: std.mem.Allocator,
io: std.Io,
/// The command line, the program's name first.
args: []const [:0]const u8,
/// The window in pixels. 0x0 while minimized.
size: [2]u32,
/// Seconds since the previous frame, at most a tenth of one, so a stall does not throw things across the scene.
dt: f32,
/// Seconds since the start.
time: f64,
/// Counts from 0.
frame: u64,
/// Set it to end the loop before the next frame.
is_quitting: bool = false,

/// Width / height, for `Camera.setAspect`. 1 while minimized.
pub fn aspect(self: *const Context) f32 {
    if (self.size[0] == 0 or self.size[1] == 0) return 1;
    return @as(f32, @floatFromInt(self.size[0])) / @as(f32, @floatFromInt(self.size[1]));
}
