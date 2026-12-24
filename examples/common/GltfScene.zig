//! A glTF model on the GPU, animated and skinned, drawn with `Lit`. Parts the camera cannot see are not drawn. Every
//! material is drawn as an opaque, one-sided one: blending and `double_sided` are left out.

const GltfScene = @This();

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const pbr = @import("pbr.zig");
const Lit = @import("Lit.zig");
const Batch = @import("Batch.zig");

const gltf = aura3d.gltf;
const Gpu = aura3d.host.Gpu;
const Handle = zender.Handle;
const Mat4 = aura3d.math.Mat4;

allocator: std.mem.Allocator,
model: gltf.Model,
/// One per node, as of the last `update`.
world: []Mat4 = &.{},
/// One per glTF texture; null where its image could not be decoded.
textures: std.ArrayList(?Handle(.texture)) = .empty,
/// One per glTF material, and a last one for primitives without a material.
materials: std.ArrayList(pbr.Material) = .empty,
/// Mesh 0's primitives, then mesh 1's.
primitives: std.ArrayList(Primitive) = .empty,
/// Of the largest skin. Each skin takes as much of the upload ring, so bind groups have one size.
max_joints: usize = 0,
/// What has no skin. The parts stay the same, and `update` moves them.
batch: Batch,
/// The node of each model in `batch`.
batch_nodes: std.ArrayList(u32) = .empty,

const Primitive = struct {
    buffers: aura3d.Mesh.Buffers,
    material: usize,
    /// When a skin moves it.
    skin: ?Skin,

    const Skin = struct { joints: Handle(.buffer), weights: Handle(.buffer), group: ?Handle(.bind_group) = null };
};

/// From `Lit.createPipeline`, of each kind.
pub const Pipelines = struct { static: Handle(.graphics_pipeline), skinned: Handle(.graphics_pipeline) };

/// Takes `model`, also when this fails.
pub fn init(gpu: *Gpu, allocator: std.mem.Allocator, model: gltf.Model, lit: *const Lit) !GltfScene {
    var self: GltfScene = .{ .allocator = allocator, .model = model, .batch = .init(allocator) };
    errdefer self.deinit(gpu);
    self.world = try allocator.alloc(Mat4, model.nodes.len);
    model.worldMatrices(self.world);
    for (model.skins) |skin| self.max_joints = @max(self.max_joints, skin.joints.len);

    // A texture's format depends on what it is used for: colors are sRGB, the rest is data.
    const roles = try allocator.alloc(aura3d.Image.Role, model.textures.len);
    defer allocator.free(roles);
    @memset(roles, .data);
    for (model.materials) |material| {
        inline for (.{ .{ "base_color_texture", .color }, .{ "emissive_texture", .color }, .{ "normal_texture", .normal } }) |entry| {
            if (@field(material, entry[0])) |index| roles[index] = entry[1];
        }
    }
    try self.textures.ensureTotalCapacity(allocator, model.textures.len);
    for (model.textures, roles) |texture, role| {
        const image = if (texture.image) |i| model.images[i] else null;
        self.textures.appendAssumeCapacity(if (image) |pixels| try pixels.upload(gpu, .{ .role = role }) else null);
    }

    try self.materials.ensureTotalCapacity(allocator, model.materials.len + 1);
    for (model.materials) |material| self.materials.appendAssumeCapacity(try lit.materials.create(gpu, .{
        .base_color = material.base_color,
        .emissive = material.emissive,
        .roughness = material.roughness,
        .metallic = material.metallic,
        .normal_scale = material.normal_scale,
        .alpha_cutoff = if (material.alpha == .mask) material.alpha_cutoff else 0,
    }, .{
        .base_color = self.textureAt(material.base_color_texture),
        .metallic_roughness = self.textureAt(material.metallic_roughness_texture),
        .normal = self.textureAt(material.normal_texture),
        .emissive = self.textureAt(material.emissive_texture),
    }));
    self.materials.appendAssumeCapacity(try lit.materials.create(gpu, .{ .roughness = 0.6 }, .{}));

    for (model.meshes) |mesh| for (mesh.primitives) |primitive| {
        try self.primitives.ensureUnusedCapacity(allocator, 1);
        self.primitives.appendAssumeCapacity(.{
            .buffers = try primitive.mesh.upload(gpu, lit.mesh_layout),
            .material = primitive.material orelse model.materials.len,
            .skin = null,
        });
        if (primitive.joints.len == 0) continue;
        const joints = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(primitive.joints), .label = "joints" });
        errdefer gpu.destroy(joints) catch {};
        const weights = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(primitive.weights), .label = "weights" });
        self.primitives.items[self.primitives.items.len - 1].skin = .{ .joints = joints, .weights = weights };
    };
    for (model.order) |index| {
        // Skins move on their own: their joints take them out of the box of the bind pose.
        if (model.nodes[index].skin != null) continue;
        for (self.primitivesOf(model.nodes[index].mesh orelse continue)) |*primitive| {
            try self.batch_nodes.append(allocator, index);
            try self.batch.add(&primitive.buffers, &self.materials.items[primitive.material], self.world[index]);
        }
    }
    return self;
}

pub fn deinit(self: *GltfScene, gpu: *Gpu) void {
    for (self.primitives.items) |*primitive| {
        primitive.buffers.deinit(gpu);
        if (primitive.skin) |skin| {
            if (skin.group) |group| gpu.destroy(group) catch {};
            gpu.destroy(skin.joints) catch {};
            gpu.destroy(skin.weights) catch {};
        }
    }
    for (self.materials.items) |*material| material.deinit(gpu);
    for (self.textures.items) |maybe| if (maybe) |texture| gpu.destroy(texture) catch {};
    self.primitives.deinit(self.allocator);
    self.materials.deinit(self.allocator);
    self.textures.deinit(self.allocator);
    self.batch.deinit();
    self.batch_nodes.deinit(self.allocator);
    self.allocator.free(self.world);
    self.model.deinit();
}

/// Plays the first animation, over and over, and places the nodes.
pub fn update(self: *GltfScene, seconds: f64) void {
    if (self.model.animations.len > 0) {
        const animation = &self.model.animations[0];
        gltf.animation.animate(self.model.nodes, animation, @floatCast(@mod(seconds, @max(animation.duration, 1e-3))));
    }
    self.model.worldMatrices(self.world);
    for (self.batch.models.items, self.batch_nodes.items) |*model, index| model.* = self.world[index];
}

/// What of the model the camera can see, into an open pass.
pub fn draw(self: *GltfScene, gpu: *Gpu, pass: *Gpu.RenderPass, lit: *Lit, pipelines: Pipelines, camera: *const aura3d.Camera, lighting: *const pbr.Lighting) !void {
    try self.batch.place(gpu, lit, camera.frustum());
    try pass.setPipeline(pipelines.static);
    try lit.begin(gpu, pass, camera, lighting, &.{}, &.{});
    try self.batch.draw(pass, lit);
    if (self.max_joints == 0) return;

    try pass.setPipeline(pipelines.skinned);
    try lit.begin(gpu, pass, camera, lighting, &.{}, &.{});
    for (self.model.order) |index| {
        const node = &self.model.nodes[index];
        const skin = &self.model.skins[node.skin orelse continue];
        const primitives = self.primitivesOf(node.mesh orelse continue);
        const matrices = try gpu.alloc(Mat4, self.max_joints);
        gltf.animation.jointMatrices(skin, self.world, matrices.items[0..skin.joints.len]);
        for (primitives) |*primitive| {
            // glTF wants joints on every part of a skinned mesh: one without cannot be placed.
            const parts = if (primitive.skin) |*parts| parts else continue;
            if (parts.group == null) parts.group = try gpu.createBindGroup(.{ .layout = lit.skin_layout, .entries = &.{
                .{ .buffer = .{ .buffer = matrices.buffer, .size = self.max_joints * @sizeOf(Mat4) } },
                .{ .buffer = .{ .buffer = parts.joints } },
                .{ .buffer = .{ .buffer = parts.weights } },
            }, .label = "skin" });
            try pass.setBindGroup(3, parts.group.?, &.{matrices.offset});
            try lit.draw(pass, &primitive.buffers, &self.materials.items[primitive.material], .{});
        }
    }
}

fn primitivesOf(self: *GltfScene, mesh: u32) []Primitive {
    var first: usize = 0;
    for (self.model.meshes[0..mesh]) |before| first += before.primitives.len;
    return self.primitives.items[first..][0..self.model.meshes[mesh].primitives.len];
}

fn textureAt(self: *const GltfScene, index: ?u32) ?Handle(.texture) {
    return self.textures.items[index orelse return null];
}
