//! Steps: `zig build` (every example), `run-<example>`, `test`, `test-leaks`, `test-gpu`, `fuzz`, `bench`, `docs`, `lint`.
//! Modules for others: `aura3d`, and the `zender` it was built with. For their `build.zig`: `addShaders`, `addPage`.

const std = @import("std");
const Emscripten = @import("zvkpu").Emscripten;
const canLink = @import("zvkpu").canLink;

/// The GPU layer the app host runs on.
pub const Gpu = enum { vulkan, wgpu };

/// Where windows come from. `sdl3` links the SDL3 installed on this machine (pkg-config `sdl3`), or for the web the one
/// Emscripten brings.
pub const Window = enum { none, sdl3 };

/// One `zig build run-<name>` each, from `examples/<name>/main.zig`, with its WGSL files as the module `shaders`.
const examples = [_]Example{
    .{ .name = "empty", .needs_window = false },
    .{ .name = "triangle", .shaders = &.{"examples/triangle/triangle.wgsl"} },
    .{ .name = "meshes", .shaders = &.{"examples/meshes/meshes.wgsl"} },
    .{ .name = "pbr", .shaders = &.{"examples/pbr/pbr.wgsl"} },
    .{ .name = "shadows", .shaders = &.{ "examples/shadows/shadows.wgsl", "examples/shadows/shadow_depth.wgsl" } },
    .{ .name = "hdr", .shaders = &.{
        "examples/hdr/scene.wgsl",
        "examples/hdr/bloom_down.wgsl",
        "examples/hdr/bloom_up.wgsl",
        "examples/hdr/present.wgsl",
    } },
    .{ .name = "ui" },
    .{ .name = "sandbox", .shaders = &.{"examples/pbr/pbr.wgsl"}, .files = &.{"examples/pbr/crate.png"}, .has_sound = true },
    .{ .name = "bench", .shaders = &.{ "examples/bench/quads.wgsl", "examples/pbr/pbr.wgsl" } },
};

const Example = struct {
    name: []const u8,
    /// Paths from the root of this package.
    shaders: []const []const u8 = &.{},
    /// Of other examples, to embed by their name.
    files: []const []const u8 = &.{},
    needs_window: bool = true,
    /// Uses zound, and the sounds of zound's own example.
    has_sound: bool = false,
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_web = target.result.os.tag == .emscripten;
    const gpu = b.option(Gpu, "gpu", "The GPU layer of the app host (default: vulkan, and wgpu for macOS and the web)") orelse
        if (is_web or target.result.os.tag == .macos) Gpu.wgpu else .vulkan;
    const window = b.option(
        Window,
        "window",
        "Where windows come from (default: sdl3 for this machine and the web, none when cross-compiling)",
    ) orelse if (is_web or target.query.isNative()) Window.sdl3 else .none;
    const naga = b.option([]const u8, "naga", "Path of naga-cli, instead of a build by cargo (see zender)");
    const ndk = b.option(
        []const u8,
        "android_ndk",
        "The Android NDK, needed for Android targets (default: $ANDROID_NDK_HOME)",
    ) orelse b.graph.environ_map.get("ANDROID_NDK_HOME");

    const zvkpu = if (ndk) |path|
        b.dependency("zvkpu", .{ .target = target, .optimize = optimize, .android_ndk = path })
    else
        b.dependency("zvkpu", .{ .target = target, .optimize = optimize });
    const framework: Framework = .init(b, .{
        .target = target,
        .optimize = optimize,
        .gpu = gpu,
        .window = window,
        .zender = b.dependency("zender", .{ .target = target, .optimize = optimize, .naga = naga }).module("zender"),
        .zvkpu = zvkpu.module("zvkpu"),
        .libc = try @import("zvkpu").androidLibc(b, target, ndk),
        .emscripten = if (is_web) try .find(b) else null,
    });
    if (is_web) b.addNamedLazyPath("web_js", zvkpu.namedLazyPath("web_js"));
    // Not for apps: they need neither these nor zui and zound, which only these use.
    if (b.isRoot()) {
        if (canLink(b, target)) addExamples(framework);
        addTools(framework);
    }

    const tests = framework.finish(b.addTest(.{ .root_module = framework.aura3d }));
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
    if (!is_web and canLink(b, target)) b.getInstallStep().dependOn(&tests.step);

    const docs = b.addInstallDirectory(.{
        .source_dir = b.addLibrary(.{ .name = "aura3d", .root_module = framework.aura3d }).getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Write the API documentation to zig-out/docs").dependOn(&docs.step);
    // For developers of this package. Its users do not need zlinter.
    if (b.isRoot()) if (b.lazyDependency("zlinter", .{ .optimize = .ReleaseSafe })) |zlinter| {
        const lint = b.addRunArtifact(zlinter.artifact("zlinter"));
        lint.addPassthruArgs();
        b.step("lint", "Check the code against PROJECT_STANDARDS.md (-- --fix formats it)").dependOn(&lint.step);

        const leaks = framework.finish(b.addTest(.{ .root_module = framework.aura3d, .test_runner = .{ .path = zlinter.namedLazyPath("leak_runner"), .mode = .simple } }));
        b.step("test-leaks", "Run the tests with each allocation failing in turn").dependOn(&b.addRunArtifact(leaks).step);
    };
}

/// WGSL files into a module for an app, as zender's `addShaders`, with the framework's own to include:
/// `// #include "mesh.wgsl"`. `aura3d` is the app's dependency.
pub fn addShaders(b: *std.Build, aura3d: *std.Build.Dependency, files: []const []const u8) *std.Build.Module {
    return @import("zender").addShaders(b, aura3d.module("zender"), .{ .files = files, .include = &.{aura3d.path("src/shaders")} });
}

/// For `wasm32-emscripten`: `zig-out/web/<name>.html` and what it loads, out of an app whose main file is that of `root`.
/// The result serves the page and opens it in a browser: make it the build's `run`. Its arguments are those of `emrun`,
/// such as `--no_browser`. `aura3d` is the app's dependency.
pub fn addPage(b: *std.Build, aura3d: *std.Build.Dependency, name: []const u8, root: *std.Build.Module) *std.Build.Step.Run {
    return linkPage(b, aura3d.builder, name, root);
}

/// `aura3d` is the build of this package: `b` itself for the examples.
fn linkPage(b: *std.Build, aura3d: *std.Build, name: []const u8, root: *std.Build.Module) *std.Build.Step.Run {
    const emscripten = Emscripten.find(b) catch @panic("the build of aura3d found it");
    const link = emscripten.run(b, "em++", b.fmt("link {s}.html", .{name}));
    // Zig has no libc for it. Their C files need the headers, also those of zui and zound.
    for (root.getGraph().modules) |module| module.addSystemIncludePath(emscripten.libcInclude(b));
    const app = b.addLibrary(.{ .name = name, .root_module = root });
    // What Zig's checks for C call, in debug builds: Emscripten links its own only when it compiled the C.
    app.bundle_ubsan_rt = true;
    app.bundle_compiler_rt = true;
    link.addFileArg(app.getEmittedBin());
    link.addArgs(&.{ "--use-port=emdawnwebgpu", "--use-port=sdl3" });
    link.addPrefixedFileArg("--js-library=", aura3d.named_lazy_paths.get("web_js").?);
    link.addPrefixedFileArg("--shell-file=", aura3d.path("src/host/page.html"));
    link.addArgs(&.{ "-sALLOW_MEMORY_GROWTH", "-sEXIT_RUNTIME", "-sSTACK_SIZE=1MB", switch (root.optimize orelse .debug) {
        .debug => "-O0",
        .safe, .fast => "-O3",
        .small => "-Oz",
    }, "-o" });
    const page = link.addOutputFileArg(b.fmt("{s}.html", .{name}));
    const install = b.addInstallDirectory(.{ .source_dir = page.dirname(), .install_dir = .prefix, .install_subdir = "web" });
    b.getInstallStep().dependOn(&install.step);

    const serve = emscripten.run(b, "emrun", b.fmt("serve {s}.html", .{name}));
    serve.addPassthruArgs();
    serve.addFileArg(page);
    return serve;
}

/// The library and all that comes with it, for this build's options.
const Framework = struct {
    b: *std.Build,
    options: Options,
    zender: *std.Build.Module,
    aura3d: *std.Build.Module,

    const Options = struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.Optimize,
        gpu: Gpu,
        window: Window,
        zender: *std.Build.Module,
        /// What the backends are made of.
        zvkpu: *std.Build.Module,
        libc: ?std.Build.LazyPath,
        /// Only for the web.
        emscripten: ?Emscripten,
    };

    fn init(b: *std.Build, options: Options) Framework {
        const zender = options.zender;
        const aura3d = b.addModule("aura3d", .{
            .root_source_file = b.path("src/root.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .imports = &.{
                .{ .name = "zender", .module = zender },
                .{ .name = "zvkpu", .module = options.zvkpu },
            },
            // stb_image allocates with malloc.
            .link_libc = true,
        });
        const build_options = b.addOptions();
        // Named after the package: Zig refuses two packages whose options are the same file.
        build_options.addOption([]const u8, "aura3d_version", @import("build.zig.zon").version);
        build_options.addOption(Gpu, "gpu", options.gpu);
        build_options.addOption(Window, "window", options.window);
        aura3d.addOptions("build_options", build_options);
        aura3d.addIncludePath(b.dependency("stb", .{}).path(""));
        aura3d.addCSourceFile(.{ .file = b.path("src/c/stb_image.c") });

        const self: Framework = .{ .b = b, .options = options, .zender = zender, .aura3d = aura3d };
        aura3d.addImport("shaders", self.shaders(&.{"src/shaders/debug_draw.wgsl"}));
        if (options.window == .sdl3) self.addSdl3();

        // For apps too, so that everyone has the same instance.
        b.modules.put(b.graph.arena, "zender", zender) catch @panic("OOM");
        return self;
    }

    /// What the app host needs.
    fn addSdl3(self: Framework) void {
        const sdl = self.b.addTranslateC(.{
            .root_source_file = self.b.path("src/host/sdl.h"),
            .target = self.options.target,
            .optimize = self.options.optimize,
        });
        self.aura3d.addImport("sdl", sdl.createModule());
        if (self.options.emscripten) |emscripten| return emscripten.addPort(sdl, "sdl3", "sysroot/include");
        sdl.linkSystemLibrary("sdl3", .{});
        self.aura3d.linkSystemLibrary("sdl3", .{});
    }

    fn shaders(self: Framework, files: []const []const u8) *std.Build.Module {
        return @import("zender").addShaders(self.b, self.zender, .{ .files = files, .include = &.{self.b.path("src/shaders")} });
    }

    fn executable(self: Framework, name: []const u8, root: *std.Build.Module) *std.Build.Step.Compile {
        return self.finish(self.b.addExecutable(.{ .name = name, .root_module = root }));
    }

    fn finish(self: Framework, compile: *std.Build.Step.Compile) *std.Build.Step.Compile {
        // Zig has no Android libc, and bionic links only dynamically.
        compile.setLibCFile(self.options.libc);
        if (self.options.libc != null) compile.linkage = .dynamic;
        return compile;
    }
};

/// Programs that need no window.
fn addTools(framework: Framework) void {
    const b = framework.b;
    const target = framework.options.target;
    const gpu_tests = b.createModule(.{
        .root_source_file = b.path("tests/gpu.zig"),
        .target = target,
        .optimize = framework.options.optimize,
        .imports = &.{
            .{ .name = "aura3d", .module = framework.aura3d },
            .{ .name = "zender", .module = framework.zender },
            .{ .name = "shaders", .module = framework.shaders(&.{
                "tests/shaders/doubles.wgsl",
                "tests/shaders/rects.wgsl",
                "tests/shaders/table.wgsl",
                "tests/shaders/mesh.wgsl",
                "tests/shaders/rays.wgsl",
            }) },
        },
    });
    if (!canLink(b, target)) {
        for ([_]*std.Build.Module{ framework.aura3d, gpu_tests }) |root|
            b.getInstallStep().dependOn(&b.addTest(.{ .root_module = root, .emit_object = true }).step);
        return;
    }
    const gpu_test = framework.finish(b.addTest(.{ .root_module = gpu_tests }));
    b.step("test-gpu", "Draw and compute on every backend, and check what comes out").dependOn(&b.addRunArtifact(gpu_test).step);
    // So that cross-compiling checks all the code. A page cannot run them.
    if (framework.options.emscripten == null) b.getInstallStep().dependOn(&gpu_test.step);

    const zui = b.lazyDependency("zui", .{ .target = target, .optimize = .ReleaseFast }) orelse return;
    const Tool = struct { step: []const u8, about: []const u8, file: []const u8, optimize: std.builtin.Optimize };
    for ([_]Tool{
        // Always optimized: timing a debug build says nothing.
        .{ .step = "bench", .about = "Time the work on the CPU: math, loading, jobs, an interface, sound", .file = "bench/main.zig", .optimize = .ReleaseFast },
        .{ .step = "fuzz", .about = "Load damaged files: -- <seconds> <files>...", .file = "tests/fuzz.zig", .optimize = framework.options.optimize },
    }) |tool| {
        const zound = b.lazyDependency("zound", .{ .target = target, .optimize = tool.optimize }) orelse return;
        const exe = framework.executable(tool.step, b.createModule(.{
            .root_source_file = b.path(tool.file),
            .target = target,
            .optimize = tool.optimize,
            .imports = &.{
                .{ .name = "aura3d", .module = framework.aura3d },
                .{ .name = "zui", .module = zui.module("zui") },
                .{ .name = "zound", .module = zound.module("zound") },
            },
        }));
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(tool.step, tool.about).dependOn(&run.step);
    }
}

fn addExamples(framework: Framework) void {
    const b = framework.b;
    const target = framework.options.target;
    const optimize = framework.options.optimize;
    // What several examples share: example code, not framework.
    const common = b.createModule(.{
        .root_source_file = b.path("examples/common/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aura3d", .module = framework.aura3d },
            .{ .name = "zender", .module = framework.zender },
            .{ .name = "shaders", .module = framework.shaders(&.{"examples/common/painter.wgsl"}) },
        },
    });
    const has_window = framework.options.window != .none;
    const zui = if (has_window) (b.lazyDependency("zui", .{ .target = target, .optimize = optimize }) orelse return).module("zui") else null;
    if (zui) |module| common.addImport("zui", module);
    for (examples) |example| {
        if (example.needs_window and !has_window) continue;
        const root = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{example.name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "aura3d", .module = framework.aura3d },
                .{ .name = "zender", .module = framework.zender },
                .{ .name = "zvkpu", .module = framework.options.zvkpu },
                .{ .name = "shaders", .module = framework.shaders(example.shaders) },
                .{ .name = "common", .module = common },
            },
        });
        if (zui) |module| root.addImport("zui", module);
        for (example.files) |file| root.addAnonymousImport(std.fs.path.basename(file), .{ .root_source_file = b.path(file) });
        if (example.has_sound) {
            const zound = b.lazyDependency("zound", .{ .target = target, .optimize = optimize, .device = .sdl3 }) orelse return;
            for ([_][]const u8{ "zound", "zound_sdl3" }) |name| root.addImport(name, zound.module(name));
            // The translation of SDL3 with Emscripten's headers, which zound does not know.
            if (framework.options.emscripten != null) zound.module("zound_sdl3").addImport("sdl", framework.aura3d.import_table.get("sdl").?);
            for ([_][]const u8{ "blip.wav", "orb_hum.wav", "music.ogg" }) |sound|
                root.addAnonymousImport(sound, .{ .root_source_file = zound.path(b.fmt("examples/{s}", .{sound})) });
        }

        const run = if (framework.options.emscripten != null) linkPage(b, b, example.name, root) else native: {
            const exe = framework.executable(example.name, root);
            b.installArtifact(exe);
            const run = b.addRunArtifact(exe);
            run.addPassthruArgs();
            break :native run;
        };
        b.step(b.fmt("run-{s}", .{example.name}), b.fmt("Run examples/{s}", .{example.name})).dependOn(&run.step);
    }
}
