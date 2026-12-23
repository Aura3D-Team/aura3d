//! Wavefront OBJ: `v`, `vt`, `vn` and `f` lines, into a `Mesh`. Polygons become fans of triangles, corners that
//! repeat the same position, UV and normal become one vertex, and faces without normals get smooth ones. Vertex
//! colors (`v x y z r g b`) are kept. Materials (`mtllib`, `usemtl`), groups and lines are ignored.
//!
//! ```zig
//! var mesh = try aura3d.obj.parse(gpa, @embedFile("teapot.obj"));
//! defer mesh.deinit(gpa);
//! ```

const std = @import("std");
const Mesh = @import("Mesh.zig");

const log = std.log.scoped(.aura3d_obj);

pub const Error = error{
    /// A line that should hold numbers does not, or a face names a vertex that does not exist. The line is in the log.
    InvalidObj,
    /// No faces.
    EmptyObj,
} || std.mem.Allocator.Error;

/// One corner of a face: indices into the file's lists, 0-based, or `absent`.
const Corner = struct { position: u32, uv: u32, normal: u32 };
const absent = std.math.maxInt(u32);

/// Finds the vertex a corner already became. Most of the time of loading goes here, so the hash is two multiplications.
const Unique = std.HashMapUnmanaged(Corner, u32, struct {
    pub fn hash(_: @This(), corner: Corner) u64 {
        const low = @as(u64, corner.position) << 32 | corner.uv;
        const mixed = (low ^ corner.normal *% @as(u64, 0x9e3779b97f4a7c15)) *% 0xd6e8feb86659fd93;
        return mixed ^ (mixed >> 32);
    }

    pub fn eql(_: @This(), a: Corner, b: Corner) bool {
        return a.position == b.position and a.uv == b.uv and a.normal == b.normal;
    }
}, std.hash_map.default_max_load_percentage);

/// The caller calls `deinit` on the mesh, with the same allocator.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) Error!Mesh {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var positions: std.ArrayList([3]f32) = .empty;
    // Shorter than `positions` where the last ones have none.
    var colors: std.ArrayList([4]f32) = .empty;
    var uvs: std.ArrayList([2]f32) = .empty;
    var normals: std.ArrayList([3]f32) = .empty;
    // One per vertex of the mesh.
    var corners: std.ArrayList(Corner) = .empty;
    var unique: Unique = .empty;
    var indices: std.ArrayList(u32) = .empty;

    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_number += 1;
        var words: Words = .{ .line = line };
        const keyword = words.next() orelse continue;
        errdefer log.warn("line {d}: {s}", .{ line_number, line });

        if (std.mem.eql(u8, keyword, "v")) {
            const values = try floats(&words, 7);
            if (values.len < 3) return error.InvalidObj;
            if (values.len >= 6) {
                try colors.appendNTimes(arena, white, positions.items.len - colors.items.len);
                try colors.append(arena, .{ values.buffer[3], values.buffer[4], values.buffer[5], 1 });
            }
            try positions.append(arena, values.buffer[0..3].*);
        } else if (std.mem.eql(u8, keyword, "vt")) {
            const values = try floats(&words, 3);
            if (values.len < 2) return error.InvalidObj;
            // OBJ's V points up an image, ours down it.
            try uvs.append(arena, .{ values.buffer[0], 1 - values.buffer[1] });
        } else if (std.mem.eql(u8, keyword, "vn")) {
            const values = try floats(&words, 3);
            if (values.len < 3) return error.InvalidObj;
            try normals.append(arena, values.buffer[0..3].*);
        } else if (std.mem.eql(u8, keyword, "f")) {
            var first: ?u32 = null;
            var previous: ?u32 = null;
            while (words.next()) |word| {
                const corner = try parseCorner(word, positions.items.len, uvs.items.len, normals.items.len);
                const entry = try unique.getOrPut(arena, corner);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.math.cast(u32, corners.items.len) orelse return error.InvalidObj;
                    try corners.append(arena, corner);
                }
                const index = entry.value_ptr.*;
                // A fan: (first, previous, this) for every corner after the second.
                if (first != null and previous != null) try indices.appendSlice(arena, &.{ first.?, previous.?, index });
                if (first == null) first = index else previous = index;
            }
        }
    }
    if (indices.items.len == 0) return error.EmptyObj;

    const count = corners.items.len;
    const out_positions = try allocator.alloc([3]f32, count);
    errdefer allocator.free(out_positions);
    const out_normals = try allocator.alloc([3]f32, count);
    errdefer allocator.free(out_normals);
    const out_uvs = try allocator.alloc([2]f32, count);
    errdefer allocator.free(out_uvs);
    const out_colors = try allocator.alloc([4]f32, if (colors.items.len > 0) count else 0);
    errdefer allocator.free(out_colors);
    var has_normals = true;
    for (corners.items, out_positions, out_normals, out_uvs) |corner, *position, *normal, *uv| {
        position.* = positions.items[corner.position];
        uv.* = if (corner.uv != absent) uvs.items[corner.uv] else .{ 0, 0 };
        normal.* = if (corner.normal != absent) normals.items[corner.normal] else .{ 0, 0, 0 };
        if (corner.normal == absent) has_normals = false;
    }
    if (out_colors.len > 0) for (corners.items, out_colors) |corner, *color| {
        color.* = if (corner.position < colors.items.len) colors.items[corner.position] else white;
    };
    var mesh: Mesh = .fromOwned(out_positions, out_normals, out_uvs, out_colors, try allocator.dupe(u32, indices.items));
    if (!has_normals) mesh.generateNormals();
    return mesh;
}

const white: [4]f32 = .{ 1, 1, 1, 1 };

/// What spaces separate on a line, up to a comment.
const Words = struct {
    line: []const u8,
    at: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.at < self.line.len and isSpace(self.line[self.at])) self.at += 1;
        const start = self.at;
        while (self.at < self.line.len and !isSpace(self.line[self.at])) : (self.at += 1) {
            if (self.line[self.at] == '#') self.line = self.line[0..self.at];
            if (self.at == self.line.len) break;
        }
        return if (self.at > start) self.line[start..self.at] else null;
    }

    fn isSpace(char: u8) bool {
        return char == ' ' or char == '\t' or char == '\r';
    }
};

/// The numbers of one line: at most 7, as `v x y z r g b w` has.
const Floats = struct {
    /// `len` of them are set.
    buffer: [7]f32 = undefined,
    len: usize = 0,
};

fn floats(words: *Words, max: usize) Error!Floats {
    var values: Floats = .{};
    while (words.next()) |word| {
        if (values.len == max) break;
        values.buffer[values.len] = std.fmt.parseFloat(f32, word) catch return error.InvalidObj;
        values.len += 1;
    }
    return values;
}

/// `p`, `p/t`, `p//n` or `p/t/n`, 1-based, or negative to count back from the latest.
fn parseCorner(word: []const u8, position_count: usize, uv_count: usize, normal_count: usize) Error!Corner {
    var parts = std.mem.splitScalar(u8, word, '/');
    const position = try resolveIndex(parts.next().?, position_count);
    if (position == absent) return error.InvalidObj;
    const uv = if (parts.next()) |part| try resolveIndex(part, uv_count) else absent;
    const normal = if (parts.next()) |part| try resolveIndex(part, normal_count) else absent;
    return .{ .position = position, .uv = uv, .normal = normal };
}

/// `absent` for no text.
fn resolveIndex(text: []const u8, count: usize) Error!u32 {
    if (text.len == 0) return absent;
    const value = std.fmt.parseInt(i64, text, 10) catch return error.InvalidObj;
    // A list in memory has fewer items than an `i64` counts.
    const resolved: i64 = if (value < 0) @as(i64, @intCast(count)) + value else value - 1;
    if (resolved >= count) return error.InvalidObj;
    return std.math.cast(u32, resolved) orelse error.InvalidObj;
}

test "a quad with shared corners becomes two triangles over four vertices" {
    var mesh = try parse(std.testing.allocator,
        \\# a square
        \\v 0 0 0
        \\v 1 0 0
        \\v 1 1 0
        \\v 0 1 0
        \\vt 0 0
        \\f 1/1 2/1 3/1 4/1
        \\f -4/1 -2/1 -1/1
    );
    defer mesh.deinit(std.testing.allocator);
    try std.testing.expectEqual(4, mesh.positions.len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 0, 2, 3, 0, 2, 3 }, mesh.indices);
    try std.testing.expectEqual(1, mesh.uvs[0][1]);
    try std.testing.expectApproxEqAbs(1, mesh.normals[0][2], 1e-6); // generated, facing +Z
    try std.testing.expectError(error.InvalidObj, parse(std.testing.allocator, "v 0 0 0\nf 1 2 3"));
}

test "comments, carriage returns and colors of some vertices" {
    var mesh = try parse(std.testing.allocator, "v 0 0 0# origin\r\nv 1 0 0 1 0 0\r\n  v\t0 1 0 # y\r\nf 1 2 3\r\n#f 1 2 9");
    defer mesh.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices([4]f32, &.{ white, .{ 1, 0, 0, 1 }, white }, mesh.colors);
    try std.testing.expectEqual(3, mesh.indices.len);
}
