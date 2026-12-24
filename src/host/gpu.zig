//! The GPU of this build, used as `host.Gpu`. `-Dgpu` chooses it, or the app brings its own backend, in its main file:
//!
//! ```zig
//! pub const aura3d_backend = @import("MyBackend.zig");
//! ```

const zender = @import("zender");
const root = @import("root");
const backend = @import("../backend.zig");
const build_options = @import("build_options");

/// What `Gpu` runs on.
pub const Backend = if (@hasDecl(root, "aura3d_backend")) root.aura3d_backend else switch (build_options.gpu) {
    .vulkan => backend.Vulkan,
    .wgpu => backend.Wgpu,
};
/// The same type for everything the host runs.
pub const Gpu = zender.Gpu(Backend);
