//! What a glTF scene is made of, and what animations move. Used as `gltf.Node` and `gltf.Skin`.

const math = @import("../math.zig");

/// A node's transform is always translation, rotation and scale here: a `matrix` is decomposed, so animations can
/// drive every node.
pub const Node = struct {
    name: []const u8,
    parent: ?u32 = null,
    children: []u32 = &.{},
    mesh: ?u32 = null,
    skin: ?u32 = null,
    translation: math.Vec3 = .{ 0, 0, 0 },
    rotation: math.Quat = .identity,
    scale: math.Vec3 = .{ 1, 1, 1 },

    /// From the node's space to its parent's.
    pub fn localMatrix(self: Node) math.Mat4 {
        return .trs(self.translation, self.rotation, self.scale);
    }
};

/// What bends a mesh: the joints, and where each was when the mesh was bound to them.
pub const Skin = struct {
    /// Nodes.
    joints: []u32,
    /// One per joint; identity where the file has none.
    inverse_bind: []math.Mat4,
};
