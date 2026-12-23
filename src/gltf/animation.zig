//! Playing glTF animations: sampling channels into node transforms, and the joint matrices that move a skin.

const std = @import("std");
const math = @import("../math.zig");
const nodes_file = @import("nodes.zig");

pub const Interpolation = enum { linear, step, cubic_spline };
pub const Path = enum { translation, rotation, scale };

/// One animated property of one node. Values are xyz, or a quaternion's xyzw. A cubic spline stores in-tangent,
/// value and out-tangent per key.
pub const Channel = struct {
    node: u32,
    path: Path,
    interpolation: Interpolation,
    /// As `canSearch` wants them.
    times: []f32,
    values: [][4]f32,
};

/// Channels that play together, such as a walk.
pub const Animation = struct {
    name: []const u8,
    channels: []Channel,
    /// The last key of any channel, in seconds.
    duration: f32,
};

/// Whether `sample` can find its way in the times of a file: finite, and none before the one it follows.
pub fn canSearch(times: []const f32) bool {
    var last = -std.math.inf(f32);
    for (times) |time| {
        if (!std.math.isFinite(time) or time < last) return false;
        last = time;
    }
    return true;
}

/// Sets every node `animation` drives to its value at `seconds`, held at the ends: wrap the time first to loop.
/// Linear rotations take the shorter arc; cubic splines use the file's tangents.
pub fn animate(nodes: []nodes_file.Node, animation: *const Animation, seconds: f32) void {
    for (animation.channels) |*channel| {
        if (channel.node >= nodes.len or channel.times.len == 0) continue;
        const node = &nodes[channel.node];
        const value = sample(channel, seconds);
        switch (channel.path) {
            .translation => node.translation = math.xyz(value),
            // A spline's value is not unit length between keys.
            .rotation => node.rotation = (math.Quat{ .v = value }).normalize(),
            .scale => node.scale = math.xyz(value),
        }
    }
}

/// Each joint's world matrix times its inverse bind matrix: a vertex in bind pose lands in world space. `world` comes
/// from `Model.worldMatrices`; `out` has one per joint.
pub fn jointMatrices(skin: *const nodes_file.Skin, world: []const math.Mat4, out: []math.Mat4) void {
    for (skin.joints, skin.inverse_bind, out) |joint, inverse_bind, *matrix| {
        matrix.* = if (joint < world.len) world[joint].mul(inverse_bind) else .identity;
    }
}

fn sample(channel: *const Channel, seconds: f32) math.Vec4 {
    const stride: usize = if (channel.interpolation == .cubic_spline) 3 else 1;
    const middle: usize = if (stride == 3) 1 else 0;
    const times = channel.times;
    if (seconds <= times[0]) return channel.values[middle];
    if (seconds >= times[times.len - 1]) return channel.values[(times.len - 1) * stride + middle];
    const b = std.sort.upperBound(f32, times, seconds, struct {
        fn order(a: f32, key: f32) std.math.Order {
            return std.math.order(a, key);
        }
    }.order);
    const a = b - 1;
    const span = times[b] - times[a];
    const t = if (span > 0) (seconds - times[a]) / span else 0;
    switch (channel.interpolation) {
        .step => return channel.values[a],
        .cubic_spline => {
            // glTF's cubic Hermite spline, tangents scaled by the span.
            const p0: math.Vec4 = channel.values[a * 3 + 1];
            const m0 = math.scale(@as(math.Vec4, channel.values[a * 3 + 2]), span);
            const p1: math.Vec4 = channel.values[b * 3 + 1];
            const m1 = math.scale(@as(math.Vec4, channel.values[b * 3]), span);
            const t2 = t * t;
            const t3 = t2 * t;
            return math.scale(p0, 2 * t3 - 3 * t2 + 1) + math.scale(m0, t3 - 2 * t2 + t) +
                math.scale(p1, -2 * t3 + 3 * t2) + math.scale(m1, t3 - t2);
        },
        .linear => {
            if (channel.path != .rotation) return math.lerp(@as(math.Vec4, channel.values[a]), channel.values[b], t);
            return math.Quat.slerp(.{ .v = channel.values[a] }, .{ .v = channel.values[b] }, t).v;
        },
    }
}
