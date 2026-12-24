//! What several examples share: the uniforms of `pbr.wgsl`, glTF materials on the GPU, and interfaces
//! made with zui. Example code, not framework: it stays out of zender and aura3d, for apps to copy and change.

const pbr = @import("pbr.zig");

pub const Lit = @import("Lit.zig");
pub const Batch = @import("Batch.zig");
pub const GltfScene = @import("GltfScene.zig");
pub const WindowTarget = @import("WindowTarget.zig");
pub const Interface = @import("Interface.zig");
pub const Painter = @import("Painter.zig");

pub const Light = pbr.Light;
pub const Lighting = pbr.Lighting;
pub const MaterialUniform = pbr.MaterialUniform;
pub const Material = pbr.Material;
pub const Maps = pbr.Maps;
pub const Materials = pbr.Materials;
