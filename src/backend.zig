//! What zender draws with: its backends over zvkpu. An app may bring one of its own instead, see docs/GUIDE.md.

const builtin = @import("builtin");

/// Vulkan: the modern tier.
pub const Vulkan = @import("backend/Vulkan.zig");
/// WebGPU: the portable tier.
pub const Wgpu = @import("backend/Wgpu.zig");

/// Those of this system, best first. An app that runs on any of them tries each until one starts:
///
/// ```zig
/// inline for (aura3d.backend.available) |Backend| {
///     if (App(Backend).init(allocator, io)) |app| return app.run() else |err| log.warn("{t}", .{err});
/// }
/// ```
pub const available = switch (builtin.os.tag) {
    // Neither has a Vulkan driver of its own. WebGPU runs on Metal there.
    .emscripten, .macos => .{Wgpu},
    else => .{ Vulkan, Wgpu },
};
