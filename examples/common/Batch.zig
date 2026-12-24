//! Opaque objects in any order, drawn with as few draws as there are pairs of a mesh and a material.
//!
//! ```zig
//! batch.clear(); // each frame, unless the objects stay as they are
//! for (objects) |object| try batch.add(object.buffers, object.material, object.model);
//! try batch.place(gpu, &lit, camera.frustum());
//! // in a pass, after `lit.begin`:
//! try batch.draw(&pass, &lit);
//! ```

const Batch = @This();

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const pbr = @import("pbr.zig");
const Lit = @import("Lit.zig");

const Gpu = aura3d.host.Gpu;
const Mat4 = aura3d.math.Mat4;
const Buffers = aura3d.Mesh.Buffers;

allocator: std.mem.Allocator,
models: std.ArrayList(Mat4) = .empty,
/// For each model, the index of its group.
group_of: std.ArrayList(u32) = .empty,
/// In the order they were first added.
groups: std.array_hash_map.Auto(Key, Group) = .empty,

const Key = struct { mesh: zender.Handle(.bind_group), material: zender.Handle(.bind_group) };

/// Objects of one mesh and one material.
pub const Group = struct {
    buffers: Buffers,
    material: pbr.Material,
    /// How many were added.
    added: u32 = 0,
    /// Those that `place` found visible.
    instances: aura3d.Mesh.Instances = .{ .count = 0 },
};

pub fn init(allocator: std.mem.Allocator) Batch {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Batch) void {
    self.models.deinit(self.allocator);
    self.group_of.deinit(self.allocator);
    self.groups.deinit(self.allocator);
}

/// Forgets the objects, and keeps the memory for the next ones.
pub fn clear(self: *Batch) void {
    self.models.clearRetainingCapacity();
    self.group_of.clearRetainingCapacity();
    self.groups.clearRetainingCapacity();
}

pub fn add(self: *Batch, buffers: *const Buffers, material: *const pbr.Material, model: Mat4) !void {
    try self.models.ensureUnusedCapacity(self.allocator, 1);
    try self.group_of.ensureUnusedCapacity(self.allocator, 1);
    const entry = try self.groups.getOrPut(self.allocator, .{ .mesh = buffers.group, .material = material.group });
    if (!entry.found_existing) entry.value_ptr.* = .{ .buffers = buffers.*, .material = material.* };
    entry.value_ptr.added += 1;
    self.models.appendAssumeCapacity(model);
    self.group_of.appendAssumeCapacity(@intCast(entry.index));
}

/// Sends the matrices for this frame, those of a group next to each other. With `seen_by`, only of objects that may be
/// visible there: leave it out when a pass from elsewhere, such as a shadow map's, draws them too.
pub fn place(self: *Batch, gpu: *Gpu, lit: *Lit, seen_by: ?aura3d.math.Frustum) !void {
    const room = try lit.reserve(gpu, self.models.items.len);
    const groups = self.groups.values();
    var first = room.first;
    for (groups) |*group| {
        group.instances = .{ .first = first, .count = 0 };
        first += group.added;
    }

    const chunk = 64;
    var start: usize = 0;
    while (start < self.models.items.len) : (start += chunk) {
        const end = @min(start + chunk, self.models.items.len);
        const models = self.models.items[start..end];
        const group_of = self.group_of.items[start..end];
        var visible: [chunk]bool = @splat(true);
        if (seen_by) |frustum| {
            var boxes: [chunk]aura3d.math.Aabb = undefined;
            for (boxes[0..models.len], models, group_of) |*box, model, group| box.* = groups[group].buffers.bounds.box.transform(model);
            frustum.cull(boxes[0..models.len], visible[0..models.len]);
        }
        for (models, group_of, visible[0..models.len]) |model, index, is_visible| {
            if (!is_visible) continue;
            const instances = &groups[index].instances;
            room.models[instances.first - room.first + instances.count] = model;
            instances.count += 1;
        }
    }
}

/// After `place` and `lit.begin`.
pub fn draw(self: *const Batch, pass: *Gpu.RenderPass, lit: *const Lit) !void {
    for (self.groups.values()) |*group| {
        if (group.instances.count > 0) try lit.draw(pass, &group.buffers, &group.material, group.instances);
    }
}
