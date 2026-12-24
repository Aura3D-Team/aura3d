//! Frame rates for 100 to 8000 quads and for 5000 lit objects, three rounds each, written as JSON:
//!
//!     zig build run-bench -Doptimize=ReleaseFast -- benchmark_result.json ["8000 quads"]
//!
//! With the name of a scene, only that one runs. `median_record_ms` leaves out acquiring and presenting, which a slow
//! display path can dominate. `median_gpu_ms` is what the GPU takes to draw the scene.

const std = @import("std");
const zender = @import("zender");
const zvkpu = @import("zvkpu");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");
const Quads = @import("Quads.zig");

const host = aura3d.host;
const math = aura3d.math;

const scenes = [_]Scene{
    .{ .name = "100 quads", .count = 100, .kind = .quads },
    .{ .name = "500 quads", .count = 500, .kind = .quads },
    .{ .name = "2000 quads", .count = 2000, .kind = .quads },
    .{ .name = "5000 quads", .count = 5000, .kind = .quads },
    .{ .name = "8000 quads", .count = 8000, .kind = .quads },
    // Of one mesh and material.
    .{ .name = "5000 objects", .count = 5000, .kind = .objects },
    // Another mesh and material than the one before, each time.
    .{ .name = "5000 mixed", .count = 5000, .kind = .mixed },
};
const max_objects = 5000;
const rounds = 3;
const warmup_seconds = 0.5;
const warmup_frames = 30;
const measure_seconds = 2;
const max_samples = 1 << 17;

pub fn main(init: std.process.Init) !void {
    tracking = .init(init.gpa, "bench");
    var counted = init;
    counted.gpa = tracking.allocator();
    try host.run(Bench, counted, .{ .window = .{ .title = "Aura3D: bench" }, .present_mode = .uncapped });
}

/// Counts what everything allocates, the host included.
var tracking: zvkpu.TrackingAllocator = undefined;

const Scene = struct { name: []const u8, count: u32, kind: enum { quads, objects, mixed } };
const Round = struct { frame_ms: zvkpu.stats.Summary, seconds: f64, record_ms: f64, gpu_ms: f64, low_ms: f64, allocations: f64, bytes: f64 };

const Bench = struct {
    lit: common.Lit,
    batch: common.Batch,
    lit_pipeline: zender.Handle(.graphics_pipeline),
    materials: [2]common.Material,
    camera: aura3d.Camera,
    models: []math.Mat4,
    quads: Quads,
    /// One is set per step.
    results: [scenes.len][rounds]Round = undefined,
    only: ?[]const u8,
    /// Counts through every scene once per round.
    step: usize = 0,
    samples: []f64,
    scratch: []f64,
    count: usize = 0,
    warmed_seconds: f64 = 0,
    warmed_frames: u32 = 0,
    measured_seconds: f64 = 0,
    record_seconds: f64 = 0,
    gpu_seconds: f64 = 0,
    /// Set when a scene starts to count.
    before: zvkpu.TrackingAllocator.Snapshot = undefined,

    pub fn init(context: *host.Context) !Bench {
        const gpu = context.gpu;
        const only = if (context.args.len > 2) context.args[2] else null;
        if (only) |name| for (scenes) |scene| {
            if (std.mem.eql(u8, scene.name, name)) break;
        } else {
            std.log.err("there is no scene {s}", .{name});
            return error.InvalidArgument;
        };
        const lit: common.Lit = try .init(gpu, context.allocator, &.{});
        var camera: aura3d.Camera = .perspective(.{ .aspect = context.aspect() });
        camera.setPosition(.{ 0, 0, 60 });
        const models = try context.allocator.alloc(math.Mat4, max_objects);
        for (models, 0..) |*model, i| {
            const at: math.Vec3 = .{ (@as(f32, @floatFromInt(i % 100)) - 50) * 1.1, (@as(f32, @floatFromInt(i / 100)) - 25) * 1.1, 0 };
            model.* = .trs(at, .fromAxisAngle(.{ 0.3, 1, 0.1 }, 0.01 * @as(f32, @floatFromInt(i))), @splat(0.8));
        }
        return .{
            .lit = lit,
            .batch = .init(context.allocator),
            .lit_pipeline = try lit.createPipeline(gpu, shaders.pbr, gpu.surfaceFormat(), .static),
            .materials = .{
                try lit.materials.create(gpu, .{ .base_color = .{ 0.9, 0.4, 0.2, 1 }, .roughness = 0.5 }, .{}),
                try lit.materials.create(gpu, .{ .base_color = .{ 0.2, 0.5, 0.9, 1 }, .roughness = 0.5 }, .{}),
            },
            .camera = camera,
            .models = models,
            .quads = try .init(gpu, gpu.surfaceFormat(), lit.materials.white),
            .only = only,
            .samples = try context.allocator.alloc(f64, max_samples),
            .scratch = try context.allocator.alloc(f64, max_samples),
        };
    }

    pub fn deinit(self: *Bench, context: *host.Context) void {
        const gpu = context.gpu;
        self.quads.deinit(gpu);
        for (&self.materials) |*material| material.deinit(gpu);
        gpu.destroy(self.lit_pipeline) catch {};
        self.batch.deinit();
        self.lit.deinit(gpu);
        context.allocator.free(self.models);
        context.allocator.free(self.samples);
        context.allocator.free(self.scratch);
    }

    /// Between frames: `dt` is how long the last one took.
    pub fn update(self: *Bench, context: *host.Context) !void {
        while (self.step < rounds * scenes.len and !self.isWanted(self.step % scenes.len)) self.step += 1;
        if (self.step == rounds * scenes.len) {
            if (!context.is_quitting) try self.report(context);
            context.is_quitting = true;
            return;
        }
        if (self.warmed_seconds < warmup_seconds or self.warmed_frames < warmup_frames) {
            self.warmed_seconds += context.dt;
            self.warmed_frames += 1;
            self.record_seconds = 0;
            self.gpu_seconds = 0;
            self.before = tracking.snapshot();
            return;
        }
        self.samples[self.count] = context.dt * std.time.ms_per_s;
        self.count += 1;
        self.measured_seconds += context.dt;
        for (context.gpu.timings()) |timing| self.gpu_seconds += @as(f64, @floatFromInt(timing.duration_ns)) / std.time.ns_per_s;
        if (self.measured_seconds >= measure_seconds or self.count == max_samples) self.finish();
    }

    pub fn render(self: *Bench, context: *host.Context, encoder: *host.Gpu.Encoder, target: zender.Handle(.texture)) !void {
        const scene = scenes[self.step % scenes.len];
        const depth = if (scene.kind == .quads) null else try self.lit.depth.fit(context.gpu, context.size);
        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.05, 0.05, 0.08, 1 } } }},
            .depth = if (depth) |texture| .{ .texture = texture } else null,
            .label = "scene",
        });
        const start = std.Io.Clock.awake.now(context.io);
        if (scene.kind == .quads) try self.drawQuads(context, &pass, scene.count) else try self.drawObjects(context, &pass, scene);
        pass.end();
        const ns: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(context.io)).nanoseconds);
        self.record_seconds += ns / std.time.ns_per_s;
    }

    fn drawQuads(self: *Bench, context: *host.Context, pass: *host.Gpu.RenderPass, count: u32) !void {
        const batch = try Quads.alloc(context.gpu, count);
        const cell = 16;
        for (batch.items, 0..) |*quad, i| quad.* = .{
            .position = .{ @floatFromInt(i % 80 * cell), @floatFromInt(i / 80 * cell) },
            .size = .{ cell - 2, cell - 2 },
            .color = .{ 243, 170, 124, 255 },
        };
        try self.quads.draw(context.gpu, pass, batch, context.size);
    }

    fn drawObjects(self: *Bench, context: *host.Context, pass: *host.Gpu.RenderPass, scene: Scene) !void {
        const gpu = context.gpu;
        const lighting: common.Lighting = .init(&.{ .directional(.{ -0.4, -1, -0.5 }, .{ 1, 1, 1 }, 2), .ambient(.{ 1, 1, 1 }, 0.15) });
        try pass.setPipeline(self.lit_pipeline);
        try self.lit.begin(gpu, pass, &self.camera, &lighting, &.{}, &.{});
        const shapes: [2]*const aura3d.Mesh.Buffers = .{ self.lit.shapes.getPtrConst(.cube), self.lit.shapes.getPtrConst(.plane) };
        const models = self.models[0..scene.count];
        if (scene.kind == .objects) return self.lit.draw(pass, shapes[0], &self.materials[0], try self.lit.place(gpu, models));
        self.batch.clear();
        for (models, 0..) |model, i| try self.batch.add(shapes[i % 2], &self.materials[i % 2], model);
        try self.batch.place(gpu, &self.lit, self.camera.frustum());
        try self.batch.draw(pass, &self.lit);
    }

    fn isWanted(self: *const Bench, scene: usize) bool {
        return if (self.only) |name| std.mem.eql(u8, name, scenes[scene].name) else true;
    }

    fn finish(self: *Bench) void {
        const after = tracking.snapshot();
        const frames: f64 = @floatFromInt(self.count);
        const summary = zvkpu.stats.summarize(self.samples[0..self.count], self.scratch);
        // `scratch` holds them sorted no longer, so again for the mean of the slowest hundredth.
        std.mem.sort(f64, self.samples[0..self.count], {}, std.sort.desc(f64));
        const slowest = self.samples[0 .. (self.count + 99) / 100];
        var low: f64 = 0;
        for (slowest) |sample| low += sample;
        self.results[self.step % scenes.len][self.step / scenes.len] = .{
            .frame_ms = summary,
            .seconds = self.measured_seconds,
            .record_ms = self.record_seconds / frames * std.time.ms_per_s,
            .gpu_ms = self.gpu_seconds / frames * std.time.ms_per_s,
            .low_ms = low / @as(f64, @floatFromInt(slowest.len)),
            .allocations = @as(f64, @floatFromInt(after.allocations - self.before.allocations)) / frames,
            .bytes = @as(f64, @floatFromInt(after.allocated_bytes - self.before.allocated_bytes)) / frames,
        };
        self.step += 1;
        self.count = 0;
        self.warmed_seconds = 0;
        self.warmed_frames = 0;
        self.measured_seconds = 0;
    }

    fn report(self: *Bench, context: *host.Context) !void {
        const path = if (context.args.len > 1) context.args[1] else "benchmark_result.json";
        const file = try std.Io.Dir.cwd().createFile(context.io, path, .{});
        defer file.close(context.io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(context.io, &buffer);
        var json: std.json.Stringify = .{ .writer = &writer.interface, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        inline for (.{
            .{ "rounds", rounds },
            .{ "warmup_ms", warmup_seconds * std.time.ms_per_s },
            .{ "warmup_frames", warmup_frames },
            .{ "measure_ms", measure_seconds * std.time.ms_per_s },
        }) |field| {
            try json.objectField(field[0]);
            try json.write(field[1]);
        }
        try json.objectField("tiers");
        try json.beginArray();
        for (scenes, &self.results, 0..) |scene, *results, index| {
            if (!self.isWanted(index)) continue;
            const fps = medianOf(results, fpsOf);
            var low = fpsOf(results[0]);
            var high = low;
            for (results) |round| {
                low = @min(low, fpsOf(round));
                high = @max(high, fpsOf(round));
            }
            const record_ms = medianOf(results, recordMs);
            const gpu_ms = medianOf(results, gpuMs);
            try json.write(.{
                .scene = scene.name,
                .rounds = rounds,
                .median_fps = fps,
                .fps_min = low,
                .fps_max = high,
                .spread_pct = (high - low) / fps * 100,
                .median_low_1pct_fps = medianOf(results, lowFps),
                .median_frame_ms = medianOf(results, meanMs),
                .median_p95_frame_ms = medianOf(results, p95Ms),
                .median_p99_frame_ms = medianOf(results, p99Ms),
                .median_frames = medianOf(results, framesOf),
                .allocs_per_frame = medianOf(results, allocationsOf),
                .bytes_per_frame = medianOf(results, bytesOf),
                .median_record_ms = record_ms,
                .median_gpu_ms = gpu_ms,
            });
            std.log.info("{s}: {d:.0} fps median ({d:.0} to {d:.0}), {d:.3} ms recording, {d:.3} ms on the GPU", .{ scene.name, fps, low, high, record_ms, gpu_ms });
        }
        try json.endArray();
        try json.endObject();
        try writer.interface.flush();
        std.log.info("written to {s}", .{path});
    }
};

fn medianOf(results: *const [rounds]Round, comptime of: fn (Round) f64) f64 {
    var values: [rounds]f64 = undefined;
    for (&values, results) |*value, round| value.* = of(round);
    std.mem.sort(f64, &values, {}, std.sort.asc(f64));
    return zvkpu.stats.percentile(&values, 0.5);
}

fn fpsOf(round: Round) f64 {
    return framesOf(round) / round.seconds;
}
fn lowFps(round: Round) f64 {
    return std.time.ms_per_s / round.low_ms;
}
fn framesOf(round: Round) f64 {
    return @floatFromInt(round.frame_ms.count);
}
fn meanMs(round: Round) f64 {
    return round.frame_ms.mean;
}
fn p95Ms(round: Round) f64 {
    return round.frame_ms.p95;
}
fn p99Ms(round: Round) f64 {
    return round.frame_ms.p99;
}
fn recordMs(round: Round) f64 {
    return round.record_ms;
}
fn gpuMs(round: Round) f64 {
    return round.gpu_ms;
}
fn allocationsOf(round: Round) f64 {
    return round.allocations;
}
fn bytesOf(round: Round) f64 {
    return round.bytes;
}
