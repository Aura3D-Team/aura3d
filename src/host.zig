//! The app host: a window, input, and the frame loop that runs an example on the backend chosen at build time
//! (`-Dgpu=vulkan` or `-Dgpu=wgpu`). Only in builds with a window (`-Dwindow=sdl3`).

const gpu = @import("host/gpu.zig");

/// SDL3 itself, for what the types here leave out: cursors, text input, the clipboard.
pub const sdl = @import("sdl");

pub const Backend = gpu.Backend;
pub const Gpu = gpu.Gpu;

pub const Window = @import("host/Window.zig");
pub const Input = @import("host/Input.zig");
pub const Context = @import("host/Context.zig");
pub const FlyCamera = @import("host/FlyCamera.zig");
pub const Options = @import("host/run.zig").Options;
pub const run = @import("host/run.zig").run;
