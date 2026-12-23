//! Shows edited shaders while the example runs: looks twice a second whether a WGSL file, or one it includes, was saved,
//! translates it as the build does, and gives it to `Gpu.reloadShader`. A shader with a mistake is reported and the old
//! one stays.
//!
//! Only in debug builds: in others no shader knows its source, and this does nothing.

const ShaderWatcher = @This();

const std = @import("std");
const zender = @import("zender");
const Gpu = @import("gpu.zig").Gpu;

const log = std.log.scoped(.aura3d_shaders);
const Source = zender.Shader.Source;

allocator: std.mem.Allocator,
io: std.Io,
watched: std.AutoArrayHashMapUnmanaged(*const Source, Watched) = .empty,
last_look: std.Io.Timestamp = .zero,

const Watched = struct {
    /// Names in one allocation, one per line: the file itself and what it includes.
    files: []u8,
    /// The newest change of any of them.
    changed: i96,
};

/// Where translations go, below the folder the example runs in.
const folder = ".zig-cache/reload";

pub fn init(allocator: std.mem.Allocator, io: std.Io) ShaderWatcher {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *ShaderWatcher) void {
    for (self.watched.values()) |watched| self.allocator.free(watched.files);
    self.watched.deinit(self.allocator);
}

/// Between frames.
pub fn poll(self: *ShaderWatcher, gpu: *Gpu) !void {
    const records = gpu.reloader.records.items;
    if (records.len == 0) return;
    const now = std.Io.Clock.awake.now(self.io);
    if (self.last_look.durationTo(now).nanoseconds < std.time.ns_per_s / 2) return;
    self.last_look = now;

    for (records) |record| {
        const source = switch (record) {
            inline else => |known| known.what.shader.source.?,
        };
        const entry = try self.watched.getOrPut(self.allocator, source);
        if (!entry.found_existing) {
            // Without naga this only finds the includes.
            entry.value_ptr.* = .{ .files = &.{}, .changed = 0 };
            self.translate(source, null, entry.value_ptr) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // Paths count from where the build ran. Started elsewhere, the file is not there, and never changes.
                log.info("{s} is not watched: {t}", .{ source.file, err });
            };
            entry.value_ptr.changed = self.newest(entry.value_ptr.files);
            continue;
        }
        const changed = self.newest(entry.value_ptr.files);
        if (changed <= entry.value_ptr.changed) continue;
        // Also when it fails: once per save is enough.
        entry.value_ptr.changed = changed;
        self.reload(gpu, source, entry.value_ptr) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.err("{s} stays as it was: {t}", .{ source.file, err });
        };
    }
}

fn reload(self: *ShaderWatcher, gpu: *Gpu, source: *const Source, watched: *Watched) !void {
    try self.translate(source, source.tools.naga, watched);
    const cwd: std.Io.Dir = .cwd();
    const wgsl = try cwd.readFileAlloc(self.io, folder ++ "/shader.wgsl", self.allocator, .unlimited);
    defer self.allocator.free(wgsl);
    const spirv: []align(4) u8 = if (source.tools.naga == null)
        &.{}
    else
        try cwd.readFileAllocOptions(self.io, folder ++ "/shader.spv", self.allocator, .unlimited, .of(u32), null);
    defer self.allocator.free(spirv);
    const count = try gpu.reloadShader(source, .{ .wgsl = wgsl, .spirv = spirv, .source = source });
    log.info("{s}: {d} pipelines reloaded", .{ source.file, count });
}

/// Runs the tool of the build. It prints what is wrong with the shader itself.
fn translate(self: *ShaderWatcher, source: *const Source, naga: ?[]const u8, watched: *Watched) !void {
    const cwd: std.Io.Dir = .cwd();
    try cwd.createDirPath(self.io, folder);
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(self.allocator);
    try arguments.appendSlice(self.allocator, &.{ source.tools.wgsl, source.file, folder ++ "/shader.wgsl", folder ++ "/shader.d" });
    for (source.tools.include) |path| try arguments.appendSlice(self.allocator, &.{ "--include", path });
    if (naga) |path| try arguments.appendSlice(self.allocator, &.{ "--naga", path, folder ++ "/shader.spv" });
    var child = try std.process.spawn(self.io, .{ .argv = arguments.items });
    const term = try child.wait(self.io);
    if (term != .exited or term.exited != 0) return error.ShaderInvalid;

    // "target: file file", with spaces in names escaped.
    const rule = try cwd.readFileAlloc(self.io, folder ++ "/shader.d", self.allocator, .unlimited);
    defer self.allocator.free(rule);
    const start = (std.mem.find(u8, rule, ": ") orelse return error.ShaderInvalid) + 2;
    const files = try self.allocator.dupe(u8, rule[start..]);
    for (files, 0..) |*byte, i| if (byte.* == ' ' and files[i - 1] != '\\') {
        byte.* = '\n';
    };
    const len = std.mem.replacementSize(u8, files, "\\ ", " ");
    defer self.allocator.free(files);
    const names = try self.allocator.alloc(u8, len);
    _ = std.mem.replace(u8, files, "\\ ", " ", names);
    self.allocator.free(watched.files);
    watched.files = names;
}

fn newest(self: *const ShaderWatcher, files: []const u8) i96 {
    var latest: i96 = 0;
    var names = std.mem.tokenizeScalar(u8, files, '\n');
    while (names.next()) |name| {
        // An editor may be replacing it right now.
        const stat = std.Io.Dir.cwd().statFile(self.io, name, .{}) catch continue;
        latest = @max(latest, stat.mtime.nanoseconds);
    }
    return latest;
}
