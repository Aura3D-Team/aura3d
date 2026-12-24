//! A rotation as a unit quaternion, `x, y, z` the vector part and `w` the scalar, as glTF stores them.

const Quat = @This();

const std = @import("std");
const vector = @import("vector.zig");
const Mat3 = @import("Mat3.zig");
const Vec3 = vector.Vec3;
const Vec4 = vector.Vec4;

/// `{ x, y, z, w }`.
v: Vec4,

/// Turns nothing.
pub const identity: Quat = .{ .v = .{ 0, 0, 0, 1 } };

pub fn init(x: f32, y: f32, z: f32, w: f32) Quat {
    return .{ .v = .{ x, y, z, w } };
}

/// `angle` radians around `axis`, which need not be normalized: counter-clockwise when the axis points at the viewer.
pub fn fromAxisAngle(axis: Vec3, angle: f32) Quat {
    const half = angle / 2;
    return .{ .v = vector.withW(vector.scale(vector.normalize(axis), @sin(half)), @cos(half)) };
}

/// Yaw around Y, then pitch around X, then roll around Z, in radians: the order of a camera's free look.
pub fn fromYawPitchRoll(yaw: f32, pitch: f32, roll: f32) Quat {
    return fromAxisAngle(.{ 0, 1, 0 }, yaw).mul(fromAxisAngle(.{ 1, 0, 0 }, pitch)).mul(fromAxisAngle(.{ 0, 0, 1 }, roll));
}

/// The rotation of an orthonormal matrix. Shepperd's method: it divides by the largest of four candidates, so it
/// stays precise for every rotation.
pub fn fromMat3(m: Mat3) Quat {
    const c = m.cols;
    const trace = c[0][0] + c[1][1] + c[2][2];
    if (trace > 0) {
        const s = @sqrt(trace + 1) * 2;
        return init((c[1][2] - c[2][1]) / s, (c[2][0] - c[0][2]) / s, (c[0][1] - c[1][0]) / s, s / 4);
    } else if (c[0][0] > c[1][1] and c[0][0] > c[2][2]) {
        const s = @sqrt(1 + c[0][0] - c[1][1] - c[2][2]) * 2;
        return init(s / 4, (c[1][0] + c[0][1]) / s, (c[2][0] + c[0][2]) / s, (c[1][2] - c[2][1]) / s);
    } else if (c[1][1] > c[2][2]) {
        const s = @sqrt(1 + c[1][1] - c[0][0] - c[2][2]) * 2;
        return init((c[1][0] + c[0][1]) / s, s / 4, (c[2][1] + c[1][2]) / s, (c[2][0] - c[0][2]) / s);
    } else {
        const s = @sqrt(1 + c[2][2] - c[0][0] - c[1][1]) * 2;
        return init((c[2][0] + c[0][2]) / s, (c[2][1] + c[1][2]) / s, s / 4, (c[0][1] - c[1][0]) / s);
    }
}

/// `self * other`: `other` rotates first.
pub fn mul(self: Quat, other: Quat) Quat {
    const a = self.v;
    const b = other.v;
    return init(
        a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
        a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
        a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
    );
}

/// The opposite rotation, for a unit quaternion.
pub fn conjugate(self: Quat) Quat {
    return init(-self.v[0], -self.v[1], -self.v[2], self.v[3]);
}

/// The cosine of half the angle between two rotations. Near 1 or -1, they are the same.
pub fn dot(self: Quat, other: Quat) f32 {
    return vector.dot(self.v, other.v);
}

/// Back to length 1, which many multiplications slowly lose.
pub fn normalize(self: Quat) Quat {
    return .{ .v = vector.normalize(self.v) };
}

/// `v` rotated.
pub fn rotate(self: Quat, v: Vec3) Vec3 {
    // v + 2w(q x v) + 2 q x (q x v), with q the vector part: two cross products instead of a matrix.
    const q = vector.xyz(self.v);
    const t = vector.scale(vector.cross(q, v), 2);
    return v + vector.scale(t, self.v[3]) + vector.cross(q, t);
}

/// The same rotation as a matrix: cheaper for many vectors.
pub fn toMat3(self: Quat) Mat3 {
    const x, const y, const z, const w = self.v;
    return .fromCols(
        .{ 1 - 2 * (y * y + z * z), 2 * (x * y + w * z), 2 * (x * z - w * y) },
        .{ 2 * (x * y - w * z), 1 - 2 * (x * x + z * z), 2 * (y * z + w * x) },
        .{ 2 * (x * z + w * y), 2 * (y * z - w * x), 1 - 2 * (x * x + y * y) },
    );
}

/// Along the shorter arc from `a` (at `t == 0`) to `b` (at `t == 1`), at a nearly constant angular speed. `nlerp` with
/// `t` corrected by a fitted polynomial instead of sines, never more than 0.05 degrees off:
/// <https://zeux.io/2015/07/23/approximating-slerp/>
pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
    const d = @abs(a.dot(b));
    const from_middle = t - 0.5;
    const curve = 1.0904 + d * (-3.2452 + d * (3.55645 - d * 1.43519));
    const base = 0.848013 + d * (-1.06021 + d * 0.215638);
    return nlerp(a, b, t + t * from_middle * (t - 1) * (curve * from_middle * from_middle + base));
}

/// Linear blend, then normalized: cheaper than `slerp`, and close for small steps.
pub fn nlerp(a: Quat, b: Quat, t: f32) Quat {
    const end: Vec4 = if (a.dot(b) < 0) -b.v else b.v;
    return (Quat{ .v = vector.lerp(a.v, end, t) }).normalize();
}

test "rotations agree with their matrices" {
    const q: Quat = .fromAxisAngle(.{ 0, 0, 1 }, std.math.pi / 2.0);
    try std.testing.expect(vector.approxEqual(q.rotate(.{ 1, 0, 0 }), .{ 0, 1, 0 }, 1e-6));
    try std.testing.expect(vector.approxEqual(q.toMat3().mulVec(.{ 1, 0, 0 }), .{ 0, 1, 0 }, 1e-6));
    const back: Quat = .fromMat3(fromAxisAngle(.{ 1, -2, 0.5 }, 2.5).toMat3());
    try std.testing.expect(@abs(back.dot(fromAxisAngle(.{ 1, -2, 0.5 }, 2.5))) > 1 - 1e-5);
}

test "slerp halfway is half the angle" {
    const half = slerp(identity, fromAxisAngle(.{ 0, 1, 0 }, 2), 0.5);
    try std.testing.expect(@abs(half.dot(fromAxisAngle(.{ 0, 1, 0 }, 1))) > 1 - 1e-6);
}
