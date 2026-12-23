//! Splitting a loop over the CPU's cores. The threads belong to the `std.Io` the app was given: this adds none.

const std = @import("std");

/// Calls `body(context, begin, end)` for ranges that together cover `0..count`, on several threads at once, and returns
/// when all are done. A body that writes only to its own range needs nothing else to be safe.
///
/// `min_batch` is the smallest range worth handing to a thread: below twice that, `body` runs here, in one call.
///
/// ```zig
/// aura3d.jobs.parallelFor(io, particles.len, 1024, particles, struct {
///     fn move(all: []Particle, begin: usize, end: usize) void {
///         for (all[begin..end]) |*particle| particle.step();
///     }
/// }.move);
/// ```
pub fn parallelFor(
    io: std.Io,
    count: usize,
    min_batch: usize,
    context: anytype,
    comptime body: fn (context: @TypeOf(context), begin: usize, end: usize) void,
) void {
    if (count == 0) return;
    const cores = std.Thread.getCpuCount() catch 1;
    const bands = @max(1, @min(cores, count / @max(min_batch, 1)));
    var group: std.Io.Group = .init;
    for (1..bands) |band| group.async(io, body, .{ context, band * count / bands, (band + 1) * count / bands });
    body(context, 0, count / bands);
    group.await(io) catch {
        // The bodies borrow from the caller, so even a canceled caller waits for them, and is told again later.
        group.cancel(io);
        io.recancel();
    };
}

test "every index is visited once" {
    const hits = try std.testing.allocator.alloc(u8, 10_001);
    defer std.testing.allocator.free(hits);
    for ([_]usize{ 1, 100, 100_000 }) |min_batch| {
        @memset(hits, 0);
        parallelFor(std.testing.io, hits.len, min_batch, hits, struct {
            fn body(all: []u8, begin: usize, end: usize) void {
                for (all[begin..end]) |*hit| hit.* += 1;
            }
        }.body);
        for (hits) |hit| try std.testing.expectEqual(1, hit);
    }
}
