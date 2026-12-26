//! The modern tier: Vulkan 1.3 through zvkpu.
//!
//! Outside of passes and copies every texture is in one resting state that follows from what it was created for. Each
//! pass and copy moves its textures out of it and back, so nothing is tracked and any thread can record. What shaders
//! and copies do to buffers is covered by one coarse barrier where it is needed: see `Recorder`.
//!
//! lint: allow(undocumented_pub) zender's contract.zig says what each part of a backend does, and its gpu.zig what users see of it

const Vulkan = @This();

const std = @import("std");
const zvkpu = @import("zvkpu");
const vk = zvkpu.vk;
const zender = @import("zender");
const translate = @import("translate.zig");

const Capabilities = zender.Capabilities;
const desc = zender.desc;
const handles = zender.handle;
const surfaces = zender.surface;
const indirect = zender.command.indirect;
const ray_query = zender.modern.ray_query;
const bind_group = zender.bind_group;
const Shader = zender.Shader;
const TextureFormat = zender.TextureFormat;
const in_flight = zender.in_flight;

const log = std.log.scoped(.zender_vulkan);
const Resources = handles.Resources(Vulkan);
const ImageUse = zvkpu.sync.ImageUse;
const Scope = zvkpu.sync.Scope;

pub const capabilities: Capabilities = .{
    .texture_table = true,
    .indirect_count = true,
    .mesh_shaders = true,
    .ray_queries = true,
};

loader: zvkpu.Loader,
instance: zvkpu.Instance,
device: zvkpu.Device,
queue: zvkpu.Queue,
memory: zvkpu.memory.Heap,
/// The texture table, and every sampler.
descriptors: zvkpu.descriptor.Heap,
/// What bind groups are made from.
sets: zvkpu.descriptor.Pools,
/// Keep `cache.serialize` for the next start, as `Options.pipeline_cache`.
cache: zvkpu.pipeline.Cache,
surface: vk.SurfaceKHR,
/// Null without a window.
swapchain: ?zvkpu.Swapchain,
/// The image acquired and not yet presented.
frame: ?zvkpu.Swapchain.Frame,
slots: [in_flight]Slot,
slot: usize,
/// Null unless asked for.
profiler: ?zvkpu.Profiler,
/// Of an earlier frame.
timings: std.ArrayList(desc.Timing),
allocator: std.mem.Allocator,

/// The command memory of one frame: one recorder per encoder, so that each can be used on its own thread.
const Slot = struct { recorders: std.ArrayList(*Recorder), used: usize };

pub const Options = struct {
    validation: zvkpu.Instance.Validation = .default,
    /// Which GPU to take, over `desc.Device.low_power`: `.any`, or one by its position or name.
    adapter: ?zvkpu.Adapter.Preference = null,
    /// The optional features to enable. Null for all the GPU has.
    capabilities: ?zvkpu.Capabilities = null,
    /// Device extensions zvkpu does not know, and the feature structs they need.
    required_extensions: []const [*:0]const u8 = &.{},
    next: ?*anyopaque = null,
    memory: zvkpu.memory.Heap.Options = .{},
    descriptors: zvkpu.descriptor.Heap.Options = .{},
    /// What `cache.serialize` returned in an earlier run.
    pipeline_cache: ?[]const u8 = null,
};

pub fn init(self: *Vulkan, allocator: std.mem.Allocator, io: std.Io, options: desc.Device, native: Options) !void {
    self.start(allocator, io, options, native) catch |err| return switch (err) {
        error.VulkanLoaderNotFound, error.InvalidVulkanLoader => error.NoAdapter,
        error.IncompatibleDriver, error.Vulkan13Unsupported, error.NoSuitableAdapter => error.NoAdapter,
        else => |other| other,
    };
}

fn start(self: *Vulkan, allocator: std.mem.Allocator, io: std.Io, options: desc.Device, native: Options) !void {
    self.loader = try .init();
    errdefer self.loader.deinit();
    const extensions = if (options.window) |window| zvkpu.surface.requiredExtensions(translate.window(window.native)) else undefined;
    self.instance = try .init(allocator, &self.loader, .{
        .app_name = options.app_name,
        .engine_name = "zender",
        .required_extensions = if (options.window != null) &extensions else &.{},
        .validation = native.validation,
    });
    errdefer self.instance.deinit();
    const vki = self.instance.proxy();
    self.surface = if (options.window) |window| try zvkpu.surface.create(&self.instance, translate.window(window.native)) else .null;
    errdefer if (self.surface != .null) vki.destroySurfaceKHR(self.surface, null); // without a window it is not loaded

    {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const adapters = try zvkpu.Adapter.enumerate(arena.allocator(), &self.instance);
        const adapter = try zvkpu.Adapter.pick(adapters, .{
            .preference = native.adapter orelse if (options.low_power) .integrated else .discrete,
            .surface = self.surface,
        });
        self.device = try .init(allocator, adapter, .{
            .surface = self.surface,
            .capabilities = native.capabilities,
            .required_extensions = native.required_extensions,
            .next = native.next,
        });
    }
    errdefer self.device.deinit();
    self.queue = try .init(io, &self.device, self.device.queues.graphics);
    errdefer self.queue.deinit();
    self.memory = .init(allocator, io, &self.device, native.memory);
    errdefer self.memory.deinit();
    self.descriptors = try .init(allocator, &self.device, native.descriptors);
    errdefer self.descriptors.deinit();
    self.sets = .init(allocator, &self.device);
    errdefer self.sets.deinit();
    self.cache = try .init(&self.device, native.pipeline_cache);
    errdefer self.cache.deinit(&self.device);
    self.profiler = if (options.timings)
        try .init(allocator, &self.device, self.device.queues.graphics, .{ .frames = in_flight })
    else
        null;
    errdefer if (self.profiler) |*profiler| profiler.deinit();

    self.slots = @splat(.{ .recorders = .empty, .used = 0 });
    self.slot = 0;
    self.timings = .empty;
    self.frame = null;
    self.allocator = allocator;
    self.swapchain = null;
    if (options.window) |window| try self.createSwapchain(window);
}

/// The GPU must be idle.
pub fn deinit(self: *Vulkan) void {
    if (self.swapchain != null) self.closeWindow();
    for (&self.slots) |*slot| {
        for (slot.recorders.items) |recorder| {
            recorder.pool.deinit();
            self.allocator.destroy(recorder);
        }
        slot.recorders.deinit(self.allocator);
    }
    self.timings.deinit(self.allocator);
    if (self.profiler) |*profiler| profiler.deinit();
    self.cache.deinit(&self.device);
    self.sets.deinit();
    self.descriptors.deinit();
    self.memory.deinit();
    self.queue.deinit();
    self.device.deinit();
    self.instance.deinit();
    self.loader.deinit();
    self.* = undefined;
}

pub fn supports(self: *const Vulkan, feature: Capabilities.Feature) bool {
    const device = &self.device.capabilities;
    return switch (feature) {
        .mesh_shaders => device.mesh_shader,
        .ray_queries => device.acceleration_structure and device.ray_query,
        else => true,
    };
}

pub fn supportsFormat(self: *const Vulkan, format: TextureFormat, use: []const u8) bool {
    const features = zvkpu.memory.Image.formatFeatures(&self.device, vkFormat(format));
    if (std.mem.eql(u8, use, "sampled")) return features.sampled_image;
    if (std.mem.eql(u8, use, "storage")) return features.storage_image;
    return features.color_attachment or features.depth_stencil_attachment;
}

// Resources

pub const Buffer = struct {
    native: zvkpu.memory.Buffer,
    size: u64,
    memory: desc.Memory,
    mapped: ?[]u8,

    pub fn deinit(self: *Buffer, backend: *Vulkan) void {
        self.native.deinit(&backend.memory);
    }
};

pub fn createBuffer(self: *Vulkan, what: desc.Buffer) !Buffer {
    const buffer: zvkpu.memory.Buffer = try .init(&self.memory, .{ .size = what.size, .kind = same(
        zvkpu.memory.Heap.Kind,
        what.memory,
    ) });
    return .{
        .native = buffer,
        .size = what.size,
        .memory = what.memory,
        .mapped = buffer.mapped,
    };
}

/// All upload memory is coherent.
pub fn flush(_: *Vulkan, _: *Buffer, _: u64, _: u64) void {}

pub fn map(_: *Vulkan, buffer: *Buffer) error{}![]const u8 {
    return buffer.mapped.?;
}

/// Null until the GPU finished the submission with `ticket`.
pub fn tryMap(self: *Vulkan, buffer: *Buffer, ticket: u64) !?[]const u8 {
    const is_done = self.queue.isDone(ticket) catch |err| return self.explain(err);
    return if (is_done) buffer.mapped.? else null;
}

pub fn unmap(_: *Vulkan, _: *Buffer) void {}

pub const Texture = struct {
    info: desc.Texture,
    image: zvkpu.memory.Image,
    /// The resting state.
    rest: ImageUse,
    /// In the texture table. Null without `sampled`.
    index: ?u32,
    /// One per mip level of every layer, for targets with more than one of them.
    targets: []vk.ImageView,
    /// False for the window's image, which the swapchain owns.
    is_owned: bool,

    pub fn deinit(self: *Texture, backend: *Vulkan) void {
        if (!self.is_owned) return;
        const vkd = backend.device.proxy();
        if (self.index) |index| backend.descriptors.remove(.textures, index);
        for (self.targets) |view| vkd.destroyImageView(view, null);
        backend.allocator.free(self.targets);
        self.image.deinit(&backend.memory);
    }

    pub fn sampledIndex(self: *const Texture) u32 {
        return self.index.?;
    }

    fn target(self: *const Texture, mip: u32, layer: u32) vk.ImageView {
        return if (self.targets.len == 0) self.image.view else self.targets[layer * self.info.mip_levels + mip];
    }

    fn extent(self: *const Texture, mip: u32) vk.Extent2D {
        const size = self.info.mipSize(mip);
        return .{ .width = size[0], .height = size[1] };
    }
};

pub fn createTexture(self: *Vulkan, what: desc.Texture) !Texture {
    const is_volume = what.shape == .volume;
    const is_depth = what.format.isDepth();
    std.debug.assert(!(is_volume and what.target));
    const view_type: vk.ImageViewType = switch (what.shape) {
        .flat => .@"2d",
        .array => .@"2d_array",
        .cube => .cube,
        .volume => .@"3d",
    };
    const layers = if (is_volume) 1 else what.depth;
    var texture: Texture = .{
        .info = what,
        .image = try .init(&self.memory, .{
            .format = vkFormat(what.format),
            .width = what.width,
            .height = what.height,
            .depth = if (is_volume) what.depth else 1,
            .mip_levels = what.mip_levels,
            .layers = layers,
            .samples = .fromInt(what.samples),
            .view_type = view_type,
            .usage = .{
                .sampled = what.sampled,
                .storage = what.storage,
                .color_attachment = what.target and !is_depth,
                .depth_stencil_attachment = what.target and is_depth,
                .transfer_src = true,
                .transfer_dst = true,
            },
        }),
        // One layout serves both when shaders write it too.
        .rest = if (what.storage)
            .general
        else if (what.sampled)
            .sampled
        else if (is_depth)
            .depth_attachment
        else
            .color_attachment,
        .index = null,
        .targets = &.{},
        .is_owned = true,
    };
    errdefer texture.deinit(self);
    zvkpu.debug.setName(self.device.proxy(), texture.image.handle, "{s}", .{what.label});
    if (what.sampled) texture.index = try self.descriptors.addTextureAs(texture.image.view, texture.rest);

    if (what.target and what.mip_levels * layers > 1) {
        texture.targets = try self.allocator.alloc(vk.ImageView, what.mip_levels * layers);
        @memset(texture.targets, .null);
        for (texture.targets, 0..) |*view, i| view.* = try texture.image.createView(&self.device, .{
            .first_mip = @intCast(i % what.mip_levels),
            .first_layer = @intCast(i / what.mip_levels),
        });
    }
    return texture;
}

pub const Sampler = struct {
    handle: vk.Sampler,
    /// In the texture table.
    index: u32,

    /// They live as long as the heap.
    pub fn deinit(_: *Sampler, _: *Vulkan) void {}
};

pub fn createSampler(self: *Vulkan, options: desc.Sampler) !Sampler {
    const index = try self.descriptors.sampler(.{
        .filter = same(vk.Filter, options.filter),
        .mipmap = same(vk.SamplerMipmapMode, options.mipmap),
        .address = same(vk.SamplerAddressMode, options.address),
        .anisotropy = @floatFromInt(options.anisotropy),
        .compare = if (options.compare) |compare| same(vk.CompareOp, compare) else null,
    });
    for (self.descriptors.cached_samplers.items) |cached| {
        if (cached.index == index) return .{ .handle = cached.handle, .index = index };
    }
    unreachable; // `sampler` cached it, or found it there
}

pub const BindGroupLayout = struct {
    handle: vk.DescriptorSetLayout,
    /// One per binding.
    types: []const vk.DescriptorType,
    /// Whether shaders write what is in it.
    writes: bool,
    /// False for the texture table's.
    is_owned: bool = true,

    pub fn deinit(self: *BindGroupLayout, backend: *Vulkan) void {
        if (!self.is_owned) return;
        backend.device.proxy().destroyDescriptorSetLayout(self.handle, null);
        backend.allocator.free(self.types);
    }
};

pub fn createBindGroupLayout(self: *Vulkan, what: bind_group.Layout) !BindGroupLayout {
    const types = try self.allocator.alloc(vk.DescriptorType, what.entries.len);
    errdefer self.allocator.free(types);
    const bindings = try self.allocator.alloc(vk.DescriptorSetLayoutBinding, what.entries.len);
    defer self.allocator.free(bindings);
    var writes = false;
    for (what.entries, types, bindings, 0..) |entry, *kind, *binding, i| {
        kind.* = switch (entry) {
            .uniform => |options| if (options.dynamic) .uniform_buffer_dynamic else .uniform_buffer,
            .storage, .writable_storage => |options| if (options.dynamic) .storage_buffer_dynamic else .storage_buffer,
            .texture => .sampled_image,
            .storage_texture => .storage_image,
            .sampler => .sampler,
            .acceleration => .acceleration_structure_khr,
        };
        writes = writes or entry == .writable_storage or entry == .storage_texture;
        binding.* = .{
            .binding = @intCast(i),
            .descriptor_type = kind.*,
            .descriptor_count = 1,
            .stage_flags = self.device.capabilities.shaderStages(),
        };
    }
    const handle = try self.device.proxy().createDescriptorSetLayout(&.{
        .binding_count = @intCast(bindings.len),
        .p_bindings = bindings.ptr,
    }, null);
    return .{ .handle = handle, .types = types, .writes = writes };
}

pub fn textureTableLayout(self: *Vulkan) error{}!BindGroupLayout {
    return .{ .handle = self.descriptors.set_layout, .types = &.{}, .writes = false, .is_owned = false };
}

pub const BindGroup = struct {
    set: zvkpu.descriptor.Pools.Set,
    /// Of the storage textures' mip levels.
    views: []vk.ImageView = &.{},
    writes: bool,
    /// False for the texture table.
    is_owned: bool = true,

    pub fn deinit(self: *BindGroup, backend: *Vulkan) void {
        if (!self.is_owned) return;
        backend.sets.free(self.set);
        for (self.views) |view| backend.device.proxy().destroyImageView(view, null);
        backend.allocator.free(self.views);
    }
};

pub fn textureTable(self: *Vulkan) error{}!BindGroup {
    return .{ .set = .{ .handle = self.descriptors.set, .pool = .null }, .writes = false, .is_owned = false };
}

pub fn createBindGroup(self: *Vulkan, resources: *const Resources, what: bind_group.Group) !BindGroup {
    const layout = try resources.get(what.layout);
    std.debug.assert(layout.types.len == what.entries.len);
    const vkd = self.device.proxy();

    var view_count: usize = 0;
    for (what.entries) |entry| view_count += @intFromBool(entry == .storage_texture);
    const views = try self.allocator.alloc(vk.ImageView, view_count);
    @memset(views, .null);
    errdefer {
        for (views) |view| vkd.destroyImageView(view, null);
        self.allocator.free(views);
    }
    const set = try self.sets.allocate(layout.handle);
    errdefer self.sets.free(set);

    view_count = 0;
    for (what.entries, layout.types, 0..) |entry, kind, binding| {
        var buffer: vk.DescriptorBufferInfo = undefined; // read for buffers only, which set it
        var image: vk.DescriptorImageInfo = .{ .sampler = .null, .image_view = .null, .image_layout = .undefined };
        var structure: vk.AccelerationStructureKHR = .null;
        switch (entry) {
            .buffer => |range| {
                const from = try resources.get(range.buffer);
                buffer = .{
                    .buffer = from.native.handle,
                    .offset = from.native.offset + range.offset,
                    .range = if (range.size > 0) range.size else from.size - range.offset,
                };
            },
            .texture => |handle| {
                const texture = try resources.get(handle);
                image.image_view = texture.image.view;
                image.image_layout = texture.rest.layout(.of(self.device.capabilities));
            },
            .storage_texture => |level| {
                const texture = try resources.get(level.texture);
                views[view_count] = try texture.image.createView(&self.device, .{
                    .view_type = switch (texture.info.shape) {
                        .flat => .@"2d",
                        .array, .cube => .@"2d_array",
                        .volume => .@"3d",
                    },
                    .first_mip = level.mip,
                    .layers = texture.image.layers,
                });
                image.image_view = views[view_count];
                image.image_layout = texture.rest.layout(.of(self.device.capabilities));
                view_count += 1;
            },
            .sampler => |handle| image.sampler = (try resources.get(handle)).handle,
            .acceleration => |handle| structure = (try resources.get(handle)).native.handle,
        }
        const structures: vk.WriteDescriptorSetAccelerationStructureKHR = .{
            .acceleration_structure_count = 1,
            .p_acceleration_structures = @ptrCast(&structure),
        };
        vkd.updateDescriptorSets(&.{.{
            .p_next = if (entry == .acceleration) &structures else null,
            .dst_set = set.handle,
            .dst_binding = @intCast(binding),
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = kind,
            .p_image_info = @ptrCast(&image),
            .p_buffer_info = @ptrCast(&buffer),
        }}, null);
    }
    zvkpu.debug.setName(vkd, set.handle, "{s}", .{what.label});
    return .{ .set = set, .views = views, .writes = layout.writes };
}

// Pipelines

pub const GraphicsPipeline = struct {
    handle: vk.Pipeline,
    layout: Layout,
    /// Null for mesh shaders.
    topology: ?vk.PrimitiveTopology,
    cull: vk.CullModeFlags,
    depth: ?desc.Depth,

    pub fn deinit(self: *GraphicsPipeline, backend: *Vulkan) void {
        backend.device.proxy().destroyPipeline(self.handle, null);
        self.layout.native.deinit(&backend.device);
    }
};

pub const ComputePipeline = struct {
    native: zvkpu.pipeline.Compute,
    layout: Layout,
    workgroup_size: [3]u32,

    pub fn deinit(self: *ComputePipeline, backend: *Vulkan) void {
        self.native.deinit(&backend.device);
        self.layout.native.deinit(&backend.device);
    }
};

pub fn createCompute(self: *Vulkan, resources: *const Resources, what: desc.ComputePipeline) !ComputePipeline {
    var layout = try self.createLayout(resources, what.bind_group_layouts);
    errdefer layout.native.deinit(&self.device);
    const pipeline: zvkpu.pipeline.Compute = try .init(self.allocator, &self.device, .{
        .shader = try stageOf(.{ .compute = true }, what.shader, what.entry),
        .layout = &layout.native,
        .cache = &self.cache,
    });
    zvkpu.debug.setName(self.device.proxy(), pipeline.handle, "{s}", .{what.label});
    return .{ .native = pipeline, .layout = layout, .workgroup_size = what.workgroup_size };
}

pub fn createGraphics(self: *Vulkan, resources: *const Resources, what: desc.GraphicsPipeline) !GraphicsPipeline {
    var layout = try self.createLayout(resources, what.bind_group_layouts);
    errdefer layout.native.deinit(&self.device);
    var targets: [desc.max_colors]zvkpu.pipeline.Graphics.ColorTarget = undefined;
    const pipeline: zvkpu.pipeline.Graphics = try .init(self.allocator, &self.device, .{
        .vertex = try stageOf(.{ .vertex = true }, what.shader, what.vertex_entry),
        .fragment = if (what.fragment_entry) |entry| try stageOf(.{ .fragment = true }, what.shader, entry) else null,
        .topology = same(vk.PrimitiveTopology, what.topology),
    }, self.rasterOptions(&layout.native, &what.raster, &targets));
    return self.graphicsPipeline(pipeline.handle, layout, pipeline.topology, &what.raster, what.label);
}

pub fn createMesh(self: *Vulkan, resources: *const Resources, what: desc.MeshPipeline) !GraphicsPipeline {
    var layout = try self.createLayout(resources, what.bind_group_layouts);
    errdefer layout.native.deinit(&self.device);
    var targets: [desc.max_colors]zvkpu.pipeline.Graphics.ColorTarget = undefined;
    const pipeline: zvkpu.pipeline.Mesh = try .init(self.allocator, &self.device, .{
        .task = if (what.task_entry) |entry| try stageOf(.{ .task_ext = true }, what.shader, entry) else null,
        .mesh = try stageOf(.{ .mesh_ext = true }, what.shader, what.mesh_entry),
        .fragment = if (what.fragment_entry) |entry| try stageOf(.{ .fragment = true }, what.shader, entry) else null,
    }, self.rasterOptions(&layout.native, &what.raster, &targets));
    return self.graphicsPipeline(pipeline.handle, layout, null, &what.raster, what.label);
}

/// What bind groups a pipeline takes.
const Layout = struct {
    native: zvkpu.pipeline.Layout,
    sets: [bind_group.max_groups]vk.DescriptorSetLayout,
    count: usize,
};

fn createLayout(
    self: *Vulkan,
    resources: *const Resources,
    layouts: []const handles.Handle(.bind_group_layout),
) !Layout {
    var layout: Layout = .{ .native = undefined, .sets = @splat(.null), .count = layouts.len };
    for (layouts, layout.sets[0..layouts.len]) |handle, *set| set.* = (try resources.get(handle)).handle;
    layout.native = try .init(&self.device, .{ .set_layouts = layout.sets[0..layouts.len], .allow_heap = false });
    return layout;
}

fn stageOf(stage: vk.ShaderStageFlags, from: Shader, entry: [:0]const u8) !zvkpu.Shader {
    var shader: zvkpu.Shader = try .init(stage, from.spirv);
    shader.entry = entry;
    return shader;
}

fn graphicsPipeline(
    self: *Vulkan,
    handle: vk.Pipeline,
    layout: Layout,
    topology: ?vk.PrimitiveTopology,
    raster: *const desc.Raster,
    label: []const u8,
) GraphicsPipeline {
    zvkpu.debug.setName(self.device.proxy(), handle, "{s}", .{label});
    return .{
        .handle = handle,
        .layout = layout,
        .topology = topology,
        .cull = .{ .front = raster.cull == .front, .back = raster.cull == .back },
        .depth = raster.depth,
    };
}

/// `targets` is memory for the result.
fn rasterOptions(
    self: *const Vulkan,
    layout: *const zvkpu.pipeline.Layout,
    raster: *const desc.Raster,
    targets: *[desc.max_colors]zvkpu.pipeline.Graphics.ColorTarget,
) zvkpu.pipeline.Graphics.Options {
    for (raster.colors, targets[0..raster.colors.len]) |color, *target| target.* = .{
        .format = vkFormat(color.format),
        .blend = if (color.blend) |blend| .{ .color = equation(blend.color), .alpha = equation(blend.alpha) } else null,
    };
    return .{
        .layout = layout,
        .cache = &self.cache,
        .colors = targets[0..raster.colors.len],
        .depth_format = if (raster.depth) |depth| vkFormat(depth.format) else .undefined,
        .samples = .fromInt(raster.samples),
        .alpha_to_coverage = raster.alpha_to_coverage,
    };
}

fn equation(from: desc.Blend.Equation) zvkpu.pipeline.Graphics.Blend.Equation {
    return .{
        .source = same(vk.BlendFactor, from.source),
        .destination = same(vk.BlendFactor, from.destination),
        .op = same(vk.BlendOp, from.op),
    };
}

// Ray queries

pub const Acceleration = struct {
    native: zvkpu.rt.AccelerationStructure,
    /// What a build needs. A scene, built every frame, keeps it.
    scratch_size: u64,
    scratch: ?zvkpu.memory.Buffer,

    pub fn deinit(self: *Acceleration, backend: *Vulkan) void {
        if (self.scratch) |*scratch| scratch.deinit(&backend.memory);
        self.native.deinit(&backend.memory);
    }

    pub fn address(self: *const Acceleration) u64 {
        return self.native.address;
    }
};

pub fn createAcceleration(self: *Vulkan, what: ray_query.Source) !Acceleration {
    // Sizes depend on the counts alone.
    const geometry = switch (what) {
        .mesh => |mesh| zvkpu.rt.AccelerationStructure.triangles(0, mesh.vertex_count, mesh.stride, 0),
        .scene => zvkpu.rt.AccelerationStructure.instances(0),
    };
    const build = buildOf(&what, &geometry);
    const sizes = zvkpu.rt.AccelerationStructure.sizes(&self.device, build);
    var structure: zvkpu.rt.AccelerationStructure = try .init(
        &self.memory,
        build.kind,
        sizes.acceleration_structure_size,
    );
    errdefer structure.deinit(&self.memory);
    return .{
        .native = structure,
        .scratch_size = sizes.build_scratch_size,
        .scratch = if (what == .scene) try zvkpu.rt.AccelerationStructure.scratch(
            &self.memory,
            sizes.build_scratch_size,
        ) else null,
    };
}

/// Points into both arguments.
fn buildOf(
    what: *const ray_query.Source,
    geometry: *const vk.AccelerationStructureGeometryKHR,
) zvkpu.rt.AccelerationStructure.Build {
    return switch (what.*) {
        .mesh => |*mesh| .{ .kind = .bottom, .geometries = geometry[0..1], .counts = (&mesh.triangle_count)[0..1] },
        .scene => |*count| .{ .kind = .top, .geometries = geometry[0..1], .counts = count[0..1] },
    };
}

// Frames

/// Waits until the GPU finished the submission with this ticket.
pub fn wait(self: *Vulkan, ticket: u64) !void {
    self.queue.wait(ticket) catch |err| return self.explain(err);
}

pub fn beginSlot(self: *Vulkan, slot: usize) !void {
    self.slot = slot;
    const memory = &self.slots[slot];
    for (memory.recorders.items[0..memory.used]) |recorder| try recorder.pool.reset(&self.queue, 0);
    memory.used = 0;
    const profiler = if (self.profiler) |*profiler| profiler else return;
    try translate.timings(self.allocator, &self.timings, try profiler.beginFrame(@intCast(slot)));
}

pub fn beginEncoder(self: *Vulkan, options: struct { timed: bool }) !Encoder {
    const slot = &self.slots[self.slot];
    if (slot.used == slot.recorders.items.len) {
        try slot.recorders.ensureUnusedCapacity(self.allocator, 1);
        const recorder = try self.allocator.create(Recorder);
        errdefer self.allocator.destroy(recorder);
        recorder.pool = try .init(self.allocator, &self.device, self.queue.family);
        slot.recorders.appendAssumeCapacity(recorder);
    }
    const recorder = slot.recorders.items[slot.used];
    const buffer = try recorder.pool.begin();
    slot.used += 1;
    // Whatever ran before may have written anything.
    recorder.reads = .none;
    recorder.writes = .all;
    return .{
        .native = buffer,
        .recorder = recorder,
        .backend = self,
        .profiler = if (self.profiler) |*profiler| (if (options.timed) profiler else null) else null,
    };
}

/// Returns the ticket for `wait`.
pub fn submit(self: *Vulkan, encoders: []const Encoder) !u64 {
    var commands: [64]vk.CommandBuffer = undefined;
    if (encoders.len > commands.len) return error.TooManyEncoders;
    for (encoders, commands[0..encoders.len], 1..) |encoder, *command, count| {
        // Readback memory is the only kind the CPU reads.
        if (count == encoders.len) zvkpu.sync.barrier(encoder.native.cmd, .all, .host);
        try encoder.native.end();
        command.* = encoder.native.cmd.handle;
    }
    return self.queue.submit(.{
        .commands = commands[0..encoders.len],
        .wait_for = if (self.frame) |*frame| (&frame.acquired)[0..1] else &.{},
        .signal = if (self.frame) |*frame| (&frame.rendered)[0..1] else &.{},
    }) catch |err| self.explain(err);
}

/// Logs what the driver knows about a crash, once.
fn explain(self: *const Vulkan, err: anytype) @TypeOf(err) {
    if (err == error.DeviceLost) self.device.logFaults();
    return err;
}

// Window

pub fn openWindow(self: *Vulkan, window: surfaces.Window) !void {
    std.debug.assert(self.surface == .null);
    const vki = self.instance.proxy();
    self.surface = try zvkpu.surface.create(&self.instance, translate.window(window.native));
    errdefer {
        vki.destroySurfaceKHR(self.surface, null);
        self.surface = .null;
    }
    try self.createSwapchain(window);
}

/// The GPU must be idle.
pub fn closeWindow(self: *Vulkan) void {
    if (self.swapchain) |*swapchain| swapchain.deinit();
    self.swapchain = null;
    self.instance.proxy().destroySurfaceKHR(self.surface, null);
    self.surface = .null;
}

pub fn resize(self: *Vulkan, width: u32, height: u32) void {
    if (self.swapchain) |*swapchain| swapchain.resize(.{ .width = width, .height = height });
}

pub fn surfaceFormat(self: *const Vulkan) TextureFormat {
    const format = self.swapchain.?.format.format;
    return for (surfaces.formats) |known| {
        if (vkFormat(known) == format) break known;
    } else unreachable; // `createSwapchain` checks it
}

/// The window's image, or null when there is none.
pub fn acquire(self: *Vulkan) !?Texture {
    const swapchain = if (self.swapchain) |*swapchain| swapchain else return null;
    self.frame = swapchain.acquire() catch |err| return surfaceError(err);
    const frame = self.frame orelse return null;
    const extent = swapchain.extent;
    return .{
        .info = .{
            .format = self.surfaceFormat(),
            .width = extent.width,
            .height = extent.height,
            .sampled = false,
            .target = true,
        },
        .image = .{
            .handle = frame.image,
            .view = frame.view,
            .format = swapchain.format.format,
            .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
            .mip_levels = 1,
            .layers = 1,
            .samples = .{ .@"1" = true },
            .allocation = undefined,
        },
        .rest = .present,
        .index = null,
        .targets = &.{},
        .is_owned = false,
    };
}

pub fn present(self: *Vulkan) !void {
    defer self.frame = null;
    self.swapchain.?.present(self.frame.?) catch |err| return surfaceError(err);
}

fn surfaceError(err: zvkpu.Swapchain.Error) (zvkpu.Swapchain.Error || error{SurfaceLost}) {
    return if (err == error.SurfaceLostKHR) error.SurfaceLost else err;
}

const window_formats = blk: {
    var list: [surfaces.formats.len]vk.SurfaceFormatKHR = undefined;
    for (&list, surfaces.formats) |*to, format| to.* = .{
        .format = vkFormat(format),
        .color_space = .srgb_nonlinear_khr,
    };
    const result = list;
    break :blk result;
};

fn createSwapchain(self: *Vulkan, window: surfaces.Window) !void {
    var swapchain: zvkpu.Swapchain = try .init(self.allocator, &self.device, &self.queue, self.surface, .{
        .extent = .{ .width = window.width, .height = window.height },
        .present_mode = switch (window.present_mode) {
            .vsync => .fifo_khr,
            .low_latency => .mailbox_khr,
            .uncapped => .immediate_khr,
        },
        .formats = &window_formats,
        .usage = .{ .color_attachment = true, .transfer_src = true, .transfer_dst = true },
        .transparent = window.transparent,
    });
    errdefer swapchain.deinit();
    // Undefined while the window has no size: then it is one of the list, or an error at the first `acquire`.
    const format = swapchain.format.format;
    for (window_formats) |known| {
        if (known.format == format or format == .undefined) break;
    } else {
        log.err("the window only offers {t}", .{format});
        return error.SurfaceFormatUnsupported;
    }
    self.swapchain = swapchain;
}

// Recording

/// Commands for one encoder at a time, and what they did to buffers and storage textures since the last barrier.
const Recorder = struct {
    pool: zvkpu.CommandPool,
    reads: Scope,
    writes: Scope,

    /// Call before recording what reads and writes like this. Places a barrier when it may touch what was written, or
    /// write what was read.
    fn use(self: *Recorder, cmd: vk.CommandBufferProxy, reads: Scope, writes: Scope) void {
        if (!isNone(self.writes)) {
            zvkpu.sync.barrier(cmd, self.writes.with(self.reads), .all);
            self.reads = .none;
            self.writes = .none;
        } else if (!isNone(writes) and !isNone(self.reads)) {
            zvkpu.sync.barrier(cmd, self.reads, writes);
        }
        self.reads = self.reads.with(reads);
        self.writes = writes;
    }

    fn isNone(scope: Scope) bool {
        return scope.stages.toInt() == 0;
    }
};

/// The groups set on a pass. Vulkan wants the pipeline's layout to bind them, WebGPU does not.
const Groups = struct {
    bound: [bind_group.max_groups]Bound = @splat(.{}),
    /// Of the pipeline that is set.
    layout: Layout = .{ .native = undefined, .sets = @splat(.null), .count = 0 },

    const Bound = struct {
        set: vk.DescriptorSet = .null,
        /// `offset_count` of them are set.
        offsets: [bind_group.max_dynamic]u32 = undefined,
        offset_count: u32 = 0,
        writes: bool = false,
        is_changed: bool = false,
    };

    fn set(self: *Groups, index: u32, group: *const BindGroup, offsets: []const u32) void {
        const bound = &self.bound[index];
        bound.* = .{
            .set = group.set.handle,
            .offset_count = @intCast(offsets.len),
            .writes = group.writes,
            .is_changed = true,
        };
        @memcpy(bound.offsets[0..offsets.len], offsets);
    }

    /// Groups stay bound up to the first one whose layout differs.
    fn setLayout(self: *Groups, layout: *const Layout) void {
        var is_same = true;
        for (&self.bound, self.layout.sets, layout.sets) |*bound, old, new| {
            is_same = is_same and old == new;
            if (!is_same and bound.set != .null) bound.is_changed = true;
        }
        self.layout = layout.*;
    }

    /// One call for all neighbors that changed: it costs about as much as for one of them.
    fn bind(self: *Groups, cmd: vk.CommandBufferProxy, point: vk.PipelineBindPoint) void {
        var sets: [bind_group.max_groups]vk.DescriptorSet = undefined;
        var offsets: [bind_group.max_groups * bind_group.max_dynamic]u32 = undefined;
        var count: usize = 0;
        var offset_count: usize = 0;
        for (self.bound[0..self.layout.count], 0..) |*bound, index| {
            if (bound.is_changed) {
                bound.is_changed = false;
                sets[count] = bound.set;
                count += 1;
                @memcpy(offsets[offset_count..][0..bound.offset_count], bound.offsets[0..bound.offset_count]);
                offset_count += bound.offset_count;
                if (index + 1 < self.layout.count and self.bound[index + 1].is_changed) continue;
                const first: u32 = @intCast(index + 1 - count);
                cmd.bindDescriptorSets(point, self.layout.native.handle, first, sets[0..count], offsets[0..offset_count]);
                count = 0;
                offset_count = 0;
            }
        }
    }

    /// Whether the pipeline may write what is in them.
    fn write(self: *const Groups) bool {
        return for (self.bound[0..self.layout.count]) |bound| {
            if (bound.writes) break true;
        } else false;
    }
};

pub const Encoder = struct {
    native: zvkpu.CommandBuffer,
    recorder: *Recorder,
    backend: *Vulkan,
    /// Null when its passes are not measured.
    profiler: ?*zvkpu.Profiler,

    /// For one that is never submitted. Its pool takes the memory back.
    pub fn deinit(_: *Encoder) void {}

    /// The texture has no contents yet. The window's image waits for its turn here.
    pub fn initTexture(self: *Encoder, texture: *const Texture) void {
        var change = texture.image.barrier(if (texture.rest == .present) .present else .undefined, texture.rest);
        change.discard = true;
        self.native.transition(&.{change});
    }

    pub fn copyBuffer(
        self: *Encoder,
        src: *const Buffer,
        src_offset: u64,
        dst: *const Buffer,
        dst_offset: u64,
        size: u64,
    ) void {
        self.recorder.use(self.native.cmd, .transfer, .transfer);
        self.native.copyBuffer(&src.native, src_offset, &dst.native, dst_offset, size);
    }

    pub fn copyBufferToTexture(
        self: *Encoder,
        src: *const Buffer,
        offset: u64,
        dst: *const Texture,
        region: desc.Region,
    ) void {
        self.recorder.use(self.native.cmd, .transfer, .transfer);
        self.move(dst, dst.rest, .transfer_dst);
        defer self.move(dst, .transfer_dst, dst.rest);
        self.native.copyBufferToRegion(&src.native, offset, &dst.image, vkRegion(dst, region));
    }

    pub fn copyTextureToBuffer(
        self: *Encoder,
        src: *const Texture,
        region: desc.Region,
        dst: *const Buffer,
        offset: u64,
    ) void {
        self.recorder.use(self.native.cmd, .transfer, .transfer);
        self.move(src, src.rest, .transfer_src);
        defer self.move(src, .transfer_src, src.rest);
        self.native.copyRegionToBuffer(&src.image, vkRegion(src, region), &dst.native, offset);
    }

    pub fn generateMips(self: *Encoder, texture: *const Texture) error{Unsupported}!void {
        if (!zvkpu.memory.Image.canGenerateMips(&self.backend.device, texture.image.format)) return error.Unsupported;
        self.recorder.use(self.native.cmd, .transfer, .transfer);
        self.move(texture, texture.rest, .transfer_dst);
        defer self.move(texture, .transfer_src, texture.rest);
        self.native.generateMips(&texture.image);
    }

    pub fn buildMesh(
        self: *Encoder,
        resources: *const Resources,
        target: *const Acceleration,
        mesh: ray_query.Mesh,
        scratch: *const Buffer,
    ) handles.Error!void {
        const positions = (try resources.get(mesh.positions)).native.address + mesh.position_offset;
        const indices = (try resources.get(mesh.indices)).native.address + mesh.index_offset;
        const geometry = zvkpu.rt.AccelerationStructure.triangles(positions, mesh.vertex_count, mesh.stride, indices);
        self.build(target, &.{ .mesh = mesh }, &geometry, scratch.native.address);
    }

    pub fn buildScene(
        self: *Encoder,
        target: *const Acceleration,
        instances: *const Buffer,
        offset: u64,
        count: u32,
    ) void {
        const geometry = zvkpu.rt.AccelerationStructure.instances(instances.native.address + offset);
        self.build(target, &.{ .scene = count }, &geometry, target.scratch.?.address);
    }

    fn build(
        self: *Encoder,
        target: *const Acceleration,
        what: *const ray_query.Source,
        geometry: *const vk.AccelerationStructureGeometryKHR,
        scratch: u64,
    ) void {
        self.recorder.use(self.native.cmd, .acceleration_structure_build, .acceleration_structure_build);
        target.native.build(self.native.cmd, buildOf(what, geometry), scratch);
    }

    pub fn pushLabel(self: *Encoder, label: [:0]const u8) void {
        zvkpu.debug.beginLabel(self.native.cmd, label);
    }

    pub fn popLabel(self: *Encoder) void {
        zvkpu.debug.endLabel(self.native.cmd);
    }

    pub fn beginComputePass(self: *Encoder, label: [:0]const u8) ComputePass {
        return .{ .encoder = self.*, .label = self.open(label) };
    }

    pub fn beginRenderPass(
        self: *Encoder,
        resources: *const Resources,
        what: *const desc.RenderPass,
    ) handles.Error!RenderPass {
        std.debug.assert(what.colors.len <= desc.max_colors);
        var pass: RenderPass = .{ .encoder = self.*, .label = undefined, .moved = undefined, .moved_count = 0 };
        var extent: vk.Extent2D = undefined;
        var colors: [desc.max_colors]zvkpu.CommandBuffer.Attachment = undefined;
        for (what.colors, colors[0..what.colors.len]) |color, *attachment| {
            const texture = try resources.get(color.texture);
            extent = texture.extent(color.mip);
            pass.take(texture, color.mip, .color_attachment, color.load != .keep);
            attachment.* = .{
                .view = texture.target(color.mip, color.layer),
                .load = switch (color.load) {
                    .clear => |value| .{ .clear = .{ .color = .{ .float_32 = value } } },
                    .discard => .discard,
                    .keep => .keep,
                },
                .store = color.store,
            };
            if (color.resolve) |handle| {
                const resolve = try resources.get(handle);
                pass.take(resolve, 0, .color_attachment, true);
                attachment.resolve = resolve.target(0, 0);
            }
        }
        const depth: ?zvkpu.CommandBuffer.Attachment = if (what.depth) |depth| attachment: {
            const texture = try resources.get(depth.texture);
            extent = texture.extent(depth.mip);
            pass.take(texture, depth.mip, .depth_attachment, depth.load != .keep);
            break :attachment .{
                .view = texture.target(depth.mip, depth.layer),
                .load = switch (depth.load) {
                    .clear => |value| .{ .clear = .{ .depth_stencil = .{ .depth = value, .stencil = 0 } } },
                    .discard => .discard,
                    .keep => .keep,
                },
                .store = depth.store,
            };
        } else null;

        pass.label = self.open(what.label);
        // Only fragment shaders can write buffers, and `setBindGroup` tells when they do.
        self.recorder.use(self.native.cmd, Scope.draw.with(.indirect).with(.index), fragment_writes);
        self.recorder.writes = .none;
        self.native.transition(pass.moved[0..pass.moved_count]);
        self.native.beginRendering(.{ .extent = extent, .colors = colors[0..what.colors.len], .depth = depth });
        pass.setViewport(.{ .width = @floatFromInt(extent.width), .height = @floatFromInt(extent.height) });
        pass.setScissor(.{ .width = extent.width, .height = extent.height });
        self.native.cmd.setFrontFace(.counter_clockwise);
        return pass;
    }

    fn move(self: *Encoder, texture: *const Texture, from: ImageUse, to: ImageUse) void {
        self.native.transition(&.{texture.image.barrier(from, to)});
    }

    /// Names and measures what is recorded until `close`. Null without a label.
    fn open(self: *Encoder, label: [:0]const u8) ?zvkpu.Profiler.Scope {
        if (label.len == 0) return null;
        self.pushLabel(label);
        return if (self.profiler) |profiler| profiler.begin(self.native.cmd, label) else .none;
    }

    fn close(self: *Encoder, label: ?zvkpu.Profiler.Scope) void {
        const scope = label orelse return;
        if (self.profiler) |profiler| profiler.end(self.native.cmd, scope);
        self.popLabel();
    }
};

const fragment_writes: Scope = .{
    .stages = .{ .fragment_shader = true },
    .access = .{ .shader_read = true, .shader_write = true },
};

pub const ComputePass = struct {
    encoder: Encoder,
    label: ?zvkpu.Profiler.Scope,
    groups: Groups = .{},

    pub fn end(self: *ComputePass) void {
        self.encoder.close(self.label);
    }

    pub fn setPipeline(self: *ComputePass, pipeline: *const ComputePipeline) void {
        pipeline.native.bind(self.encoder.native.cmd);
        self.groups.setLayout(&pipeline.layout);
    }

    pub fn setBindGroup(self: *ComputePass, index: u32, group: *const BindGroup, offsets: []const u32) void {
        self.groups.set(index, group, offsets);
    }

    pub fn dispatch(self: *ComputePass, groups: indirect.DispatchArgs) void {
        self.prepare().dispatch(groups.x, groups.y, groups.z);
    }

    pub fn dispatchIndirect(self: *ComputePass, arguments: *const Buffer, offset: u64) void {
        self.prepare().dispatchIndirect(arguments.native.handle, arguments.native.offset + offset);
    }

    fn prepare(self: *ComputePass) vk.CommandBufferProxy {
        const cmd = self.encoder.native.cmd;
        self.encoder.recorder.use(cmd, Scope.compute.with(.indirect), if (self.groups.write()) .compute else .none);
        self.groups.bind(cmd, .compute);
        return cmd;
    }
};

pub const RenderPass = struct {
    encoder: Encoder,
    label: ?zvkpu.Profiler.Scope,
    /// How the attachments got here from their resting state. `end` takes them back.
    moved: [2 * desc.max_colors + 1]zvkpu.sync.ImageBarrier,
    moved_count: usize,
    groups: Groups = .{},

    pub fn end(self: *RenderPass) void {
        self.encoder.native.endRendering();
        for (self.moved[0..self.moved_count]) |*change| {
            std.mem.swap(ImageUse, &change.from, &change.to);
            change.discard = false;
        }
        self.encoder.native.transition(self.moved[0..self.moved_count]);
        self.encoder.close(self.label);
    }

    pub fn setPipeline(self: *RenderPass, pipeline: *const GraphicsPipeline) void {
        const cmd = self.encoder.native.cmd;
        cmd.bindPipeline(.graphics, pipeline.handle);
        if (pipeline.topology) |topology| cmd.setPrimitiveTopology(topology);
        cmd.setCullMode(pipeline.cull);
        const depth = pipeline.depth orelse desc.Depth{ .write = false, .compare = .always };
        cmd.setDepthTestEnable(.fromBool(pipeline.depth != null));
        cmd.setDepthWriteEnable(.fromBool(depth.write));
        cmd.setDepthCompareOp(same(vk.CompareOp, depth.compare));
        cmd.setDepthBiasEnable(.fromBool(depth.bias != 0 or depth.slope_bias != 0));
        cmd.setDepthBias(depth.bias, 0, depth.slope_bias);
        self.groups.setLayout(&pipeline.layout);
    }

    pub fn setBindGroup(self: *RenderPass, index: u32, group: *const BindGroup, offsets: []const u32) void {
        if (group.writes) self.encoder.recorder.writes = fragment_writes;
        self.groups.set(index, group, offsets);
    }

    fn prepare(self: *RenderPass) vk.CommandBufferProxy {
        self.groups.bind(self.encoder.native.cmd, .graphics);
        return self.encoder.native.cmd;
    }

    pub fn setIndexBuffer(self: *RenderPass, buffer: *const Buffer, offset: u64, format: zender.command.IndexFormat) void {
        self.encoder.native.cmd.bindIndexBuffer(buffer.native.handle, buffer.native.offset + offset, same(
            vk.IndexType,
            format,
        ));
    }

    /// A negative height makes Y point up.
    pub fn setViewport(self: *RenderPass, viewport: zender.command.Viewport) void {
        self.encoder.native.cmd.setViewportWithCount(&.{.{
            .x = viewport.x,
            .y = viewport.y + viewport.height,
            .width = viewport.width,
            .height = -viewport.height,
            .min_depth = viewport.min_depth,
            .max_depth = viewport.max_depth,
        }});
    }

    pub fn setScissor(self: *RenderPass, scissor: zender.command.Scissor) void {
        self.encoder.native.cmd.setScissorWithCount(&.{.{
            .offset = .{ .x = @intCast(scissor.x), .y = @intCast(scissor.y) },
            .extent = .{ .width = scissor.width, .height = scissor.height },
        }});
    }

    pub fn draw(self: *RenderPass, args: indirect.DrawArgs) void {
        self.prepare().draw(args.vertices, args.instances, args.first_vertex, args.first_instance);
    }

    pub fn drawIndexed(self: *RenderPass, args: indirect.DrawIndexedArgs) void {
        self.prepare().drawIndexed(
            args.indices,
            args.instances,
            args.first_index,
            args.base_vertex,
            args.first_instance,
        );
    }

    pub fn drawMeshTasks(self: *RenderPass, groups: indirect.DispatchArgs) void {
        self.prepare().drawMeshTasksEXT(groups.x, groups.y, groups.z);
    }

    pub fn drawIndirect(
        self: *RenderPass,
        comptime kind: indirect.DrawKind,
        arguments: *const Buffer,
        offset: u64,
        draws: u32,
    ) void {
        const cmd = self.prepare();
        const stride = @sizeOf(kind.Args());
        // Without `multi_draw_indirect` the GPU takes one at a time.
        const step = if (self.encoder.backend.device.capabilities.multi_draw_indirect) draws else 1;
        var first: u32 = 0;
        while (first < draws) : (first += step) {
            const begin = arguments.native.offset + offset + first * stride;
            switch (kind) {
                .vertices => cmd.drawIndirect(arguments.native.handle, begin, step, stride),
                .indexed => cmd.drawIndexedIndirect(arguments.native.handle, begin, step, stride),
                .mesh_tasks => cmd.drawMeshTasksIndirectEXT(arguments.native.handle, begin, step, stride),
            }
        }
    }

    pub fn drawIndirectCount(
        self: *RenderPass,
        comptime kind: indirect.DrawKind,
        arguments: *const Buffer,
        offset: u64,
        max_draws: u32,
        count: *const Buffer,
        count_offset: u64,
    ) void {
        const cmd = self.prepare();
        const record = switch (kind) {
            .vertices => vk.CommandBufferProxy.drawIndirectCount,
            .indexed => vk.CommandBufferProxy.drawIndexedIndirectCount,
            .mesh_tasks => vk.CommandBufferProxy.drawMeshTasksIndirectCountEXT,
        };
        const begin = arguments.native.offset + offset;
        const count_start = count.native.offset + count_offset;
        record(cmd, arguments.native.handle, begin, count.native.handle, count_start, max_draws, @sizeOf(kind.Args()));
    }

    /// Moves one mip level out of its resting state, unless another attachment already did.
    fn take(self: *RenderPass, texture: *const Texture, mip: u32, use: ImageUse, is_overwritten: bool) void {
        for (self.moved[0..self.moved_count]) |change| {
            if (change.image == texture.image.handle and change.base_mip == mip) return;
        }
        var change = texture.image.barrier(texture.rest, use);
        change.base_mip = mip;
        change.mip_count = 1;
        // The barrier covers every layer, the pass may draw into just one.
        change.discard = is_overwritten and texture.image.layers == 1;
        self.moved[self.moved_count] = change;
        self.moved_count += 1;
    }
};

fn vkRegion(texture: *const Texture, region: desc.Region) zvkpu.CommandBuffer.Region {
    const size = region.size orelse texture.info.mipSize(region.mip);
    const is_volume = texture.info.shape == .volume;
    const format = texture.info.format;
    return .{
        .mip = region.mip,
        .first_layer = if (is_volume) 0 else region.z,
        .layers = if (is_volume) 1 else size[2],
        .origin = .{ .x = @intCast(region.x), .y = @intCast(region.y), .z = if (is_volume) @intCast(region.z) else 0 },
        .extent = .{ .width = size[0], .height = size[1], .depth = if (is_volume) size[2] else 1 },
        .row_length = format.rows(size[0], size[1]).pitch / format.bytesPerBlock() * format.blockSize(),
    };
}

/// zender's enums have Vulkan's names where the two mean the same.
fn same(comptime To: type, from: anytype) To {
    return switch (from) {
        inline else => |tag| @field(To, @tagName(tag)),
    };
}

fn vkFormat(format: TextureFormat) vk.Format {
    return switch (format) {
        .r8_unorm => .r8_unorm,
        .rg8_unorm => .r8g8_unorm,
        .rgba8_unorm => .r8g8b8a8_unorm,
        .rgba8_srgb => .r8g8b8a8_srgb,
        .bgra8_unorm => .b8g8r8a8_unorm,
        .bgra8_srgb => .b8g8r8a8_srgb,
        .rgb10a2_unorm => .a2b10g10r10_unorm_pack32,
        .rg11b10_float => .b10g11r11_ufloat_pack32,
        .r16_float => .r16_sfloat,
        .rg16_float => .r16g16_sfloat,
        .rgba16_float => .r16g16b16a16_sfloat,
        .r32_uint => .r32_uint,
        .r32_float => .r32_sfloat,
        .rg32_float => .r32g32_sfloat,
        .rgba32_float => .r32g32b32a32_sfloat,
        .depth32_float => .d32_sfloat,
        .bc1_unorm => .bc1_rgba_unorm_block,
        .bc1_srgb => .bc1_rgba_srgb_block,
        .bc4_unorm => .bc4_unorm_block,
        .bc5_unorm => .bc5_unorm_block,
        .bc6h_float => .bc6h_ufloat_block,
        .bc7_unorm => .bc7_unorm_block,
        .bc7_srgb => .bc7_srgb_block,
        .astc_4x4_unorm => .astc_4x4_unorm_block,
        .astc_4x4_srgb => .astc_4x4_srgb_block,
    };
}
