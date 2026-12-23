//! The GPU of this build, chosen by `-Dgpu`. Used as `host.Gpu`.

const zender = @import("zender");
const build_options = @import("build_options");

/// What `Gpu` runs on.
pub const Backend = switch (build_options.gpu) {
    .vulkan => zender.backend.Vulkan,
    .wgpu => zender.backend.Wgpu,
};
/// The same type for everything the host runs.
pub const Gpu = zender.Gpu(Backend);
