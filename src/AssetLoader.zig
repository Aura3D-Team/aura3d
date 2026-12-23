//! Work off the frame, such as reading and decoding files, whose results come back on the app's thread, where the GPU
//! may be used:
//!
//! ```zig
//! var loader: aura3d.AssetLoader = .init(gpa, io, .{});
//! defer loader.deinit();
//! try loader.submit(aura3d.gltf.Model, Request{ .scene = &scene, .path = "robot.glb" }, Request.load, Request.done);
//! // each frame:
//! loader.poll();
//!
//! const Request = struct {
//!     scene: *Scene,
//!     path: []const u8,
//!     /// On another thread.
//!     fn load(self: Request, io: std.Io, gpa: std.mem.Allocator) !aura3d.gltf.Model {
//!         return aura3d.gltf.load(gpa, io, self.path);
//!     }
//!     /// In `poll`.
//!     fn done(self: Request, result: anyerror!aura3d.gltf.Model) void {
//!         self.scene.model = result catch |err| return log.err("{s}: {t}", .{ self.path, err });
//!     }
//! };
//! ```
//!
//! Every call but the jobs themselves belongs to one thread. `done` runs exactly once for each job that was submitted,
//! also when the loader goes: with `error.Canceled` if the job did not run. So whoever gets a result frees it.
//!
//! Finished jobs come back through an atomic list, without locks; `poll` starts the ones that waited.

const AssetLoader = @This();

const std = @import("std");

/// Must be safe to use from several threads: the jobs get it.
allocator: std.mem.Allocator,
io: std.Io,
max_running: u32,
running: u32,
/// Submitted, first in first out, for when fewer than `max_running` run.
waiting: std.SinglyLinkedList,
waiting_last: ?*std.SinglyLinkedList.Node,
/// Newest first. The jobs push, the app's thread takes all.
finished: std.atomic.Value(?*Job),
/// Counts pushes to `finished`, for `wait` to sleep on.
finish_count: std.atomic.Value(u32),
tasks: std.Io.Group,
/// Nothing starts any more: a `done` may still submit, and gets its job back canceled.
is_closing: bool,

/// How much runs at once.
pub const Options = struct {
    /// Jobs at once. Reading and decoding rarely gain from more than a few.
    max_running: u32 = 4,
};

const Job = struct {
    node: std.SinglyLinkedList.Node = .{},
    next_finished: ?*Job = null,
    /// On another thread.
    run: *const fn (job: *Job, io: std.Io, allocator: std.mem.Allocator) void,
    /// On the app's thread. Frees the job.
    finish: *const fn (job: *Job, allocator: std.mem.Allocator) void,
};

pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) AssetLoader {
    return .{
        .allocator = allocator,
        .io = io,
        .max_running = @max(options.max_running, 1),
        .running = 0,
        .waiting = .{},
        .waiting_last = null,
        .finished = .init(null),
        .finish_count = .init(0),
        .tasks = .init,
        .is_closing = false,
    };
}

/// Cancels what runs, waits for it, and calls every `done` that is left. Must not move between `submit` and here.
pub fn deinit(self: *AssetLoader) void {
    self.is_closing = true;
    self.tasks.cancel(self.io);
    _ = self.deliver();
    // Never started: their result still says `error.Canceled`.
    while (self.waiting.popFirst()) |node| {
        if (self.waiting.first == null) self.waiting_last = null;
        const job: *Job = @fieldParentPtr("node", node);
        job.finish(job, self.allocator);
    }
    self.* = undefined;
}

/// Runs `work(context, io, allocator)` on another thread, and `done(context, result)` in a later `poll`. `context` is
/// copied; what it points to must live until `done`.
pub fn submit(
    self: *AssetLoader,
    comptime Result: type,
    context: anytype,
    comptime work: fn (context: @TypeOf(context), io: std.Io, allocator: std.mem.Allocator) anyerror!Result,
    comptime done: fn (context: @TypeOf(context), result: anyerror!Result) void,
) std.mem.Allocator.Error!void {
    const Typed = struct {
        job: Job = .{ .run = run, .finish = finish },
        context: @TypeOf(context),
        result: anyerror!Result = error.Canceled,

        fn run(job: *Job, io: std.Io, allocator: std.mem.Allocator) void {
            const typed: *@This() = @fieldParentPtr("job", job);
            typed.result = work(typed.context, io, allocator);
        }

        fn finish(job: *Job, allocator: std.mem.Allocator) void {
            const typed: *@This() = @fieldParentPtr("job", job);
            const kept = typed.*;
            // First, so `done` can submit again without holding on to this one.
            allocator.destroy(typed);
            done(kept.context, kept.result);
        }
    };
    const typed = try self.allocator.create(Typed);
    typed.* = .{ .context = context };
    const node = &typed.job.node;
    if (self.waiting_last) |last| last.insertAfter(node) else self.waiting.prepend(node);
    self.waiting_last = node;
    self.start();
}

/// Calls `done` for each job that finished since the last call, in the order they finished, and starts waiting ones.
/// Call it once a frame. Returns how many finished.
pub fn poll(self: *AssetLoader) usize {
    const count = self.deliver();
    self.start();
    return count;
}

/// Submitted, and `done` not called yet.
pub fn pending(self: *const AssetLoader) usize {
    return self.running + self.waiting.len();
}

/// Blocks until every job is done, their `done` included. For loading screens and tools.
pub fn wait(self: *AssetLoader) std.Io.Cancelable!void {
    while (self.pending() > 0) {
        const seen = self.finish_count.load(.acquire);
        if (self.poll() == 0) try self.io.futexWait(u32, &self.finish_count.raw, seen);
    }
}

fn deliver(self: *AssetLoader) usize {
    // Newest first: turned around, so the first to finish is the first to come back.
    var newest = self.finished.swap(null, .acquire);
    var oldest: ?*Job = null;
    while (newest) |job| {
        newest = job.next_finished;
        job.next_finished = oldest;
        oldest = job;
    }
    var count: usize = 0;
    while (oldest) |job| : (count += 1) {
        oldest = job.next_finished;
        self.running -= 1;
        job.finish(job, self.allocator);
    }
    return count;
}

fn start(self: *AssetLoader) void {
    while (!self.is_closing and self.running < self.max_running) {
        const node = self.waiting.popFirst() orelse return;
        if (self.waiting.first == null) self.waiting_last = null;
        const job: *Job = @fieldParentPtr("node", node);
        self.running += 1;
        self.tasks.concurrent(self.io, runJob, .{ self, job }) catch {
            // No threads to be had: late is better than never.
            runJob(self, job);
        };
    }
}

fn runJob(self: *AssetLoader, job: *Job) void {
    job.run(job, self.io, self.allocator);
    var head = self.finished.load(.monotonic);
    while (true) {
        job.next_finished = head;
        head = self.finished.cmpxchgWeak(head, job, .release, .monotonic) orelse break;
    }
    _ = self.finish_count.fetchAdd(1, .release);
    self.io.futexWake(u32, &self.finish_count.raw, 1);
}

const TestJob = struct {
    log: *std.ArrayList(usize),
    index: usize,

    fn work(self: TestJob, _: std.Io, allocator: std.mem.Allocator) ![]u8 {
        if (self.index == 13) return error.Unlucky;
        const bytes = try allocator.alloc(u8, self.index + 1);
        @memset(bytes, @intCast(self.index));
        return bytes;
    }

    fn done(self: TestJob, result: anyerror![]u8) void {
        const bytes = result catch |err| {
            const is_expected = err == error.Canceled or err == error.OutOfMemory or self.index == 13;
            // Only tests get here, and this fails them.
            std.testing.expect(is_expected) catch @panic("an unexpected failure");
            return self.log.appendAssumeCapacity(self.index);
        };
        defer std.testing.allocator.free(bytes);
        std.debug.assert(bytes.len == self.index + 1 and bytes[self.index] == self.index);
        self.log.appendAssumeCapacity(self.index);
    }
};

test "every job comes back once, on this thread" {
    const allocator = std.testing.allocator;
    var log: std.ArrayList(usize) = try .initCapacity(allocator, 100);
    defer log.deinit(allocator);
    var loader: AssetLoader = .init(allocator, std.testing.io, .{});
    defer loader.deinit();
    for (0..100) |i| try loader.submit([]u8, TestJob{ .log = &log, .index = i }, TestJob.work, TestJob.done);
    try std.testing.expectEqual(100, loader.pending());
    try loader.wait();
    try std.testing.expectEqual(0, loader.pending());
    std.mem.sort(usize, log.items, {}, std.sort.asc(usize));
    for (log.items, 0..) |index, i| try std.testing.expectEqual(i, index);
    try std.testing.expectEqual(100, log.items.len);
}

test "a loader that goes early leaks nothing" {
    const allocator = std.testing.allocator;
    var log: std.ArrayList(usize) = try .initCapacity(allocator, 100);
    defer log.deinit(allocator);
    {
        var loader: AssetLoader = .init(allocator, std.testing.io, .{ .max_running = 2 });
        defer loader.deinit();
        for (0..100) |i| try loader.submit([]u8, TestJob{ .log = &log, .index = i }, TestJob.work, TestJob.done);
    }
    try std.testing.expectEqual(100, log.items.len);
}
