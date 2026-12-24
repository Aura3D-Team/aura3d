const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const naga = b.option([]const u8, "naga", "Path of naga-cli, instead of a build by cargo");
    const gpu = b.option(@import("aura3d").Gpu, "gpu", "vulkan or wgpu (default: vulkan, and wgpu for the web)");
    const aura3d = b.dependency("aura3d", .{ .target = target, .optimize = optimize, .naga = naga, .gpu = gpu });

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // Every module from `aura3d`, so that all parts share one zender.
        .imports = &.{
            .{ .name = "aura3d", .module = aura3d.module("aura3d") },
            .{ .name = "zender", .module = aura3d.module("zender") },
            .{ .name = "shaders", .module = @import("aura3d").addShaders(b, aura3d, &.{"src/lit.wgsl"}) },
        },
    });
    const run = if (target.result.os.tag == .emscripten) @import("aura3d").addPage(b, aura3d, "app", root) else native: {
        const app = b.addExecutable(.{ .name = "app", .root_module = root });
        b.installArtifact(app);
        break :native b.addRunArtifact(app);
    };
    b.step("run", "Run the app").dependOn(&run.step);
}
