//! The frame loop of an example: window, GPU, events, resize, minimize and surface loss, so the example holds only its
//! technique. An example is a type with these functions:
//!
//! ```zig
//! pub fn init(context: *aura3d.host.Context) !Example
//! pub fn deinit(self: *Example, context: *aura3d.host.Context) void
//! pub fn update(self: *Example, context: *aura3d.host.Context) !void // optional: input and animation
//! pub fn render(self: *Example, context: *aura3d.host.Context, encoder: *aura3d.host.Gpu.Encoder, target: zender.Handle(.texture)) !void
//! ```
//!
//! `render` records passes that draw into `target`, the window's image of this frame, and the host presents it. Keys:
//! Esc quits, F3 shows the CPU and GPU times in the window's title, F11 covers the display.
//!
//! In debug builds an edited shader shows at once: see `ShaderWatcher`.
//!
//! On the web the browser asks for each frame, `run` never returns, and Esc is left to the browser, which gives the
//! mouse back with it.
//!
//! `AURA3D_FRAMES=<n>` stops after n frames, for runs nobody watches.

const std = @import("std");
const zender = @import("zender");
const Context = @import("Context.zig");
const Gpu = @import("gpu.zig").Gpu;
const Input = @import("Input.zig");
const Window = @import("Window.zig");
const ShaderWatcher = @import("ShaderWatcher.zig");
const AssetLoader = @import("../AssetLoader.zig");

const log = std.log.scoped(.aura3d_host);
const is_web = Window.is_web;

/// The window, and how frames are shown.
pub const Options = struct {
    window: Window.Options = .{},
    present_mode: zender.surface.PresentMode = .vsync,
    /// Bytes per frame for `gpu.upload` and `gpu.alloc`.
    upload_size: u64 = 16 * 1024 * 1024,
};

/// Opens the window and runs `Example` until it quits. Returns the first error.
pub fn run(comptime Example: type, init: std.process.Init, options: Options) !void {
    var window: Window = try .init(options.window);
    defer window.deinit();
    const first_size = window.pixelSize();
    const surface: zender.surface.Window = .{
        .native = try window.native(),
        .width = first_size[0],
        .height = first_size[1],
        .present_mode = options.present_mode,
    };
    var gpu: Gpu = try .init(init.gpa, init.io, .{
        .device = .{ .app_name = options.window.title, .window = surface, .timings = true },
        .upload_size = options.upload_size,
    });
    defer gpu.deinit();

    var loader: AssetLoader = .init(init.gpa, init.io, .{});

    var input: Input = .{};
    var context: Context = .{
        .gpu = &gpu,
        .window = &window,
        .input = &input,
        .loader = &loader,
        .allocator = init.gpa,
        .io = init.io,
        .args = try init.minimal.args.toSlice(init.arena.allocator()),
        .size = first_size,
        .dt = 0,
        .time = 0,
        .frame = 0,
    };
    var example: Example = Example.init(&context) catch |err| {
        loader.deinit();
        return err;
    };
    defer {
        // First: its last callbacks still use the example.
        loader.deinit();
        gpu.waitIdle() catch |err| log.warn("the GPU did not finish: {t}", .{err});
        example.deinit(&context);
    }

    var watcher: ShaderWatcher = .init(init.gpa, init.io);
    defer watcher.deinit();

    const start = now(init.io);
    var loop: Loop(Example) = .{
        .example = &example,
        .context = &context,
        .window = &window,
        .input = &input,
        .watcher = &watcher,
        .options = options,
        .max_frames = framesFromEnvironment(init.environ_map),
        .start = start,
        .last = start,
    };
    if (is_web) {
        emscripten_set_main_loop_arg(Loop(Example).webStep, &loop, 0, true);
        unreachable; // it leaves by a JavaScript exception, which keeps this stack and all it holds for the frames
    }
    while (try loop.step()) {}
}

extern fn emscripten_set_main_loop_arg(step: *const fn (?*anyopaque) callconv(.c) void, context: ?*anyopaque, fps: c_int, is_endless: bool) void;
extern fn emscripten_cancel_main_loop() void;

/// What stays from one frame to the next.
fn Loop(comptime Example: type) type {
    return struct {
        const Self = @This();

        example: *Example,
        context: *Context,
        window: *Window,
        input: *Input,
        watcher: *ShaderWatcher,
        options: Options,
        max_frames: ?u64,
        stats: Stats = .{},
        start: i96,
        last: i96,
        is_background: bool = false,

        /// One frame. False when it was the last.
        fn step(self: *Self) !bool {
            const context = self.context;
            const gpu = context.gpu;
            const window = self.window;
            if (self.max_frames) |max| if (context.frame >= max) return false;
            const events = window.poll(self.input);
            if (events.quit or (!is_web and self.input.wasPressed(.escape))) return false;
            if (self.input.wasPressed(.f3)) {
                self.stats.is_shown = !self.stats.is_shown;
                window.setTitle(self.options.window.title);
            }
            if (self.input.wasPressed(.f11)) window.setFullscreen(!window.isFullscreen());
            if (events.background) {
                try gpu.closeWindow();
                self.is_background = true;
            }
            if (events.foreground and self.is_background) {
                try openWindow(gpu, window, self.options.present_mode);
                self.is_background = false;
            }
            const size = window.pixelSize();
            gpu.resize(size[0], size[1]);
            context.size = size;

            const time = now(context.io);
            context.dt = @min(seconds(time - self.last), 0.1);
            context.time = seconds(time - self.start);
            self.last = time;
            _ = context.loader.poll();
            try self.watcher.poll(gpu);
            if (@hasDecl(Example, "update")) try self.example.update(context);
            const updated = now(context.io);
            if (context.is_quitting) return false;

            if (self.is_background or size[0] == 0 or size[1] == 0) {
                // Nothing to show: let the system have the time.
                if (!is_web) std.Io.sleep(context.io, .fromMilliseconds(16), .awake) catch {};
                return true;
            }
            var encoder = try gpu.beginFrame();
            if (try acquireOrReopen(gpu, window, self.options.present_mode)) |target| {
                try self.example.render(context, &encoder, target);
                const recorded = now(context.io);
                if (self.stats.is_shown) self.stats.add(gpu, window, .{ .frame = context.dt, .update = seconds(updated - time), .record = seconds(recorded - updated) });
            }
            gpu.endFrame() catch |err| {
                if (!isSurfaceLost(err)) return err;
                try reopen(gpu, window, self.options.present_mode);
            };
            context.frame += 1;
            return true;
        }

        fn webStep(context: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const goes_on = self.step() catch |err| stop: {
                log.err("stopped: {t}", .{err});
                break :stop false;
            };
            if (!goes_on) emscripten_cancel_main_loop();
        }
    };
}

fn acquireOrReopen(gpu: *Gpu, window: *Window, mode: zender.surface.PresentMode) !?zender.Handle(.texture) {
    return gpu.acquire() catch |err| {
        if (!isSurfaceLost(err)) return err;
        try reopen(gpu, window, mode);
        return null;
    };
}

/// Not every backend can lose it, and a `switch` takes only errors that are possible.
fn isSurfaceLost(err: anyerror) bool {
    return err == error.SurfaceLost;
}

fn reopen(gpu: *Gpu, window: *Window, mode: zender.surface.PresentMode) !void {
    log.info("the window's surface was lost: making a new one", .{});
    try gpu.closeWindow();
    try openWindow(gpu, window, mode);
}

fn openWindow(gpu: *Gpu, window: *Window, mode: zender.surface.PresentMode) !void {
    const size = window.pixelSize();
    try gpu.openWindow(.{ .native = try window.native(), .width = size[0], .height = size[1], .present_mode = mode });
}

/// Where a frame's time goes, averaged over half a second, in the window's title.
const Stats = struct {
    is_shown: bool = false,
    frames: u32 = 0,
    sum: Times = .{},

    /// In seconds.
    const Times = struct { frame: f32 = 0, update: f32 = 0, record: f32 = 0 };

    fn add(self: *Stats, gpu: *Gpu, window: *Window, times: Times) void {
        self.frames += 1;
        inline for (@typeInfo(Times).@"struct".field_names) |name| @field(self.sum, name) += @field(times, name);
        if (self.sum.frame < 0.5) return;
        defer {
            self.frames = 0;
            self.sum = .{};
        }
        const count: f32 = @floatFromInt(self.frames);
        var text: [512:0]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text);
        // What does not fit is cut: a scene with that many passes needs a real profiler.
        self.write(&writer, count, gpu) catch {};
        text[writer.end] = 0;
        window.setTitle(text[0..writer.end :0]);
    }

    fn write(self: *const Stats, writer: *std.Io.Writer, count: f32, gpu: *Gpu) std.Io.Writer.Error!void {
        const ms = std.time.ms_per_s / count;
        try writer.print("{d:.0} FPS, {d:.2} ms. CPU update {d:.2}, record {d:.2}. GPU", .{
            count / self.sum.frame, self.sum.frame * ms, self.sum.update * ms, self.sum.record * ms,
        });
        for (gpu.timings()) |timing| try writer.print(" {s} {d:.2}", .{
            timing.name, @as(f64, @floatFromInt(timing.duration_ns)) / std.time.ns_per_ms,
        });
    }
};

fn framesFromEnvironment(environment: *std.process.Environ.Map) ?u64 {
    const text = environment.get("AURA3D_FRAMES") orelse return null;
    return std.fmt.parseInt(u64, text, 10) catch {
        log.warn("AURA3D_FRAMES is not a number: {s}", .{text});
        return null;
    };
}

fn now(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn seconds(ns: i96) f32 {
    return @floatCast(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s);
}
