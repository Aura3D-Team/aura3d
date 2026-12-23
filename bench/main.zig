//! How long the work on the CPU takes: math, loading, jobs, an interface, sound. `zig build bench` (ReleaseFast). Times
//! are per call, the median of several runs, so one slow run does not count.

const std = @import("std");
const aura3d = @import("aura3d");
const zui = @import("zui");
const zound = @import("zound");

const math = aura3d.math;
const Mat4 = math.Mat4;

const runs = 9;

pub fn main(init: std.process.Init) !void {
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const bench: Bench = .{ .out = &stdout.interface, .io = init.io, .allocator = init.gpa };
    try bench.out.print("{s:<28} {s:>12}\n", .{ "operation", "ns/call" });
    try bench.matrices();
    try bench.jobs();
    try bench.loading();
    try bench.interface();
    try bench.sound();
    try bench.out.flush();
}

const Bench = struct {
    out: *std.Io.Writer,
    io: std.Io,
    allocator: std.mem.Allocator,

    /// `op` gets the number of the call.
    fn report(self: Bench, name: []const u8, calls: usize, context: anytype, comptime op: fn (@TypeOf(context), usize) anyerror!void) !void {
        var times: [runs]f64 = undefined;
        for (&times) |*time| {
            const start = std.Io.Clock.awake.now(self.io);
            for (0..calls) |i| try op(context, i);
            const ns = start.durationTo(std.Io.Clock.awake.now(self.io)).nanoseconds;
            time.* = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(calls));
        }
        std.mem.sort(f64, &times, {}, std.sort.asc(f64));
        try self.out.print("{s:<28} {d:>12.1}\n", .{ name, times[runs / 2] });
        try self.out.flush();
    }

    fn matrices(self: Bench) !void {
        // Different ones for each call, so that the work cannot move out of the loop.
        var all: [64]Mat4 = undefined;
        for (&all, 0..) |*matrix, i| {
            const at: f32 = @floatFromInt(i);
            matrix.* = .trs(.{ at, 1, -2 }, .fromAxisAngle(.{ 0.3, 0.9, 0.1 }, at * 0.1), .{ 1, 2, 1.5 });
        }
        inline for (.{
            .{ "Mat4.mul", struct {
                fn op(ms: *const [64]Mat4, i: usize) !void {
                    std.mem.doNotOptimizeAway(ms[i & 63].mul(ms[(i + 1) & 63]));
                }
            }.op },
            .{ "Mat4.inverse", struct {
                fn op(ms: *const [64]Mat4, i: usize) !void {
                    std.mem.doNotOptimizeAway(ms[i & 63].inverse());
                }
            }.op },
            .{ "Mat4.normalMatrix", struct {
                fn op(ms: *const [64]Mat4, i: usize) !void {
                    std.mem.doNotOptimizeAway(ms[i & 63].normalMatrix());
                }
            }.op },
            .{ "Mat4.trs", struct {
                fn op(_: *const [64]Mat4, i: usize) !void {
                    const angle = @as(f32, @floatFromInt(i & 1023)) * 0.001;
                    std.mem.doNotOptimizeAway(Mat4.trs(.{ 1, 2, 3 }, .fromAxisAngle(.{ 0, 1, 0 }, angle), .{ 1, 1, 1 }));
                }
            }.op },
        }) |entry| try self.report(entry[0], 1 << 18, &all, entry[1]);
    }

    fn jobs(self: Bench) !void {
        const Context = struct { io: std.Io, values: [4096]i32 = @splat(0) };
        var context: Context = .{ .io = self.io };
        try self.report("jobs: 4096 additions", 500, &context, struct {
            fn op(c: *Context, _: usize) !void {
                aura3d.jobs.parallelFor(c.io, c.values.len, 1024, &c.values, struct {
                    fn add(values: *[4096]i32, begin: usize, end: usize) void {
                        for (values[begin..end]) |*value| value.* += 1;
                    }
                }.add);
            }
        }.op);
    }

    /// A grid of 120 by 120 vertices, as text.
    fn loading(self: Bench) !void {
        const side = 120;
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        for (0..side) |y| for (0..side) |x| try text.writer.print("v {d} {d} 0\n", .{ x, y });
        for (0..side - 1) |y| for (0..side - 1) |x| {
            const i = y * side + x + 1;
            try text.writer.print("f {d} {d} {d}\nf {d} {d} {d}\n", .{ i, i + 1, i + side, i + 1, i + side + 1, i + side });
        };
        const Context = struct { allocator: std.mem.Allocator, text: []const u8 };
        try self.report("obj: 28322 triangles", 5, Context{ .allocator = self.allocator, .text = text.written() }, struct {
            fn op(c: Context, _: usize) !void {
                var mesh = try aura3d.obj.parse(c.allocator, c.text);
                mesh.deinit(c.allocator);
            }
        }.op);
    }

    fn interface(self: Bench) !void {
        var glyphs: zui.text.GlyphCache = try .init(self.allocator);
        defer glyphs.deinit();
        var ui: zui.Ui = .init(self.allocator, .{ .font = &.builtin, .glyphs = &glyphs });
        defer ui.deinit();
        ui.resize(1280, 720, 1);
        const column = try ui.setContent(zui.widgets.Box, .{});
        const Context = struct {
            ui: *zui.Ui,
            buttons: [2]*zui.widgets.Button,
            label: *zui.widgets.Label,

            fn frame(c: *const @This()) !void {
                try c.ui.update(0.016);
                std.mem.doNotOptimizeAway(try c.ui.paint());
            }
        };
        const context: Context = .{
            .ui = &ui,
            .buttons = .{ try column.widget.add(zui.widgets.Button, .{ .text = "first" }), try column.widget.add(zui.widgets.Button, .{ .text = "second" }) },
            .label = try column.widget.add(zui.widgets.Label, .{ .text = "0" }),
        };
        try context.frame();
        try self.report("ui: pointer over 2 buttons", 1 << 14, &context, struct {
            fn op(c: *const Context, _: usize) !void {
                for (c.buttons) |button| _ = try c.ui.handle(.{ .pointer_move = .{ .position = button.widget.bounds.center(), .time_ns = 0 } });
            }
        }.op);
        for (0..1000) |i| {
            var name: [16]u8 = undefined;
            _ = try column.widget.add(zui.widgets.Selectable, .{ .text = std.fmt.bufPrint(&name, "Row {d}", .{i}) catch unreachable }); // four digits
        }
        try self.report("ui: idle, 1000 rows", 1 << 14, &context, struct {
            fn op(c: *const Context, _: usize) !void {
                try c.frame();
            }
        }.op);
        try self.report("ui: a label, 1000 rows", 50, &context, struct {
            fn op(c: *const Context, i: usize) !void {
                try c.label.print("{d}", .{i});
                try c.frame();
            }
        }.op);
    }

    /// 32 voices of one looping clip, a block of 256 stereo frames.
    fn sound(self: Bench) !void {
        const Context = struct { mixer: zound.Mixer, out: [512]f32 };
        var context: Context = .{ .mixer = try .init(self.allocator, .{}), .out = undefined };
        defer context.mixer.deinit();
        const samples = try self.allocator.alloc(f32, 8192);
        @memset(samples, 0.01);
        const clip = try context.mixer.addClip(.{ .samples = samples, .channels = 1, .sample_rate = context.mixer.sample_rate });
        for (0..32) |_| _ = context.mixer.play(.{ .clip = clip, .loop = true });
        try self.report("sound: 32 voices, 256 frames", 1000, &context, struct {
            fn op(c: *Context, _: usize) !void {
                c.mixer.mix(&c.out);
                std.mem.doNotOptimizeAway(&c.out);
            }
        }.op);
    }
};
