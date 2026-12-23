//! Vectors, matrices, quaternions and the shapes culling needs.
//!
//! Conventions, the same as zender's:
//! - World and view space are right-handed with Y up. The camera looks down -Z, X points right.
//! - Matrices are column-major (`m.cols[c][r]`) and multiply column vectors: `projection.mul(view).mul(model)`, as in
//!   WGSL. They go to shaders as they are.
//! - Clip space: X right, Y up, depth from 0 to 1, reversed: near is 1 and far is 0, far more precise at a distance.
//!   Depth tests use `greater` and clear to 0 (zender's default `desc.Depth`).
//! - Counter-clockwise triangles face the viewer.
//! - Angles are radians; `radians` and `degrees` convert.

const vector = @import("math/vector.zig");

pub const Vec2 = vector.Vec2;
pub const Vec3 = vector.Vec3;
pub const Vec4 = vector.Vec4;
pub const Mat3 = @import("math/Mat3.zig");
pub const Mat4 = @import("math/Mat4.zig");
pub const Quat = @import("math/Quat.zig");
pub const Aabb = @import("math/Aabb.zig");
pub const Sphere = @import("math/Sphere.zig");
pub const Plane = @import("math/Plane.zig");
pub const Frustum = @import("math/Frustum.zig");

pub const dot = vector.dot;
pub const cross = vector.cross;
pub const length = vector.length;
pub const lengthSquared = vector.lengthSquared;
pub const distance = vector.distance;
pub const normalize = vector.normalize;
pub const lerp = vector.lerp;
pub const scale = vector.scale;
pub const xyz = vector.xyz;
pub const withW = vector.withW;
pub const approxEqual = vector.approxEqual;
pub const radians = vector.radians;
pub const degrees = vector.degrees;
