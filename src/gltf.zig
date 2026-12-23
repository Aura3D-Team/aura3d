//! glTF 2.0, `.gltf` and `.glb`: meshes, metallic-roughness materials, textures and their samplers, the node tree,
//! skins and animations. Morph targets are not read.
//!
//! ```zig
//! var model = try aura3d.gltf.parse(gpa, io, glb_bytes, .none);
//! defer model.deinit();
//! var world: [64]math.Mat4 = undefined;
//! model.worldMatrices(world[0..model.nodes.len]);
//! ```
//!
//! A `.gltf` that names other files gets them through `Loader`: the framework reads no files, so it works the same with
//! embedded assets, Android's packaged ones and a disk.

const std = @import("std");
const zender = @import("zender");
const math = @import("math.zig");
const Mesh = @import("Mesh.zig");
const Image = @import("Image.zig");
const jobs = @import("jobs.zig");
const nodes_file = @import("gltf/nodes.zig");
pub const animation = @import("gltf/animation.zig");

pub const Node = nodes_file.Node;
pub const Skin = nodes_file.Skin;

const log = std.log.scoped(.aura3d_gltf);
const Json = std.json.Value;

/// Accessors larger than this are refused, so a malformed count cannot exhaust memory.
const max_accessor_bytes = 1 << 30;

pub const Error = error{
    /// Not glTF 2.0, or data that contradicts itself. What is wrong is in the log.
    InvalidGltf,
    /// The file names another file and there is no `Loader` for it, or the loader failed.
    MissingResource,
} || std.mem.Allocator.Error;

/// Reads the files a `.gltf` names, such as `scene.bin`, relative to the `.gltf`. The bytes must live until `parse`
/// returns.
pub const Loader = union(enum) {
    /// Only self-contained files: `.glb`, or `.gltf` with data URIs.
    none,
    custom: struct {
        context: *anyopaque,
        read: *const fn (context: *anyopaque, uri: []const u8) anyerror![]const u8,
    },
};

/// Everything in the file, in one arena: free it all with `deinit`.
pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    /// Null where an image could not be decoded: its textures should sample white.
    images: []?Image,
    textures: []Texture,
    materials: []Material,
    meshes: []MeshGroup,
    nodes: []Node,
    /// The default scene's nodes, or all of them when there is no scene. Parents come before their children.
    order: []u32,
    skins: []Skin,
    animations: []animation.Animation,

    pub fn deinit(self: *Model) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The world matrices of the scene's nodes, from their current translation, rotation and scale. `out` has one per
    /// node: the identity for those outside the scene.
    pub fn worldMatrices(self: *const Model, out: []math.Mat4) void {
        std.debug.assert(out.len == self.nodes.len);
        @memset(out, .identity);
        for (self.order) |index| {
            const node = &self.nodes[index];
            const local = node.localMatrix();
            out[index] = if (node.parent) |parent| out[parent].mul(local) else local;
        }
    }

    /// The box around every mesh where its nodes place it. `world` comes from `worldMatrices`. Skins are not followed:
    /// their meshes count where their bind pose is.
    pub fn computeBounds(self: *const Model, world: []const math.Mat4) math.Aabb {
        var box: math.Aabb = .empty;
        for (self.order) |index| {
            const mesh = self.nodes[index].mesh orelse continue;
            for (self.meshes[mesh].primitives) |primitive| box = box.merge(primitive.mesh.bounds.box.transform(world[index]));
        }
        return box;
    }
};

/// An image and how to read it. A null `image` is of a format that is not read.
pub const Texture = struct {
    image: ?u32,
    sampler: zender.desc.Sampler,
};

/// glTF's metallic-roughness material. A factor multiplies its texture when both are there.
pub const Material = struct {
    name: []const u8 = "",
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    metallic: f32 = 1,
    roughness: f32 = 1,
    /// Already times `KHR_materials_emissive_strength`.
    emissive: [3]f32 = .{ 0, 0, 0 },
    base_color_texture: ?u32 = null,
    /// Roughness in green, metalness in blue.
    metallic_roughness_texture: ?u32 = null,
    normal_texture: ?u32 = null,
    normal_scale: f32 = 1,
    occlusion_texture: ?u32 = null,
    emissive_texture: ?u32 = null,
    alpha: Alpha = .@"opaque",
    alpha_cutoff: f32 = 0.5,
    double_sided: bool = false,

    pub const Alpha = enum { @"opaque", mask, blend };
};

/// What glTF calls a mesh: parts that move together, each with its own material.
pub const MeshGroup = struct {
    name: []const u8,
    primitives: []Primitive,
};

/// One part of a mesh. `material` is an index into `Model.materials`.
pub const Primitive = struct {
    /// Owned by the model's arena: do not `deinit` it.
    mesh: Mesh,
    material: ?u32,
    /// Per vertex, the four joints of the skin that move it and their weights. Empty when no skin moves it.
    joints: [][4]u16,
    weights: [][4]f32,
};

/// Reads `path` and the files it names, which are looked for next to it, and parses them. For apps with a file system:
/// elsewhere, give `parse` the bytes.
pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Model {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var files: Files = .{ .io = io, .arena = arena.allocator(), .base = std.fs.path.dirname(path) orelse "." };
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, files.arena, .unlimited);
    return parse(allocator, io, bytes, .{ .custom = .{ .context = &files, .read = Files.read } });
}

const Files = struct {
    io: std.Io,
    /// Freed once the model is parsed, which copies what it keeps.
    arena: std.mem.Allocator,
    base: []const u8,

    fn read(context: *anyopaque, uri: []const u8) anyerror![]const u8 {
        const self: *Files = @ptrCast(@alignCast(context));
        const path = try std.fs.path.join(self.arena, &.{ self.base, uri });
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .unlimited);
    }
};

/// Reads a `.glb` or a `.gltf` from `bytes`, its images on several cores. The model does not point into `bytes`.
pub fn parse(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8, loader: Loader) Error!Model {
    var model: Model = undefined;
    model.arena = .init(allocator);
    errdefer model.arena.deinit();
    const arena = model.arena.allocator();

    var json_text = bytes;
    var binary: ?[]const u8 = null;
    if (bytes.len >= 12 and std.mem.readInt(u32, bytes[0..4], .little) == 0x46546C67) {
        // Header (magic, version, length), then a JSON chunk and an optional BIN chunk.
        if (std.mem.readInt(u32, bytes[4..8], .little) != 2) return invalid("only glTF 2.0 is supported", .{});
        var at: usize = 12;
        var chunk: usize = 0;
        while (at + 8 <= bytes.len) : (chunk += 1) {
            const length = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const kind = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            if (at + 8 + length > bytes.len) return invalid("a chunk runs past the end of the file", .{});
            const data = bytes[at + 8 ..][0..length];
            if (chunk == 0 and kind == 0x4E4F534A) json_text = data;
            if (chunk == 1 and kind == 0x004E4942) binary = data;
            at += 8 + std.mem.alignForward(usize, length, 4);
        }
    }
    const root = std.json.parseFromSliceLeaky(Json, arena, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid("not JSON: {t}", .{err}),
    };
    if (root != .object) return invalid("the top is not an object", .{});
    var document: Document = .{ .root = root, .buffers = &.{}, .arena = arena };

    const buffers = array(root, "buffers");
    document.buffers = try arena.alloc([]const u8, buffers.len);
    for (buffers, document.buffers, 0..) |buffer, *out, i| {
        if (string(buffer, "uri")) |uri| {
            out.* = try resolveUri(arena, uri, loader);
        } else {
            // Only the first buffer may be the .glb's BIN chunk.
            if (i != 0) return invalid("buffer {d} has no uri", .{i});
            out.* = binary orelse return invalid("buffer 0 has no uri and the file no BIN chunk", .{});
        }
    }

    model.images = try readImages(&document, io, loader);

    const image_count = model.images.len;
    const samplers = array(root, "samplers");
    const textures = array(root, "textures");
    model.textures = try arena.alloc(Texture, textures.len);
    for (textures, model.textures) |texture, *out| {
        out.* = .{
            .image = try reference(texture, "source", image_count),
            .sampler = if (try reference(texture, "sampler", samplers.len)) |index| samplerOf(samplers[index]) else .{},
        };
    }

    const materials = array(root, "materials");
    model.materials = try arena.alloc(Material, materials.len);
    for (materials, model.materials) |material, *out| out.* = try readMaterial(material, textures.len);

    const meshes = array(root, "meshes");
    model.meshes = try arena.alloc(MeshGroup, meshes.len);
    for (meshes, model.meshes) |mesh, *out| {
        const primitives = array(mesh, "primitives");
        out.* = .{ .name = string(mesh, "name") orelse "", .primitives = try arena.alloc(Primitive, primitives.len) };
        for (primitives, out.primitives) |primitive, *read| read.* = try readPrimitive(&document, primitive, materials.len);
    }

    const nodes = array(root, "nodes");
    if (nodes.len > std.math.maxInt(u32)) return invalid("too many nodes", .{});
    const skins = array(root, "skins");
    model.nodes = try arena.alloc(Node, nodes.len);
    for (nodes, model.nodes) |node, *out| out.* = try readNode(arena, node, meshes.len, skins.len);
    for (model.nodes, 0..) |node, parent| {
        for (node.children) |child| {
            if (child >= model.nodes.len or child == parent or model.nodes[child].parent != null)
                return invalid("node {d} has an invalid or shared child {d}", .{ parent, child });
            model.nodes[child].parent = @intCast(parent); // counted above
        }
    }
    model.order = try readOrder(arena, root, model.nodes);

    model.skins = try arena.alloc(Skin, skins.len);
    for (skins, model.skins) |skin, *out| out.* = try readSkin(&document, skin, model.nodes.len);

    const animations = array(root, "animations");
    model.animations = try arena.alloc(animation.Animation, animations.len);
    for (animations, model.animations) |source, *out| out.* = try readAnimation(&document, source, model.nodes.len);

    return model;
}

const Document = struct {
    root: Json,
    buffers: [][]const u8,
    arena: std.mem.Allocator,
};

fn invalid(comptime fmt: []const u8, args: anytype) error{InvalidGltf} {
    log.warn(fmt, args);
    return error.InvalidGltf;
}

// JSON access: absent and mistyped values read as absent, and the checks below decide what that means.

fn field(value: Json, name: []const u8) ?Json {
    if (value != .object) return null;
    return value.object.get(name);
}

fn array(value: Json, name: []const u8) []Json {
    const found = field(value, name) orelse return &.{};
    return if (found == .array) found.array.items else &.{};
}

fn string(value: Json, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

fn number(value: Json, name: []const u8) ?f64 {
    const found = field(value, name) orelse return null;
    return switch (found) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// A count, size, offset or index. Absent when it is not a whole number that fits.
fn whole(value: Json, name: []const u8) ?u32 {
    return wholeOf(field(value, name) orelse return null);
}

fn wholeOf(value: Json) ?u32 {
    return switch (value) {
        .integer => |i| std.math.cast(u32, i),
        // The condition is the check.
        .float => |f| if (f >= 0 and f <= std.math.maxInt(u32) and f == @trunc(f)) @intFromFloat(f) else null,
        else => null,
    };
}

/// An index into a list of `len` things, which it must be in.
fn reference(value: Json, name: []const u8, len: usize) Error!?u32 {
    const index = whole(value, name) orelse return null;
    if (index >= len) return invalid("{s} {d} does not exist", .{ name, index });
    return index;
}

fn floats(comptime n: usize, value: Json, name: []const u8) ?[n]f32 {
    const items = array(value, name);
    if (items.len != n) return null;
    var out: [n]f32 = undefined;
    for (items, &out) |item, *f| f.* = switch (item) {
        .integer => |i| @floatFromInt(i),
        .float => |x| @floatCast(x),
        else => return null,
    };
    return out;
}

fn resolveUri(arena: std.mem.Allocator, uri: []const u8, loader: Loader) Error![]const u8 {
    if (std.mem.startsWith(u8, uri, "data:")) {
        const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return invalid("a data URI has no comma", .{});
        if (std.mem.indexOf(u8, uri[0..comma], ";base64") == null) return invalid("a data URI is not base64", .{});
        const encoded = uri[comma + 1 ..];
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(encoded) catch return invalid("a data URI is not valid base64", .{});
        const decoded = try arena.alloc(u8, size);
        decoder.decode(decoded, encoded) catch return invalid("a data URI is not valid base64", .{});
        return decoded;
    }
    const custom = switch (loader) {
        .none => {
            log.warn("{s} is another file, and there is no loader", .{uri});
            return error.MissingResource;
        },
        .custom => |custom| custom,
    };
    // Percent escapes, as `my%20texture.png`, become the bytes they stand for.
    const path = try arena.dupe(u8, uri);
    var length: usize = 0;
    var i: usize = 0;
    while (i < uri.len) : (i += 1) {
        if (uri[i] == '%' and i + 2 < uri.len) {
            if (std.fmt.parseInt(u8, uri[i + 1 .. i + 3], 16)) |byte| {
                path[length] = byte;
                length += 1;
                i += 2;
                continue;
            } else |_| {} // no escape: it stays as it is
        }
        path[length] = uri[i];
        length += 1;
    }
    const bytes = custom.read(custom.context, path[0..length]) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("cannot read {s}: {t}", .{ uri, err });
        return error.MissingResource;
    };
    return try arena.dupe(u8, bytes);
}

const Layout = struct { components: u32, size: u32 };

fn layoutOf(accessor: Json) ?Layout {
    const kind = string(accessor, "type") orelse return null;
    const components: u32 = if (std.mem.eql(u8, kind, "SCALAR")) 1 else if (std.mem.eql(u8, kind, "VEC2")) 2 else if (std.mem.eql(u8, kind, "VEC3")) 3 else if (std.mem.eql(u8, kind, "VEC4") or std.mem.eql(u8, kind, "MAT2")) 4 else if (std.mem.eql(u8, kind, "MAT3")) 9 else if (std.mem.eql(u8, kind, "MAT4")) 16 else return null;
    const size = componentSize(whole(accessor, "componentType") orelse return null) orelse return null;
    return .{ .components = components, .size = size };
}

fn componentSize(component_type: u32) ?u32 {
    return switch (component_type) {
        5120, 5121 => 1,
        5122, 5123 => 2,
        5125, 5126 => 4,
        else => null,
    };
}

fn readComponent(at: []const u8, component_type: u32, normalized: bool) f32 {
    return switch (component_type) {
        5120 => if (normalized) @max(@as(f32, @floatFromInt(@as(i8, @bitCast(at[0])))) / 127, -1) else @floatFromInt(@as(i8, @bitCast(at[0]))),
        5121 => if (normalized) @as(f32, @floatFromInt(at[0])) / 255 else @floatFromInt(at[0]),
        5122 => blk: {
            const v = std.mem.readInt(i16, at[0..2], .little);
            break :blk if (normalized) @max(@as(f32, @floatFromInt(v)) / 32767, -1) else @floatFromInt(v);
        },
        5123 => blk: {
            const v = std.mem.readInt(u16, at[0..2], .little);
            break :blk if (normalized) @as(f32, @floatFromInt(v)) / 65535 else @floatFromInt(v);
        },
        5125 => @floatFromInt(std.mem.readInt(u32, at[0..4], .little)),
        5126 => @bitCast(std.mem.readInt(u32, at[0..4], .little)),
        else => 0,
    };
}

fn readIndex(at: []const u8, component_type: u32) u32 {
    return switch (component_type) {
        5121 => at[0],
        5123 => std.mem.readInt(u16, at[0..2], .little),
        else => std.mem.readInt(u32, at[0..4], .little),
    };
}

/// The bytes of `count` elements of `element_size` in buffer view `view_index`, from `offset`, one slice each.
fn viewElements(document: *const Document, view_index: u32, offset: usize, element_size: usize, count: usize) Error!ViewIterator {
    const views = array(document.root, "bufferViews");
    if (view_index >= views.len) return invalid("buffer view {d} does not exist", .{view_index});
    const view = views[view_index];
    const buffer_index = try reference(view, "buffer", document.buffers.len) orelse return invalid("a buffer view has no buffer", .{});
    const buffer = document.buffers[buffer_index];
    const start: usize = whole(view, "byteOffset") orelse 0;
    const length: usize = whole(view, "byteLength") orelse 0;
    const stride: usize = whole(view, "byteStride") orelse element_size;
    if (start + length > buffer.len) return invalid("buffer view {d} runs past its buffer", .{view_index});
    const bytes = buffer[start..][0..length];
    if (count > 0 and (stride < element_size or offset + (count - 1) * stride + element_size > bytes.len))
        return invalid("an accessor runs past buffer view {d}", .{view_index});
    return .{ .bytes = bytes, .at = offset, .stride = stride, .size = element_size };
}

const ViewIterator = struct {
    bytes: []const u8,
    at: usize,
    stride: usize,
    size: usize,

    fn element(self: ViewIterator, i: usize) []const u8 {
        return self.bytes[self.at + i * self.stride ..][0..self.size];
    }
};

/// Accessor `index` as floats, `components` per element, sparse substitutions applied.
fn readAccessor(document: *const Document, index: u32) Error!struct { values: []f32, components: u32 } {
    const accessors = array(document.root, "accessors");
    if (index >= accessors.len) return invalid("accessor {d} does not exist", .{index});
    const accessor = accessors[index];
    const layout = layoutOf(accessor) orelse return invalid("accessor {d} has an unknown type", .{index});
    const component_type: u32 = whole(accessor, "componentType").?;
    const normalized = if (field(accessor, "normalized")) |n| n == .bool and n.bool else false;
    const count: usize = whole(accessor, "count") orelse 0;
    if (count == 0 or count * layout.components * @sizeOf(f32) > max_accessor_bytes)
        return invalid("accessor {d} is empty or too large", .{index});

    const values = try document.arena.alloc(f32, count * layout.components); // at most `max_accessor_bytes`
    @memset(values, 0); // an accessor without a view is all zeros, until sparse fills it
    if (whole(accessor, "bufferView")) |view| {
        const offset: usize = whole(accessor, "byteOffset") orelse 0;
        const elements = try viewElements(document, view, offset, layout.size * layout.components, count);
        for (0..count) |e| {
            const bytes = elements.element(e);
            for (0..layout.components) |c| values[e * layout.components + c] = readComponent(bytes[c * layout.size ..], component_type, normalized);
        }
    }
    if (field(accessor, "sparse")) |sparse| {
        const replaced: usize = whole(sparse, "count") orelse 0;
        const indices = field(sparse, "indices") orelse return invalid("sparse accessor {d} has no indices", .{index});
        const new_values = field(sparse, "values") orelse return invalid("sparse accessor {d} has no values", .{index});
        const index_type: u32 = whole(indices, "componentType") orelse 0;
        const index_size = componentSize(index_type) orelse return invalid("sparse accessor {d} has bad indices", .{index});
        const index_view = try viewElements(document, whole(indices, "bufferView") orelse return invalid("sparse indices have no view", .{}), whole(indices, "byteOffset") orelse 0, index_size, replaced);
        const value_view = try viewElements(document, whole(new_values, "bufferView") orelse return invalid("sparse values have no view", .{}), whole(new_values, "byteOffset") orelse 0, layout.size * layout.components, replaced);
        for (0..replaced) |r| {
            const target = readIndex(index_view.element(r), index_type);
            if (target >= count) return invalid("sparse accessor {d} replaces element {d} of {d}", .{ index, target, count });
            const bytes = value_view.element(r);
            for (0..layout.components) |c| values[target * layout.components + c] = readComponent(bytes[c * layout.size ..], component_type, normalized);
        }
    }
    return .{ .values = values, .components = layout.components };
}

fn readIndices(document: *const Document, index: u32) Error![]u32 {
    const accessors = array(document.root, "accessors");
    if (index >= accessors.len) return invalid("accessor {d} does not exist", .{index});
    const accessor = accessors[index];
    const component_type: u32 = whole(accessor, "componentType") orelse 0;
    if (component_type != 5121 and component_type != 5123 and component_type != 5125) return invalid("indices of type {d}", .{component_type});
    const count: usize = whole(accessor, "count") orelse 0;
    const view = whole(accessor, "bufferView") orelse return invalid("indices without a buffer view", .{});
    const elements = try viewElements(document, view, whole(accessor, "byteOffset") orelse 0, componentSize(component_type).?, count);
    const out = try document.arena.alloc(u32, count);
    for (out, 0..) |*i, e| i.* = readIndex(elements.element(e), component_type);
    return out;
}

/// Triangle lists from a list (4), strip (5) or fan (6). Points and lines are refused: a lit mesh cannot use them.
fn triangulate(arena: std.mem.Allocator, indices: []u32, mode: u32) Error![]u32 {
    switch (mode) {
        4 => return indices[0 .. indices.len / 3 * 3],
        5, 6 => {
            if (indices.len < 3) return &.{};
            // Flat shading numbers them again, with a `u32`.
            const count = std.math.cast(u32, (indices.len - 2) * 3) orelse return invalid("too many triangles", .{});
            var out = try arena.alloc(u32, count);
            for (2..indices.len) |i| {
                const triangle: [3]u32 = if (mode == 6)
                    .{ indices[0], indices[i - 1], indices[i] }
                else if (i % 2 == 0)
                    .{ indices[i - 2], indices[i - 1], indices[i] }
                else
                    .{ indices[i - 1], indices[i - 2], indices[i] };
                out[(i - 2) * 3 ..][0..3].* = triangle;
            }
            return out;
        },
        else => return invalid("primitives of mode {d} (points or lines) are not supported", .{mode}),
    }
}

fn readPrimitive(document: *const Document, source: Json, material_count: usize) Error!Primitive {
    const arena = document.arena;
    const attributes = field(source, "attributes") orelse return invalid("a primitive has no attributes", .{});
    const position_index = whole(attributes, "POSITION") orelse return invalid("a primitive has no POSITION", .{});
    const positions = try readAccessor(document, position_index);
    if (positions.components != 3) return invalid("POSITION is not a VEC3", .{});
    const vertex_count = positions.values.len / 3;

    const Attribute = struct { values: []f32 = &.{}, components: u32 = 0 };
    var streams: struct { normal: Attribute = .{}, uv: Attribute = .{}, color: Attribute = .{}, joints: Attribute = .{}, weights: Attribute = .{} } = .{};
    inline for (.{ .{ "normal", "NORMAL", 3 }, .{ "uv", "TEXCOORD_0", 2 }, .{ "color", "COLOR_0", 4 }, .{ "joints", "JOINTS_0", 4 }, .{ "weights", "WEIGHTS_0", 4 } }) |entry| {
        if (whole(attributes, entry[1])) |index| {
            const read = try readAccessor(document, index);
            const fits_color = std.mem.eql(u8, entry[0], "color") and read.components == 3;
            if (read.components != entry[2] and !fits_color) return invalid("{s} has {d} components", .{ entry[1], read.components });
            if (read.values.len != vertex_count * read.components) return invalid("{s} has a different vertex count", .{entry[1]});
            @field(streams, entry[0]) = .{ .values = read.values, .components = read.components };
        }
    }
    if ((streams.joints.values.len == 0) != (streams.weights.values.len == 0)) return invalid("JOINTS_0 without WEIGHTS_0, or the other way", .{});

    var indices: []u32 = if (whole(source, "indices")) |index| try readIndices(document, index) else blk: {
        const all = try arena.alloc(u32, vertex_count);
        for (all, 0..) |*i, v| i.* = @intCast(v); // `max_accessor_bytes` keeps it small
        break :blk all;
    };
    indices = try triangulate(arena, indices, whole(source, "mode") orelse 4);
    if (indices.len == 0) return invalid("a primitive has no triangles", .{});
    for (indices) |i| if (i >= vertex_count) return invalid("an index is past the last vertex", .{});

    // Without normals the spec asks for flat shading, so every triangle gets vertices of its own.
    const flat = streams.normal.values.len == 0;
    const out_count = if (flat) indices.len else vertex_count;
    const out_positions = try arena.alloc([3]f32, out_count);
    const out_normals = try arena.alloc([3]f32, out_count);
    const out_uvs = try arena.alloc([2]f32, out_count);
    const out_colors = try arena.alloc([4]f32, if (streams.color.values.len > 0) out_count else 0);
    const has_skin = streams.joints.values.len > 0;
    const out_joints = try arena.alloc([4]u16, if (has_skin) out_count else 0);
    const out_weights = try arena.alloc([4]f32, if (has_skin) out_count else 0);
    for (0..out_count) |v| {
        const s = if (flat) indices[v] else v;
        out_positions[v] = positions.values[s * 3 ..][0..3].*;
        out_normals[v] = if (flat) .{ 0, 0, 0 } else streams.normal.values[s * 3 ..][0..3].*;
        out_uvs[v] = if (streams.uv.values.len > 0) streams.uv.values[s * 2 ..][0..2].* else .{ 0, 0 };
        if (out_colors.len > 0) {
            const c = streams.color.components;
            out_colors[v] = .{ 1, 1, 1, 1 };
            for (0..c) |k| out_colors[v][k] = streams.color.values[s * c + k];
        }
        if (has_skin) {
            for (0..4) |k| out_joints[v][k] = std.math.lossyCast(u16, streams.joints.values[s * 4 + k]);
            out_weights[v] = streams.weights.values[s * 4 ..][0..4].*;
        }
    }
    if (flat) for (indices, 0..) |*i, v| {
        i.* = @intCast(v); // `triangulate` counted them
    };
    var mesh: Mesh = .fromOwned(out_positions, out_normals, out_uvs, out_colors, indices);
    if (flat) {
        var t: usize = 0;
        while (t + 2 < out_count) : (t += 3) {
            const p: [3]math.Vec3 = .{ out_positions[t], out_positions[t + 1], out_positions[t + 2] };
            const n = math.cross(p[1] - p[0], p[2] - p[0]);
            const normal: [3]f32 = if (math.length(n) > 0) math.normalize(n) else .{ 0, 1, 0 };
            @memset(out_normals[t..][0..3], normal);
        }
        mesh.bounds = mesh.computeBounds();
    }
    return .{ .mesh = mesh, .material = try reference(source, "material", material_count), .joints = out_joints, .weights = out_weights };
}

/// Decoding is most of what loading a model with textures takes, so each core gets some.
fn readImages(document: *const Document, io: std.Io, loader: Loader) Error![]?Image {
    const arena = document.arena;
    const sources = array(document.root, "images");
    const Job = struct { encoded: Error![]const u8, image: (Error || Image.Error)!Image, arena: std.mem.Allocator };
    const all = try arena.alloc(Job, sources.len);
    // One after the other: the loader is the app's, and need not take turns.
    for (all, sources) |*job, source| job.* = .{ .encoded = imageBytes(document, source, loader), .image = undefined, .arena = arena };
    jobs.parallelFor(io, all.len, 1, all, struct {
        fn decode(some: []Job, begin: usize, end: usize) void {
            for (some[begin..end]) |*job| job.image = if (job.encoded) |encoded| Image.decode(job.arena, encoded) else |err| err;
        }
    }.decode);

    const images = try arena.alloc(?Image, all.len);
    for (images, all, 0..) |*image, job, i| image.* = job.image catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => failed: {
            log.warn("image {d} cannot be decoded: its textures sample white", .{i});
            break :failed null;
        },
    };
    return images;
}

fn imageBytes(document: *const Document, source: Json, loader: Loader) Error![]const u8 {
    if (string(source, "uri")) |uri| return resolveUri(document.arena, uri, loader);
    const view = whole(source, "bufferView") orelse return invalid("an image has neither uri nor bufferView", .{});
    const views = array(document.root, "bufferViews");
    if (view >= views.len) return invalid("buffer view {d} does not exist", .{view});
    const length: usize = whole(views[view], "byteLength") orelse 0;
    return (try viewElements(document, view, 0, length, 1)).element(0);
}

fn samplerOf(sampler: Json) zender.desc.Sampler {
    // 9728 NEAREST, 9729 LINEAR; the mipmap variants name the texel filter first. zender has one filter and one
    // address mode for both axes: the magnification filter and S decide.
    const mag: u32 = whole(sampler, "magFilter") orelse 9729;
    const min: u32 = whole(sampler, "minFilter") orelse 9987;
    const wrap: u32 = whole(sampler, "wrapS") orelse 10497;
    return .{
        .filter = if (mag == 9728) .nearest else .linear,
        .mipmap = if (min == 9984 or min == 9985) .nearest else .linear,
        .address = switch (wrap) {
            33071 => .clamp_to_edge,
            33648 => .mirrored_repeat,
            else => .repeat,
        },
    };
}

fn textureOf(material: Json, name: []const u8, texture_count: usize) Error!?u32 {
    return reference(field(material, name) orelse return null, "index", texture_count);
}

fn readMaterial(source: Json, texture_count: usize) Error!Material {
    var out: Material = .{ .name = string(source, "name") orelse "" };
    const pbr = field(source, "pbrMetallicRoughness") orelse Json{ .null = {} };
    if (floats(4, pbr, "baseColorFactor")) |factor| out.base_color = factor;
    out.metallic = @floatCast(number(pbr, "metallicFactor") orelse 1);
    out.roughness = @floatCast(number(pbr, "roughnessFactor") orelse 1);
    out.base_color_texture = try textureOf(pbr, "baseColorTexture", texture_count);
    out.metallic_roughness_texture = try textureOf(pbr, "metallicRoughnessTexture", texture_count);
    out.normal_texture = try textureOf(source, "normalTexture", texture_count);
    if (field(source, "normalTexture")) |normal| out.normal_scale = @floatCast(number(normal, "scale") orelse 1);
    out.occlusion_texture = try textureOf(source, "occlusionTexture", texture_count);
    out.emissive_texture = try textureOf(source, "emissiveTexture", texture_count);
    if (floats(3, source, "emissiveFactor")) |factor| out.emissive = factor;
    if (field(source, "extensions")) |extensions| if (field(extensions, "KHR_materials_emissive_strength")) |strength| {
        const s: f32 = @floatCast(number(strength, "emissiveStrength") orelse 1);
        for (&out.emissive) |*e| e.* *= s;
    };
    if (string(source, "alphaMode")) |mode| {
        out.alpha = if (std.mem.eql(u8, mode, "OPAQUE")) .@"opaque" else if (std.mem.eql(u8, mode, "MASK"))
            .mask
        else if (std.mem.eql(u8, mode, "BLEND")) .blend else return invalid("alpha mode {s}", .{mode});
    }
    out.alpha_cutoff = @floatCast(number(source, "alphaCutoff") orelse 0.5);
    if (field(source, "doubleSided")) |double| out.double_sided = double == .bool and double.bool;
    return out;
}

fn readNode(arena: std.mem.Allocator, source: Json, mesh_count: usize, skin_count: usize) Error!Node {
    var node: Node = .{
        .name = string(source, "name") orelse "",
        .mesh = try reference(source, "mesh", mesh_count),
        .skin = try reference(source, "skin", skin_count),
    };
    const children = array(source, "children");
    const out = try arena.alloc(u32, children.len);
    for (children, out) |child, *index| index.* = wholeOf(child) orelse return invalid("a child that is not a node index", .{});
    node.children = out;
    if (floats(16, source, "matrix")) |matrix| {
        const parts = math.Mat4.fromArray(matrix).decompose();
        node.translation = parts.translation;
        node.rotation = parts.rotation;
        node.scale = parts.scale;
    }
    if (floats(3, source, "translation")) |t| node.translation = t;
    if (floats(4, source, "rotation")) |r| node.rotation = .init(r[0], r[1], r[2], r[3]);
    if (floats(3, source, "scale")) |s| node.scale = s;
    return node;
}

fn readOrder(arena: std.mem.Allocator, root: Json, nodes: []const Node) Error![]u32 {
    var order: std.ArrayList(u32) = try .initCapacity(arena, nodes.len);
    const scenes = array(root, "scenes");
    const scene = whole(root, "scene") orelse 0;
    if (scene < scenes.len) {
        var is_listed: std.DynamicBitSetUnmanaged = try .initEmpty(arena, nodes.len);
        for (array(scenes[scene], "nodes")) |item| {
            const index = wholeOf(item) orelse continue;
            // Only tops of trees: a node with a parent comes after it, and nodes in a circle have no top.
            if (index >= nodes.len or nodes[index].parent != null or is_listed.isSet(index)) continue;
            is_listed.set(index);
            order.appendAssumeCapacity(index);
        }
    } else for (nodes, 0..) |node, i| {
        if (node.parent == null) order.appendAssumeCapacity(@intCast(i)); // `parse` counted them
    }
    // Grows while it is read. A node has one parent, so it is added once.
    var next: usize = 0;
    while (next < order.items.len) : (next += 1) order.appendSliceAssumeCapacity(nodes[order.items[next]].children);
    return order.items;
}

fn readSkin(document: *const Document, source: Json, node_count: usize) Error!Skin {
    const joints = array(source, "joints");
    const out: Skin = .{ .joints = try document.arena.alloc(u32, joints.len), .inverse_bind = try document.arena.alloc(math.Mat4, joints.len) };
    if (joints.len == 0) return invalid("a skin has no joints", .{});
    for (joints, out.joints) |joint, *index| {
        index.* = wholeOf(joint) orelse std.math.maxInt(u32);
        if (index.* >= node_count) return invalid("a joint that is not a node", .{});
    }
    @memset(out.inverse_bind, .identity);
    if (whole(source, "inverseBindMatrices")) |index| {
        const read = try readAccessor(document, index);
        if (read.components != 16 or read.values.len != joints.len * 16) return invalid("inverse bind matrices do not match the joints", .{});
        for (out.inverse_bind, 0..) |*m, j| m.* = .fromArray(read.values[j * 16 ..][0..16].*);
    }
    return out;
}

fn readAnimation(document: *const Document, source: Json, node_count: usize) Error!animation.Animation {
    const arena = document.arena;
    const samplers = array(source, "samplers");
    var channels: std.ArrayList(animation.Channel) = .empty;
    var duration: f32 = 0;
    const name = string(source, "name") orelse "";
    for (array(source, "channels")) |channel| {
        const target = field(channel, "target") orelse return invalid("a channel has no target", .{});
        const path_name = string(target, "path") orelse return invalid("a channel has no path", .{});
        // Morph targets are not imported, so neither are their weights.
        if (std.mem.eql(u8, path_name, "weights")) continue;
        const path = std.meta.stringToEnum(animation.Path, path_name) orelse return invalid("animation path {s}", .{path_name});
        const sampler_index = whole(channel, "sampler") orelse return invalid("a channel has no sampler", .{});
        if (sampler_index >= samplers.len) return invalid("a channel names sampler {d}, which does not exist", .{sampler_index});
        const sampler = samplers[sampler_index];
        const interpolation_name = string(sampler, "interpolation") orelse "LINEAR";
        const interpolation: animation.Interpolation = if (std.mem.eql(u8, interpolation_name, "STEP")) .step else if (std.mem.eql(u8, interpolation_name, "CUBICSPLINE")) .cubic_spline else .linear;
        const times = try readAccessor(document, whole(sampler, "input") orelse return invalid("a sampler has no input", .{}));
        const values = try readAccessor(document, whole(sampler, "output") orelse return invalid("a sampler has no output", .{}));
        const node = whole(target, "node") orelse return invalid("a channel has no node", .{});
        const per_key: usize = if (interpolation == .cubic_spline) 3 else 1;
        const wanted: u32 = if (path == .rotation) 4 else 3;
        if (node >= node_count or times.components != 1 or values.components != wanted or
            values.values.len != times.values.len * per_key * wanted or !animation.canSearch(times.values))
            return invalid("animation '{s}' has a malformed channel", .{name});
        const keyed = try arena.alloc([4]f32, values.values.len / wanted);
        for (keyed, 0..) |*value, k| {
            value.* = .{ 0, 0, 0, 0 };
            for (0..wanted) |c| value[c] = values.values[k * wanted + c];
        }
        duration = @max(duration, times.values[times.values.len - 1]);
        try channels.append(arena, .{ .node = node, .path = path, .interpolation = interpolation, .times = times.values, .values = keyed });
    }
    return .{ .name = name, .channels = channels.items, .duration = duration };
}

test "a triangle with a data URI reads" {
    // One triangle: three VEC3 floats, then three u16 indices.
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    const indices = [_]u16{ 0, 1, 2, 0 };
    var raw: [@sizeOf(@TypeOf(positions)) + @sizeOf(@TypeOf(indices))]u8 = undefined;
    @memcpy(raw[0..36], std.mem.asBytes(&positions));
    @memcpy(raw[36..], std.mem.asBytes(&indices));
    var encoded: [std.base64.standard.Encoder.calcSize(raw.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, &raw);
    const text = try std.fmt.allocPrint(std.testing.allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d},"uri":"data:application/octet-stream;base64,{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":6}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}],
        \\"nodes":[{{"mesh":0,"translation":[1,2,3]}}],"scenes":[{{"nodes":[0]}}]}}
    , .{ raw.len, encoded });
    defer std.testing.allocator.free(text);
    var model = try parse(std.testing.allocator, std.testing.io, text, .none);
    defer model.deinit();
    const mesh = model.meshes[0].primitives[0].mesh;
    try std.testing.expectEqual(3, mesh.positions.len);
    try std.testing.expectApproxEqAbs(1, mesh.normals[0][2], 1e-6); // flat, facing +Z
    var world: [1]math.Mat4 = undefined;
    model.worldMatrices(&world);
    try std.testing.expect(math.approxEqual(world[0].transformPoint(.{ 0, 0, 0 }), .{ 1, 2, 3 }, 1e-6));
}

test "images decode, and a damaged one costs only itself" {
    // Two pixels, red and green, as a TGA.
    const tga = "AAACAAAAAAAAAAAAAgABABgAAAD/AP8A";
    var model = try parse(std.testing.allocator, std.testing.io, "{\"images\":[{\"uri\":\"data:;base64," ++ tga ++
        "\"},{\"uri\":\"data:;base64,AAAA\"},{\"uri\":\"elsewhere.png\"}],\"textures\":[{\"source\":0},{\"source\":2}]}", .none);
    defer model.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, model.images[0].?.pixels);
    try std.testing.expectEqual(null, model.images[1]);
    try std.testing.expectEqual(null, model.images[2]);
    try std.testing.expectEqual(2, model.textures[1].image);
}

test "a scene takes its nodes from the top, however wide or odd its trees" {
    const allocator = std.testing.allocator;
    // Node 0 moves by one and has 300 children, which move by one more. Node 301 is in no scene.
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("{\"scenes\":[{\"nodes\":[0,0]}],\"nodes\":[{\"translation\":[1,0,0],\"children\":[1");
    for (2..301) |i| try w.print(",{d}", .{i});
    try w.writeAll("]}");
    for (0..301) |_| try w.writeAll(",{\"translation\":[1,0,0]}");
    try w.writeAll("]}");
    var wide = try parse(allocator, std.testing.io, text.written(), .none);
    defer wide.deinit();
    try std.testing.expectEqual(301, wide.order.len);
    var world: [302]math.Mat4 = undefined;
    wide.worldMatrices(&world);
    for (world[1..301]) |matrix| try std.testing.expectEqual(2, matrix.cols[3][0]);
    try std.testing.expectEqual(0, world[301].cols[3][0]);

    // Two nodes that are each other's child.
    var circle = try parse(allocator, std.testing.io, "{\"scenes\":[{\"nodes\":[0]}],\"nodes\":[{\"children\":[1]},{\"children\":[0]}]}", .none);
    defer circle.deinit();
    try std.testing.expectEqual(0, circle.order.len);
}

test "numbers and names that lead nowhere are refused" {
    for ([_][]const u8{
        "{\"nodes\":[{\"mesh\":0}]}",
        "{\"nodes\":[{\"skin\":2}]}",
        "{\"textures\":[{\"source\":7}]}",
        "{\"materials\":[{\"normalTexture\":{\"index\":0}}]}",
        "{\"accessors\":[{\"type\":\"VEC3\",\"componentType\":5126,\"count\":-3}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}]}",
        "{\"accessors\":[{\"type\":\"VEC3\",\"componentType\":5126,\"count\":1e300}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}]}",
        // A key at NaN: in order, as far as `<` can tell.
        "{\"buffers\":[{\"uri\":\"data:;base64,AADAfw==\"}],\"bufferViews\":[{\"buffer\":0,\"byteLength\":4}]," ++
            "\"accessors\":[{\"bufferView\":0,\"type\":\"SCALAR\",\"componentType\":5126,\"count\":1},{\"type\":\"VEC3\",\"componentType\":5126,\"count\":1}]," ++
            "\"nodes\":[{}],\"animations\":[{\"samplers\":[{\"input\":0,\"output\":1}],\"channels\":[{\"sampler\":0,\"target\":{\"node\":0,\"path\":\"scale\"}}]}]}",
        "{\"buffers\":[{\"uri\":\"data:;base64,AAAA\"}],\"bufferViews\":[{\"buffer\":0,\"byteOffset\":9,\"byteLength\":4}]," ++
            "\"accessors\":[{\"bufferView\":0,\"type\":\"VEC3\",\"componentType\":5126,\"count\":1}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}]}",
    }) |wrong| try std.testing.expectError(error.InvalidGltf, parse(std.testing.allocator, std.testing.io, wrong, .none));
}
