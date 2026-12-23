//! Damages files at random and loads them: nothing may crash, leak or take long. Files reach users broken, or are made
//! to break an app.
//!
//!     zig build fuzz -Doptimize=ReleaseSafe -- 30 model.glb scene.obj crate.png blip.wav music.ogg
//!
//! The first number is how many seconds to try. Each run repeats the same changes. What crashes is left in `fuzz-crash`,
//! to try again with 0 seconds.

const std = @import("std");
const aura3d = @import("aura3d");
const zound = @import("zound");

const Mat4 = aura3d.math.Mat4;

/// Damaged files are what this is about: their warnings are not news.
pub const std_options: std.Options = .{ .log_level = .err };

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, at: ?usize) noreturn {
        std.Io.Dir.cwd().writeFile(crash_io, .{ .sub_path = "fuzz-crash", .data = input }) catch {}; // the message is what counts
        std.debug.defaultPanic(message, at);
    }
}.call);

/// What is being loaded, for `panic`.
var input: []const u8 = "";
var crash_io: std.Io = undefined;

const slow_ns = std.time.ns_per_s;

pub fn main(init: std.process.Init) !void {
    crash_io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) {
        std.log.err("fuzz <seconds> <files>...", .{});
        return error.InvalidArgument;
    }
    const seconds = try std.fmt.parseInt(u32, args[1], 10);
    const files = try arena.alloc([]const u8, args.len - 2);
    for (files, args[2..]) |*file, path| {
        file.* = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
        // As it is first: then it is known to work.
        try load(init.io, file.*);
    }

    var random: std.Random.DefaultPrng = .init(0);
    var checked: std.heap.DebugAllocator(.{}) = .init;
    const start = std.Io.Clock.awake.now(init.io);
    var count: usize = 0;
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() < seconds) : (count += 1) {
        const bytes = try damage(checked.allocator(), random.random(), files[random.random().uintLessThan(usize, files.len)]);
        defer checked.allocator().free(bytes);
        const before = std.Io.Clock.awake.now(init.io);
        load(init.io, bytes) catch {}; // refusing it is right
        const took = before.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds;
        if (took > slow_ns) std.log.err("input {d}, of {d} bytes, took {d} ms", .{ count, bytes.len, @divTrunc(took, std.time.ns_per_ms) });
    }
    if (checked.deinit() == .leak) return error.Leaked;
    std.debug.print("{d} damaged files, none crashed\n", .{count});
}

/// Loads a file the way its first bytes ask for, and uses what comes out.
fn load(io: std.Io, bytes: []const u8) !void {
    input = bytes;
    defer input = "";
    var checked: std.heap.DebugAllocator(.{}) = .init;
    defer if (checked.deinit() == .leak) @panic("leaked");
    const gpa = checked.allocator();
    if (std.mem.startsWith(u8, bytes, "glTF") or std.mem.startsWith(u8, bytes, "{")) {
        var model = try aura3d.gltf.parse(gpa, io, bytes, .none);
        defer model.deinit();
        const world = try gpa.alloc(Mat4, model.nodes.len);
        defer gpa.free(world);
        for (model.animations) |*animation| for ([_]f32{ -1, 0, animation.duration / 3, animation.duration }) |time|
            aura3d.gltf.animation.animate(model.nodes, animation, time);
        model.worldMatrices(world);
        std.mem.doNotOptimizeAway(model.computeBounds(world));
        for (model.skins) |*skin| {
            const joints = try gpa.alloc(Mat4, skin.joints.len);
            defer gpa.free(joints);
            aura3d.gltf.animation.jointMatrices(skin, world, joints);
        }
    } else if (std.mem.startsWith(u8, bytes, "RIFF") or std.mem.startsWith(u8, bytes, "OggS")) {
        var clip: zound.Clip = try .decode(gpa, bytes);
        defer clip.deinit(gpa);
        var resampled = try clip.resample(gpa, 48000);
        resampled.deinit(gpa);
    } else if (aura3d.Image.decode(gpa, bytes)) |decoded| {
        var image = decoded;
        image.deinit(gpa);
    } else |_| {
        // Not an image, or no longer one.
        var mesh = try aura3d.obj.parse(gpa, bytes);
        mesh.deinit(gpa);
    }
}

/// Numbers that loaders trip over.
const texts = [_][]const u8{ "-1", "0", "4294967295", "4294967296", "1e30", "1e400", "null", "[]", "99999999999999999999" };
const words = [_]u32{ 0, 1, 0xffffffff, 0x7fffffff, 0x80000000, 0x7fc00000, 0x7f800000 };

/// `file` with up to eight changes.
fn damage(allocator: std.mem.Allocator, random: std.Random, file: []const u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, file);
    // The text of a .glb is where its structure is, so most changes go there, and its length is kept right.
    const text_start = 20;
    var text_end: usize = if (file.len > text_start and std.mem.startsWith(u8, file, "glTF"))
        text_start + std.mem.readInt(u32, file[12..16], .little)
    else
        0;
    for (0..random.intRangeAtMost(usize, 1, 8)) |_| {
        const in_text = text_end > 0 and random.uintLessThan(u8, 8) != 0;
        const first: usize = if (in_text) text_start else 0;
        const end = if (in_text) @min(text_end, bytes.items.len) else bytes.items.len;
        if (end < first + 8) break;
        const at = random.intRangeLessThan(usize, first, end - 4);
        const length = bytes.items.len;
        switch (random.uintLessThan(u8, 8)) {
            0 => bytes.items[at] = random.int(u8),
            1 => std.mem.writeInt(u32, bytes.items[at..][0..4], words[random.uintLessThan(usize, words.len)], .little),
            2 => bytes.replaceRangeAssumeCapacity(at, @min(random.uintLessThan(usize, 64), end - at), ""),
            3 => if (!in_text) bytes.shrinkRetainingCapacity(at),
            else => {
                // Another number in the place of one.
                const digit = std.mem.findAnyPos(u8, bytes.items[0..end], at, "0123456789") orelse continue;
                const rest = std.mem.findNonePos(u8, bytes.items[0..end], digit, "0123456789") orelse end;
                try bytes.replaceRange(allocator, digit, rest - digit, texts[random.uintLessThan(usize, texts.len)]);
            },
        }
        // Cutting off the end takes more than the text had.
        if (at < text_end) text_end = @min(bytes.items.len, (text_end + bytes.items.len) -| length);
    }
    if (text_end > text_start and bytes.items.len > text_start)
        std.mem.writeInt(u32, bytes.items[12..16], @intCast(text_end - text_start), .little);
    return bytes.toOwnedSlice(allocator);
}
