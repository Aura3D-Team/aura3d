//! A 3x3 matrix in column-major order: `cols[c][r]`. For rotations and for normals.

const Mat3 = @This();

const vector = @import("vector.zig");
const Vec3 = vector.Vec3;

cols: [3]Vec3,

/// Changes nothing.
pub const identity: Mat3 = .{ .cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } } };

/// From its columns: where X, Y and Z go.
pub fn fromCols(c0: Vec3, c1: Vec3, c2: Vec3) Mat3 {
    return .{ .cols = .{ c0, c1, c2 } };
}

/// `self * v`.
pub fn mulVec(self: Mat3, v: Vec3) Vec3 {
    return vector.scale(self.cols[0], v[0]) + vector.scale(self.cols[1], v[1]) + vector.scale(self.cols[2], v[2]);
}

/// `self * other`: `other` applies first.
pub fn mul(self: Mat3, other: Mat3) Mat3 {
    return .{ .cols = .{ self.mulVec(other.cols[0]), self.mulVec(other.cols[1]), self.mulVec(other.cols[2]) } };
}

/// Rows become columns. For a rotation, this is the inverse.
pub fn transpose(self: Mat3) Mat3 {
    const c = self.cols;
    return .{ .cols = .{
        .{ c[0][0], c[1][0], c[2][0] },
        .{ c[0][1], c[1][1], c[2][1] },
        .{ c[0][2], c[1][2], c[2][2] },
    } };
}

/// How volumes scale. Negative when it mirrors.
pub fn determinant(self: Mat3) f32 {
    return vector.dot(self.cols[0], vector.cross(self.cols[1], self.cols[2]));
}

/// The inverse, or the identity when there is none (a zero scale), instead of infinities.
pub fn inverse(self: Mat3) Mat3 {
    return self.inverseTranspose().transpose();
}

/// `transpose(inverse(self))`, from the cofactors: three cross products and a dot. Carries normals through a model
/// matrix without shearing them. The identity when there is no inverse.
pub fn inverseTranspose(self: Mat3) Mat3 {
    const c = self.cols;
    const cofactors: [3]Vec3 = .{ vector.cross(c[1], c[2]), vector.cross(c[2], c[0]), vector.cross(c[0], c[1]) };
    const det = vector.dot(c[0], cofactors[0]);
    if (@abs(det) < 1e-30) return identity;
    const inv = 1 / det;
    return .{ .cols = .{
        vector.scale(cofactors[0], inv),
        vector.scale(cofactors[1], inv),
        vector.scale(cofactors[2], inv),
    } };
}
