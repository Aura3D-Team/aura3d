//! The Aura3D framework: what an app builds on top of zender, written once for every backend. Cameras, meshes, images,
//! materials, lights, text and the app host live here; zender stays a GPU interface.
//!
//! `const aura3d = @import("aura3d");`

/// Of this package, as its `build.zig.zon` says.
pub const version = @import("build_options").aura3d_version;

pub const math = @import("math.zig");
pub const Camera = @import("Camera.zig");
pub const Mesh = @import("Mesh.zig");
pub const obj = @import("obj.zig");
pub const Image = @import("Image.zig");
pub const gltf = @import("gltf.zig");
pub const DebugDraw = @import("DebugDraw.zig");
pub const jobs = @import("jobs.zig");
pub const AssetLoader = @import("AssetLoader.zig");
pub const backend = @import("backend.zig");

/// The window, input and frame loop of the examples. Empty in builds without a window (`-Dwindow=none`).
pub const host = if (@import("build_options").window != .none) @import("host.zig") else struct {};

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    // Namespaces are not followed by the line above, and their files hold the tests.
    std.testing.refAllDecls(math);
    std.testing.refAllDecls(obj);
    std.testing.refAllDecls(gltf);
    std.testing.refAllDecls(gltf.animation);
    std.testing.refAllDecls(jobs);
    // Not their `Gpu`: it has what they lack, as compile errors.
    inline for (backend.available) |Backend| {
        inline for (.{ Backend, Backend.Encoder, Backend.RenderPass, Backend.ComputePass }) |T| std.testing.refAllDecls(T);
    }
}
