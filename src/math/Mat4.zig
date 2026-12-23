//! A 4x4 matrix in column-major order, `cols[c][r]`, as shaders read it: `mvp.mulVec(p)` is `mvp * p` in WGSL.
//!
//! Projections follow zender's clip space: Y up, depth from 0 to 1, reversed (near is 1, far is 0), for a right-handed
//! view space that looks down -Z. See `math.zig`.

const Mat4 = @This();

const std = @import("std");
const vector = @import("vector.zig");
const Mat3 = @import("Mat3.zig");
const Quat = @import("Quat.zig");
const Vec3 = vector.Vec3;
const Vec4 = vector.Vec4;

cols: [4]Vec4,

/// Changes nothing.
pub const identity: Mat4 = .{ .cols = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } } };

/// From its columns: where X, Y and Z go, then the translation.
pub fn fromCols(c0: Vec4, c1: Vec4, c2: Vec4, c3: Vec4) Mat4 {
    return .{ .cols = .{ c0, c1, c2, c3 } };
}

/// From 16 numbers in column-major order, as glTF and most files store them.
pub fn fromArray(values: [16]f32) Mat4 {
    var self: Mat4 = undefined;
    for (&self.cols, 0..) |*col, c| col.* = values[c * 4 ..][0..4].*;
    return self;
}

/// In column-major order, for uniforms.
pub fn toArray(self: Mat4) [16]f32 {
    var values: [16]f32 = undefined;
    for (self.cols, 0..) |col, c| values[c * 4 ..][0..4].* = col;
    return values;
}

/// `self * v`, without dividing by w: see `transformPoint`.
pub fn mulVec(self: Mat4, v: Vec4) Vec4 {
    return vector.scale(self.cols[0], v[0]) + vector.scale(self.cols[1], v[1]) +
        vector.scale(self.cols[2], v[2]) + vector.scale(self.cols[3], v[3]);
}

/// `self * other`: `other` applies first. `projection.mul(view).mul(model)`.
pub fn mul(self: Mat4, other: Mat4) Mat4 {
    var result: Mat4 = undefined;
    for (&result.cols, other.cols) |*col, from| col.* = self.mulVec(from);
    return result;
}

/// A point: w = 1, divided by the resulting w. For projections too.
pub fn transformPoint(self: Mat4, p: Vec3) Vec3 {
    const h = self.mulVec(vector.withW(p, 1));
    return if (h[3] != 0 and h[3] != 1) vector.scale(vector.xyz(h), 1 / h[3]) else vector.xyz(h);
}

/// A direction: w = 0, so translation does not apply.
pub fn transformDirection(self: Mat4, d: Vec3) Vec3 {
    return vector.xyz(self.mulVec(vector.withW(d, 0)));
}

/// Rows become columns.
pub fn transpose(self: Mat4) Mat4 {
    var result: Mat4 = undefined;
    inline for (0..4) |c| inline for (0..4) |r| {
        result.cols[c][r] = self.cols[r][c];
    };
    return result;
}

/// The upper-left 3x3: rotation and scale.
pub fn toMat3(self: Mat4) Mat3 {
    return .fromCols(vector.xyz(self.cols[0]), vector.xyz(self.cols[1]), vector.xyz(self.cols[2]));
}

/// A rotation and scale, with no translation.
pub fn fromMat3(m: Mat3) Mat4 {
    return .fromCols(vector.withW(m.cols[0], 0), vector.withW(m.cols[1], 0), vector.withW(m.cols[2], 0), .{ 0, 0, 0, 1 });
}

/// The matrix that carries normals through this model matrix: `transpose(inverse(mat3(self)))`.
pub fn normalMatrix(self: Mat4) Mat3 {
    return self.toMat3().inverseTranspose();
}

/// How volumes scale. Negative when it mirrors, 0 when there is no inverse.
pub fn determinant(self: Mat4) f32 {
    const inv = cofactors(self.toArray());
    const m = self.toArray();
    return m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
}

/// The inverse, or the identity when there is none, instead of infinities. For a rigid transform `inverseRigid` is
/// cheaper.
pub fn inverse(self: Mat4) Mat4 {
    const m = self.toArray();
    var inv = cofactors(m);
    const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
    if (@abs(det) < 1e-30) return identity;
    for (&inv) |*value| value.* /= det;
    return fromArray(inv);
}

/// The inverse of a rotation and translation, with no scale, such as a camera's world matrix.
pub fn inverseRigid(self: Mat4) Mat4 {
    const turned = self.toMat3().transpose();
    var result = fromMat3(turned);
    result.cols[3] = vector.withW(-turned.mulVec(vector.xyz(self.cols[3])), 1);
    return result;
}

/// Moves by `t`.
pub fn translation(t: Vec3) Mat4 {
    var result = identity;
    result.cols[3] = vector.withW(t, 1);
    return result;
}

/// Scales each axis by its part of `s`.
pub fn scaling(s: Vec3) Mat4 {
    return .fromCols(.{ s[0], 0, 0, 0 }, .{ 0, s[1], 0, 0 }, .{ 0, 0, s[2], 0 }, .{ 0, 0, 0, 1 });
}

/// A rotation of `angle` radians around `axis`, counter-clockwise when the axis points at the viewer.
pub fn rotation(axis: Vec3, angle: f32) Mat4 {
    return fromQuat(.fromAxisAngle(axis, angle));
}

/// The same rotation as a matrix.
pub fn fromQuat(q: Quat) Mat4 {
    return fromMat3(q.toMat3());
}

/// Translation, then rotation, then scale, read right to left: `T * R * S`, as glTF nodes store them.
pub fn trs(t: Vec3, r: Quat, s: Vec3) Mat4 {
    const rotated = r.toMat3();
    return .fromCols(
        vector.withW(vector.scale(rotated.cols[0], s[0]), 0),
        vector.withW(vector.scale(rotated.cols[1], s[1]), 0),
        vector.withW(vector.scale(rotated.cols[2], s[2]), 0),
        vector.withW(t, 1),
    );
}

/// What `trs` takes.
pub const Decomposed = struct { translation: Vec3, rotation: Quat, scale: Vec3 };

/// The parts `trs` would build this matrix from. A shear does not survive; a mirror shows as a negative x scale.
pub fn decompose(self: Mat4) Decomposed {
    var scale: Vec3 = .{
        vector.length(vector.xyz(self.cols[0])),
        vector.length(vector.xyz(self.cols[1])),
        vector.length(vector.xyz(self.cols[2])),
    };
    if (self.toMat3().determinant() < 0) scale[0] = -scale[0];
    var rotated = self.toMat3();
    inline for (0..3) |c| {
        if (scale[c] != 0) rotated.cols[c] = vector.scale(rotated.cols[c], 1 / scale[c]);
    }
    return .{ .translation = vector.xyz(self.cols[3]), .rotation = .fromMat3(rotated), .scale = scale };
}

/// A perspective projection: `fov_y` in radians, `aspect` is width / height. Pass `std.math.inf(f32)` as `far` for
/// an infinite one, which reversed depth keeps precise.
pub fn perspective(fov_y: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1 / @tan(fov_y / 2);
    // Reversed: z = -near lands on depth 1, z = -far on 0.
    const z_scale: f32, const z_offset: f32 = if (std.math.isInf(far))
        .{ 0, near }
    else
        .{ near / (far - near), far * near / (far - near) };
    return .fromCols(.{ f / aspect, 0, 0, 0 }, .{ 0, f, 0, 0 }, .{ 0, 0, z_scale, -1 }, .{ 0, 0, z_offset, 0 });
}

/// An orthographic projection of the box from `left` to `right`, `bottom` to `top`, and `near` to `far` in front of
/// the camera. Reversed depth, like `perspective`.
pub fn orthographic(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) Mat4 {
    const width = right - left;
    const height = top - bottom;
    const depth = far - near;
    return .fromCols(
        .{ 2 / width, 0, 0, 0 },
        .{ 0, 2 / height, 0, 0 },
        .{ 0, 0, 1 / depth, 0 },
        .{ -(right + left) / width, -(top + bottom) / height, far / depth, 1 },
    );
}

/// The view matrix of an eye at `eye` looking at `target`. `up` must not be parallel to the view direction.
pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
    const f = vector.normalize(target - eye);
    const s = vector.normalize(vector.cross(f, up));
    const u = vector.cross(s, f);
    return .fromCols(
        .{ s[0], u[0], -f[0], 0 },
        .{ s[1], u[1], -f[1], 0 },
        .{ s[2], u[2], -f[2], 0 },
        .{ -vector.dot(s, eye), -vector.dot(u, eye), vector.dot(f, eye), 1 },
    );
}

/// Whether every number is within `tolerance` of the other's.
pub fn approxEqual(self: Mat4, other: Mat4, tolerance: f32) bool {
    for (self.cols, other.cols) |a, b| {
        if (!vector.approxEqual(a, b, tolerance)) return false;
    }
    return true;
}

/// The adjugate of `m`, column-major: the inverse times the determinant. From Mesa's `__gluInvertMatrixd`.
fn cofactors(m: [16]f32) [16]f32 {
    var inv: [16]f32 = undefined;
    inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
    inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
    inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
    inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
    inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
    inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
    inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
    inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
    inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
    inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
    inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
    inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
    inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
    inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
    inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
    inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
    return inv;
}

test "inverse undoes a transform" {
    const m = trs(.{ 1, -2, 3 }, .fromAxisAngle(.{ 0, 1, 1 }, 0.7), .{ 2, 0.5, 3 });
    try std.testing.expect(m.mul(m.inverse()).approxEqual(identity, 1e-5));
    const rigid = trs(.{ 4, 5, 6 }, .fromAxisAngle(.{ 1, 0, 0 }, 1.2), .{ 1, 1, 1 });
    try std.testing.expect(rigid.inverseRigid().approxEqual(rigid.inverse(), 1e-5));
}

test "reversed perspective puts near at 1 and far at 0" {
    const p = perspective(std.math.pi / 2.0, 1, 0.1, 100);
    try std.testing.expectApproxEqAbs(1, p.transformPoint(.{ 0, 0, -0.1 })[2], 1e-6);
    try std.testing.expectApproxEqAbs(0, p.transformPoint(.{ 0, 0, -100 })[2], 1e-6);
    // Y up: a point above the axis lands above the center.
    try std.testing.expect(p.transformPoint(.{ 0, 1, -5 })[1] > 0);
    const infinite = perspective(1, 1, 0.1, std.math.inf(f32));
    try std.testing.expectApproxEqAbs(1, infinite.transformPoint(.{ 0, 0, -0.1 })[2], 1e-6);
    const o = orthographic(-1, 1, -1, 1, 1, 11);
    try std.testing.expectApproxEqAbs(1, o.transformPoint(.{ 0, 0, -1 })[2], 1e-6);
    try std.testing.expectApproxEqAbs(0, o.transformPoint(.{ 0, 0, -11 })[2], 1e-6);
}

test "decompose gives back the parts" {
    const r: Quat = .fromAxisAngle(.{ 1, 2, 3 }, 0.9);
    const parts = trs(.{ 1, 2, 3 }, r, .{ 2, 3, 4 }).decompose();
    try std.testing.expect(vector.approxEqual(parts.scale, .{ 2, 3, 4 }, 1e-5));
    try std.testing.expect(vector.approxEqual(parts.translation, .{ 1, 2, 3 }, 1e-6));
    try std.testing.expect(@abs(parts.rotation.dot(r)) > 1 - 1e-5);
}

test "lookAt puts the target in front" {
    const view = lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    try std.testing.expect(vector.approxEqual(view.transformPoint(.{ 0, 0, 0 }), .{ 0, 0, -5 }, 1e-6));
}
