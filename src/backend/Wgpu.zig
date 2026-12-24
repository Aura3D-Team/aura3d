//! The portable tier: WebGPU through `zvkpu.wgpu`, on Metal, D3D12 or Vulkan. WebGPU places barriers itself.
//!
//! lint: allow(undocumented_pub) zender's contract.zig says what each part of a backend does, and its gpu.zig what users see of it

const Wgpu = @This();

const std = @import("std");
const wgpu = @import("zvkpu").wgpu;
const c = wgpu.c;
const zender = @import("zender");
const translate = @import("translate.zig");

const Capabilities = zender.Capabilities;
const desc = zender.desc;
const handles = zender.handle;
const surfaces = zender.surface;
const indirect = zender.command.indirect;
const bind_group = zender.bind_group;
const TextureFormat = zender.TextureFormat;
const in_flight = zender.in_flight;

const Resources = handles.Resources(Wgpu);
const Error = wgpu.Error;
const text = wgpu.text;

pub const capabilities: Capabilities = .{};

device: wgpu.Device,
/// Null without a window.
surface: ?wgpu.Surface,
mipmaps: wgpu.Mipmaps,
/// Null unless asked for.
profiler: ?wgpu.Profiler,
/// Of an earlier frame.
timings: std.ArrayList(desc.Timing),
allocator: std.mem.Allocator,

pub const Options = struct {
    /// The APIs it may run on.
    backends: wgpu.Device.Backends = wgpu.Device.all_backends,
    /// Features beyond those zvkpu asks for. `init` fails without them.
    required_features: []const c.WGPUFeatureName = &.{},
};

pub fn init(self: *Wgpu, allocator: std.mem.Allocator, io: std.Io, options: desc.Device, native: Options) !void {
    const window = if (options.window) |window| translate.window(window.native) else null;
    self.device = try .init(io, .{ .backends = native.backends, .window = window });
    errdefer self.device.deinit();
    self.surface = if (window) |handle| try .init(&self.device, handle) else null;
    errdefer if (self.surface) |*surface| surface.deinit();
    try self.device.open(allocator, .{
        .label = options.app_name,
        .surface = if (self.surface) |surface| surface.handle else null,
        .low_power = options.low_power,
        .required_features = native.required_features,
    });
    if (options.window) |what| try self.surface.?.configure(surfaceOptions(what));
    self.mipmaps = try .init(&self.device);
    errdefer self.mipmaps.deinit();
    // Its results cannot be waited for on the web.
    self.profiler = if (!wgpu.is_web and options.timings and self.device.has(c.WGPUFeatureName_TimestampQuery))
        try .init(allocator, &self.device, .{ .frames = in_flight })
    else
        null;
    self.timings = .empty;
    self.allocator = allocator;
}

/// The GPU must be idle.
pub fn deinit(self: *Wgpu) void {
    self.timings.deinit(self.allocator);
    if (self.profiler) |*profiler| profiler.deinit();
    self.mipmaps.deinit();
    self.closeWindow();
    self.device.deinit();
    self.* = undefined;
}

/// All it implements is in every WebGPU.
pub fn supports(_: *const Wgpu, _: Capabilities.Feature) bool {
    return true;
}

pub fn supportsFormat(self: *const Wgpu, format: TextureFormat, use: []const u8) bool {
    const compressed: ?c.WGPUFeatureName = switch (format) {
        .astc_4x4_unorm, .astc_4x4_srgb => c.WGPUFeatureName_TextureCompressionASTC,
        else => if (format.blockSize() > 1) c.WGPUFeatureName_TextureCompressionBC else null,
    };
    if (std.mem.eql(u8, use, "sampled")) return if (compressed) |feature| self.device.has(feature) else true;
    if (std.mem.eql(u8, use, "storage")) return switch (format) {
        .rgba8_unorm, .rgba16_float, .r32_uint, .r32_float, .rg32_float, .rgba32_float => true,
        .bgra8_unorm => self.device.has(c.WGPUFeatureName_BGRA8UnormStorage),
        else => false,
    };
    if (format == .rg11b10_float) return self.device.has(c.WGPUFeatureName_RG11B10UfloatRenderable);
    return compressed == null;
}

// Resources

pub const Buffer = struct {
    handle: c.WGPUBuffer,
    size: u64,
    memory: desc.Memory,
    /// A copy on the CPU that `flush` sends. WebGPU cannot keep a buffer mapped while the GPU uses it.
    mapped: ?[]u8,
    /// For `readback` memory. On the heap, because the pool moves buffers.
    mapping: ?*wgpu.Device.Mapping,

    pub fn deinit(self: *Buffer, backend: *Wgpu) void {
        if (self.mapping) |mapping| {
            wgpu.Device.unmap(self.handle, mapping);
            backend.allocator.destroy(mapping);
        }
        // As for textures.
        if (wgpu.is_web) c.wgpuBufferDestroy(self.handle);
        wgpu.release(self.handle);
        if (self.mapped) |mapped| backend.allocator.free(@as([]align(16) u8, @alignCast(mapped)));
    }
};

pub fn createBuffer(self: *Wgpu, what: desc.Buffer) Error!Buffer {
    const usage = if (what.memory == .readback)
        c.WGPUBufferUsage_MapRead
    else
        c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_Index |
            c.WGPUBufferUsage_Indirect | c.WGPUBufferUsage_CopySrc;
    var buffer: Buffer = .{ .handle = null, .size = what.size, .memory = what.memory, .mapped = null, .mapping = null };
    if (what.memory == .upload) buffer.mapped = try self.allocator.alignedAlloc(u8, .@"16", @intCast(what.size));
    errdefer if (buffer.mapped) |mapped| self.allocator.free(@as([]align(16) u8, @alignCast(mapped)));
    if (what.memory == .readback) buffer.mapping = try self.allocator.create(wgpu.Device.Mapping);
    errdefer if (buffer.mapping) |mapping| self.allocator.destroy(mapping);
    if (buffer.mapping) |mapping| mapping.* = .{};
    buffer.handle = try self.device.create("Buffer", &.{
        .label = text(what.label),
        .size = what.size,
        .usage = usage | c.WGPUBufferUsage_CopyDst,
    });
    return buffer;
}

pub fn flush(self: *Wgpu, buffer: *Buffer, offset: u64, size: u64) void {
    const bytes = buffer.mapped.?[@intCast(offset)..][0..@intCast(size)];
    c.wgpuQueueWriteBuffer(self.device.queue, buffer.handle, offset, bytes.ptr, bytes.len);
}

/// Waits for the GPU. Undo it with `unmap`.
pub fn map(self: *Wgpu, buffer: *Buffer) error{ DeviceLost, Rejected }![]const u8 {
    if (wgpu.is_web) @compileError("a page cannot wait for the GPU: use `gpu.startReadBuffer` or `startReadTexture`, and `finishRead`");
    return self.device.map(buffer.handle, @intCast(buffer.size), buffer.mapping.?);
}

/// WebGPU maps after the work submitted before, so the ticket is not needed.
pub fn tryMap(self: *Wgpu, buffer: *Buffer, _: u64) error{ DeviceLost, Rejected }!?[]const u8 {
    return self.device.tryMap(buffer.handle, @intCast(buffer.size), buffer.mapping.?);
}

pub fn unmap(_: *Wgpu, buffer: *Buffer) void {
    wgpu.Device.unmap(buffer.handle, buffer.mapping.?);
}

pub const Texture = struct {
    info: desc.Texture,
    handle: c.WGPUTexture,
    /// All of it, for shaders.
    view: c.WGPUTextureView,
    /// False for the window's image.
    is_owned: bool = true,

    pub fn deinit(self: *Texture, _: *Wgpu) void {
        if (self.is_owned) self.release();
    }

    fn release(self: *Texture) void {
        // A release only tells the browser's garbage collector, which does not see how large it is.
        if (wgpu.is_web) c.wgpuTextureDestroy(self.handle);
        wgpu.release(self.view);
        wgpu.release(self.handle);
    }

    /// One mip level of one layer. The caller releases it: what it was recorded into keeps it alive.
    fn level(self: *const Texture, mip: u32, layer: u32) c.WGPUTextureView {
        return c.wgpuTextureCreateView(self.handle, &.{
            // A canvas stores another one: see zvkpu's `Surface`.
            .format = formatOf(self.info.format),
            .dimension = c.WGPUTextureViewDimension_2D,
            .baseMipLevel = mip,
            .mipLevelCount = 1,
            .baseArrayLayer = layer,
            .arrayLayerCount = 1,
        });
    }

    fn location(self: *const Texture, region: desc.Region) c.WGPUTexelCopyTextureInfo {
        return .{ .texture = self.handle, .mipLevel = region.mip, .origin = .{
            .x = region.x,
            .y = region.y,
            .z = region.z,
        } };
    }

    /// Where the region lies in a buffer.
    fn layout(self: *const Texture, buffer: *const Buffer, offset: u64, region: desc.Region) c.WGPUTexelCopyBufferInfo {
        const size = region.size orelse self.info.mipSize(region.mip);
        const rows = self.info.format.rows(size[0], size[1]);
        return .{
            .buffer = buffer.handle,
            .layout = .{ .offset = offset, .bytesPerRow = rows.pitch, .rowsPerImage = rows.count },
        };
    }

    /// In whole blocks, also where a small mip level ends inside one.
    fn extent(self: *const Texture, region: desc.Region) c.WGPUExtent3D {
        const size = region.size orelse self.info.mipSize(region.mip);
        const block = self.info.format.blockSize();
        return .{
            .width = std.mem.alignForward(u32, size[0], block),
            .height = std.mem.alignForward(u32, size[1], block),
            .depthOrArrayLayers = size[2],
        };
    }
};

pub fn createTexture(self: *Wgpu, what: desc.Texture) Error!Texture {
    var usage = c.WGPUTextureUsage_CopySrc | c.WGPUTextureUsage_CopyDst;
    if (what.sampled) usage |= c.WGPUTextureUsage_TextureBinding;
    if (what.storage) usage |= c.WGPUTextureUsage_StorageBinding;
    if (what.target) usage |= c.WGPUTextureUsage_RenderAttachment;
    var texture: Texture = .{
        .info = what,
        .handle = try self.device.create("Texture", &.{
            .label = text(what.label),
            .usage = usage,
            .dimension = if (what.shape == .volume) c.WGPUTextureDimension_3D else c.WGPUTextureDimension_2D,
            .size = .{ .width = what.width, .height = what.height, .depthOrArrayLayers = what.depth },
            .format = formatOf(what.format),
            .mipLevelCount = what.mip_levels,
            .sampleCount = what.samples,
        }),
        .view = null,
    };
    errdefer texture.release();
    texture.view = try self.device.scoped(c.wgpuTextureCreateView, .{ texture.handle, &.{
        .dimension = dimensionOf(what.shape),
        .mipLevelCount = wgpu.rest,
        .arrayLayerCount = wgpu.rest,
    } });
    return texture;
}

/// A resource that is one WebGPU object.
fn Object(comptime Handle: type) type {
    return struct {
        handle: Handle,

        pub fn deinit(self: *@This(), _: *Wgpu) void {
            wgpu.release(self.handle);
        }
    };
}

pub const Sampler = Object(c.WGPUSampler);
pub const BindGroupLayout = Object(c.WGPUBindGroupLayout);
pub const BindGroup = Object(c.WGPUBindGroup);
pub const GraphicsPipeline = Object(c.WGPURenderPipeline);

pub fn createSampler(self: *Wgpu, options: desc.Sampler) Error!Sampler {
    const address = same("WGPUAddressMode", options.address);
    const filter = same("WGPUFilterMode", options.filter);
    return .{ .handle = try self.device.create("Sampler", &.{
        .addressModeU = address,
        .addressModeV = address,
        .addressModeW = address,
        .magFilter = filter,
        .minFilter = filter,
        .mipmapFilter = same("WGPUMipmapFilterMode", options.mipmap),
        .lodMaxClamp = 32,
        .compare = if (options.compare) |compare| same(
            "WGPUCompareFunction",
            compare,
        ) else c.WGPUCompareFunction_Undefined,
        .maxAnisotropy = options.anisotropy,
    }) };
}

pub fn createBindGroupLayout(self: *Wgpu, what: bind_group.Layout) (Error || error{Unsupported})!BindGroupLayout {
    const entries = try self.allocator.alloc(c.WGPUBindGroupLayoutEntry, what.entries.len);
    defer self.allocator.free(entries);
    for (what.entries, entries, 0..) |from, *to, binding| {
        const writes = from == .writable_storage or from == .storage_texture;
        const vertex = if (writes) 0 else c.WGPUShaderStage_Vertex;
        to.* = .{
            .binding = @intCast(binding),
            .visibility = c.WGPUShaderStage_Fragment | c.WGPUShaderStage_Compute | vertex,
        };
        switch (from) {
            .uniform => |options| to.buffer = bufferBinding(c.WGPUBufferBindingType_Uniform, options),
            .storage => |options| to.buffer = bufferBinding(c.WGPUBufferBindingType_ReadOnlyStorage, options),
            .writable_storage => |options| to.buffer = bufferBinding(c.WGPUBufferBindingType_Storage, options),
            .texture => |options| to.texture = .{
                .sampleType = switch (options.sample) {
                    .float => c.WGPUTextureSampleType_Float,
                    .unfilterable => c.WGPUTextureSampleType_UnfilterableFloat,
                    .depth => c.WGPUTextureSampleType_Depth,
                    .uint => c.WGPUTextureSampleType_Uint,
                },
                .viewDimension = dimensionOf(options.shape),
                .multisampled = @intFromBool(options.multisampled),
            },
            .storage_texture => |options| to.storageTexture = .{
                .access = c.WGPUStorageTextureAccess_WriteOnly,
                .format = formatOf(options.format),
                .viewDimension = storageDimensionOf(options.shape),
            },
            .sampler => |kind| to.sampler = .{ .type = switch (kind) {
                .filtering => c.WGPUSamplerBindingType_Filtering,
                .nearest => c.WGPUSamplerBindingType_NonFiltering,
                .comparison => c.WGPUSamplerBindingType_Comparison,
            } },
            .acceleration => return error.Unsupported,
        }
    }
    return .{ .handle = try self.device.create("BindGroupLayout", &.{
        .label = text(what.label),
        .entryCount = entries.len,
        .entries = entries.ptr,
    }) };
}

fn bufferBinding(kind: c.WGPUBufferBindingType, options: bind_group.Layout.BufferOptions) c.WGPUBufferBindingLayout {
    return .{ .type = kind, .hasDynamicOffset = @intFromBool(options.dynamic) };
}

pub fn createBindGroup(
    self: *Wgpu,
    resources: *const Resources,
    what: bind_group.Group,
) (Error || handles.Error)!BindGroup {
    const layout = try resources.get(what.layout);
    const entries = try self.allocator.alloc(c.WGPUBindGroupEntry, what.entries.len);
    defer self.allocator.free(entries);
    @memset(entries, .{});
    defer for (what.entries, entries) |from, to| {
        if (from == .storage_texture) wgpu.release(to.textureView);
    };
    try try self.device.scoped(fillEntries, .{ resources, what.entries, entries });
    return .{ .handle = try self.device.create("BindGroup", &.{
        .label = text(what.label),
        .layout = layout.handle,
        .entryCount = entries.len,
        .entries = entries.ptr,
    }) };
}

fn fillEntries(
    resources: *const Resources,
    from: []const bind_group.Group.Entry,
    to: []c.WGPUBindGroupEntry,
) handles.Error!void {
    for (from, to, 0..) |what, *entry, binding| {
        entry.binding = @intCast(binding);
        switch (what) {
            .buffer => |range| {
                entry.buffer = (try resources.get(range.buffer)).handle;
                entry.offset = range.offset;
                entry.size = if (range.size == 0) wgpu.whole_size else range.size;
            },
            .texture => |handle| entry.textureView = (try resources.get(handle)).view,
            .storage_texture => |level| {
                const texture = try resources.get(level.texture);
                entry.textureView = c.wgpuTextureCreateView(texture.handle, &.{
                    .dimension = storageDimensionOf(texture.info.shape),
                    .baseMipLevel = level.mip,
                    .mipLevelCount = 1,
                    .arrayLayerCount = wgpu.rest,
                });
            },
            .sampler => |handle| entry.sampler = (try resources.get(handle)).handle,
            .acceleration => unreachable, // no layout has one
        }
    }
}

// Pipelines

pub const ComputePipeline = struct {
    handle: c.WGPUComputePipeline,
    workgroup_size: [3]u32,

    pub fn deinit(self: *ComputePipeline, _: *Wgpu) void {
        wgpu.release(self.handle);
    }
};

pub fn createCompute(self: *Wgpu, resources: *const Resources, what: desc.ComputePipeline) !ComputePipeline {
    const layout = try self.createLayout(resources, what.bind_group_layouts);
    defer wgpu.release(layout);
    const module = try self.device.createShader(what.shader.wgsl);
    defer wgpu.release(module);
    return .{
        .handle = try self.device.create("ComputePipeline", &.{
            .label = text(what.label),
            .layout = layout,
            .compute = .{ .module = module, .entryPoint = text(what.entry) },
        }),
        .workgroup_size = what.workgroup_size,
    };
}

pub fn createGraphics(self: *Wgpu, resources: *const Resources, what: desc.GraphicsPipeline) !GraphicsPipeline {
    const raster = &what.raster;
    const layout = try self.createLayout(resources, what.bind_group_layouts);
    defer wgpu.release(layout);
    const module = try self.device.createShader(what.shader.wgsl);
    defer wgpu.release(module);

    var blends: [desc.max_colors]c.WGPUBlendState = undefined;
    var targets: [desc.max_colors]c.WGPUColorTargetState = undefined;
    for (raster.colors, blends[0..raster.colors.len], targets[0..raster.colors.len]) |color, *blend, *target| {
        if (color.blend) |from| blend.* = .{ .color = componentOf(from.color), .alpha = componentOf(from.alpha) };
        target.* = .{
            .format = formatOf(color.format),
            .blend = if (color.blend != null) blend else null,
            .writeMask = c.WGPUColorWriteMask_All,
        };
    }
    var fragment: c.WGPUFragmentState = undefined;
    if (what.fragment_entry) |entry| fragment = .{
        .module = module,
        .entryPoint = text(entry),
        .targetCount = raster.colors.len,
        .targets = &targets,
    };
    var depth_state: c.WGPUDepthStencilState = undefined;
    if (raster.depth) |depth| depth_state = .{
        .format = formatOf(depth.format),
        .depthWriteEnabled = @intFromBool(depth.write),
        .depthCompare = same("WGPUCompareFunction", depth.compare),
        .depthBias = @intFromFloat(depth.bias),
        .depthBiasSlopeScale = depth.slope_bias,
    };

    return .{ .handle = try self.device.create("RenderPipeline", &.{
        .label = text(what.label),
        .layout = layout,
        .vertex = .{ .module = module, .entryPoint = text(what.vertex_entry) },
        .primitive = .{
            .topology = same("WGPUPrimitiveTopology", what.topology),
            .frontFace = c.WGPUFrontFace_CCW,
            .cullMode = same("WGPUCullMode", raster.cull),
        },
        .depthStencil = if (raster.depth != null) &depth_state else null,
        .multisample = .{
            .count = raster.samples,
            .mask = wgpu.rest,
            .alphaToCoverageEnabled = @intFromBool(raster.alpha_to_coverage),
        },
        .fragment = if (what.fragment_entry != null) &fragment else null,
    }) };
}

/// The caller releases it.
fn createLayout(
    self: *Wgpu,
    resources: *const Resources,
    layouts: []const handles.Handle(.bind_group_layout),
) (Error || handles.Error)!c.WGPUPipelineLayout {
    var groups: [bind_group.max_groups]c.WGPUBindGroupLayout = undefined;
    for (layouts, groups[0..layouts.len]) |handle, *group| group.* = (try resources.get(handle)).handle;
    return self.device.create("PipelineLayout", &.{
        .bindGroupLayoutCount = layouts.len,
        .bindGroupLayouts = &groups,
    });
}

fn componentOf(from: desc.Blend.Equation) c.WGPUBlendComponent {
    return .{
        .operation = same("WGPUBlendOperation", from.op),
        .srcFactor = same("WGPUBlendFactor", from.source),
        .dstFactor = same("WGPUBlendFactor", from.destination),
    };
}

// Frames

/// Waits until the GPU finished the submission with this ticket.
pub fn wait(self: *Wgpu, ticket: u64) error{DeviceLost}!void {
    if (ticket != 0) try self.device.wait(ticket);
}

pub fn beginSlot(self: *Wgpu, slot: usize) error{ OutOfMemory, DeviceLost, Rejected }!void {
    if (wgpu.is_web) return;
    const profiler = if (self.profiler) |*profiler| profiler else return;
    try translate.timings(self.allocator, &self.timings, try profiler.beginFrame(@intCast(slot)));
}

pub fn beginEncoder(self: *Wgpu, options: struct { timed: bool }) Error!Encoder {
    return .{
        .handle = try self.device.create("CommandEncoder", &.{}),
        .backend = self,
        .profiler = if (self.profiler) |*profiler| (if (options.timed) profiler else null) else null,
    };
}

/// Returns the ticket for `wait`.
pub fn submit(self: *Wgpu, encoders: []const Encoder) !u64 {
    defer for (encoders) |encoder| wgpu.release(encoder.handle);
    var commands: [wgpu.Device.max_encoders]c.WGPUCommandEncoder = undefined;
    if (encoders.len > commands.len) return error.TooManyEncoders;
    for (encoders, commands[0..encoders.len]) |encoder, *command| {
        if (encoder.profiler) |profiler| profiler.resolve(encoder.handle);
        command.* = encoder.handle;
    }
    return self.device.submit(commands[0..encoders.len]);
}

// Window

pub fn openWindow(self: *Wgpu, window: surfaces.Window) !void {
    std.debug.assert(self.surface == null);
    var surface: wgpu.Surface = try .init(&self.device, translate.window(window.native));
    errdefer surface.deinit();
    try surface.configure(surfaceOptions(window));
    self.surface = surface;
}

/// The GPU must be idle.
pub fn closeWindow(self: *Wgpu) void {
    if (self.surface) |*surface| surface.deinit();
    self.surface = null;
}

pub fn resize(self: *Wgpu, width: u32, height: u32) void {
    if (self.surface) |*surface| surface.resize(width, height);
}

pub fn surfaceFormat(self: *const Wgpu) TextureFormat {
    return for (surfaces.formats) |format| {
        if (formatOf(format) == self.surface.?.format) break format;
    } else unreachable; // `configure` picked one of them
}

/// The window's image, or null when there is none.
pub fn acquire(self: *Wgpu) !?Texture {
    const surface = if (self.surface) |*surface| surface else return null;
    const frame = try surface.acquire() orelse return null;
    return .{
        .info = .{
            .format = self.surfaceFormat(),
            .width = surface.options.width,
            .height = surface.options.height,
            .sampled = false,
            .target = true,
        },
        .handle = frame.texture,
        .view = frame.view,
        .is_owned = false,
    };
}

pub fn present(self: *Wgpu) error{SurfaceLost}!void {
    try self.surface.?.present();
}

const window_formats = blk: {
    var list: [surfaces.formats.len]c.WGPUTextureFormat = undefined;
    for (&list, surfaces.formats) |*to, format| to.* = formatOf(format);
    const result = list;
    break :blk result;
};

fn surfaceOptions(window: surfaces.Window) wgpu.Surface.Options {
    return .{
        .width = window.width,
        .height = window.height,
        .present_mode = switch (window.present_mode) {
            .vsync => c.WGPUPresentMode_Fifo,
            .low_latency => c.WGPUPresentMode_Mailbox,
            .uncapped => c.WGPUPresentMode_Immediate,
        },
        .formats = &window_formats,
        .transparent = window.transparent,
    };
}

// Recording

pub const Encoder = struct {
    handle: c.WGPUCommandEncoder,
    backend: *Wgpu,
    /// Null when its passes are not measured.
    profiler: ?*wgpu.Profiler,

    /// For one that is never submitted.
    pub fn deinit(self: *Encoder) void {
        wgpu.release(self.handle);
    }

    /// WebGPU does it.
    pub fn initTexture(_: *Encoder, _: *const Texture) void {}

    pub fn copyBuffer(
        self: *Encoder,
        src: *const Buffer,
        src_offset: u64,
        dst: *const Buffer,
        dst_offset: u64,
        size: u64,
    ) void {
        c.wgpuCommandEncoderCopyBufferToBuffer(self.handle, src.handle, src_offset, dst.handle, dst_offset, size);
    }

    pub fn copyBufferToTexture(
        self: *Encoder,
        src: *const Buffer,
        offset: u64,
        dst: *const Texture,
        region: desc.Region,
    ) void {
        c.wgpuCommandEncoderCopyBufferToTexture(
            self.handle,
            &dst.layout(src, offset, region),
            &dst.location(region),
            &dst.extent(region),
        );
    }

    pub fn copyTextureToBuffer(
        self: *Encoder,
        src: *const Texture,
        region: desc.Region,
        dst: *const Buffer,
        offset: u64,
    ) void {
        c.wgpuCommandEncoderCopyTextureToBuffer(
            self.handle,
            &src.location(region),
            &src.layout(dst, offset, region),
            &src.extent(region),
        );
    }

    pub fn generateMips(self: *Encoder, texture: *const Texture) (Error || error{Unsupported})!void {
        if (!self.backend.supportsFormat(texture.info.format, "target")) return error.Unsupported;
        try self.backend.mipmaps.generate(self.handle, texture.handle);
    }

    pub fn pushLabel(self: *Encoder, label: []const u8) void {
        c.wgpuCommandEncoderPushDebugGroup(self.handle, text(label));
    }

    pub fn popLabel(self: *Encoder) void {
        c.wgpuCommandEncoderPopDebugGroup(self.handle);
    }

    pub fn beginComputePass(self: *Encoder, label: []const u8) ComputePass {
        const writes = self.timestamps(label);
        return .{ .handle = c.wgpuCommandEncoderBeginComputePass(self.handle, &.{
            .label = text(label),
            .timestampWrites = if (writes) |*pair| pair else null,
        }) };
    }

    pub fn beginRenderPass(
        self: *Encoder,
        resources: *const Resources,
        what: *const desc.RenderPass,
    ) handles.Error!RenderPass {
        // The pass keeps the views alive.
        var views: [2 * desc.max_colors + 1]c.WGPUTextureView = undefined;
        var view_count: usize = 0;
        defer for (views[0..view_count]) |view| wgpu.release(view);

        var colors: [desc.max_colors]c.WGPURenderPassColorAttachment = undefined;
        for (what.colors, colors[0..what.colors.len]) |color, *attachment| {
            views[view_count] = (try resources.get(color.texture)).level(color.mip, color.layer);
            attachment.* = .{
                .view = views[view_count],
                .depthSlice = wgpu.rest,
                .loadOp = if (color.load == .keep) c.WGPULoadOp_Load else c.WGPULoadOp_Clear,
                .storeOp = if (color.store) c.WGPUStoreOp_Store else c.WGPUStoreOp_Discard,
            };
            view_count += 1;
            if (color.load == .clear) attachment.clearValue = .{
                .r = color.load.clear[0],
                .g = color.load.clear[1],
                .b = color.load.clear[2],
                .a = color.load.clear[3],
            };
            if (color.resolve) |resolve| {
                views[view_count] = (try resources.get(resolve)).level(0, 0);
                attachment.resolveTarget = views[view_count];
                view_count += 1;
            }
        }
        var depth_attachment: c.WGPURenderPassDepthStencilAttachment = undefined;
        if (what.depth) |depth| {
            views[view_count] = (try resources.get(depth.texture)).level(depth.mip, depth.layer);
            depth_attachment = .{
                .view = views[view_count],
                .depthLoadOp = if (depth.load == .keep) c.WGPULoadOp_Load else c.WGPULoadOp_Clear,
                .depthStoreOp = if (depth.store) c.WGPUStoreOp_Store else c.WGPUStoreOp_Discard,
                .depthClearValue = if (depth.load == .clear) depth.load.clear else 0,
            };
            view_count += 1;
        }
        const writes = self.timestamps(what.label);
        return .{ .handle = c.wgpuCommandEncoderBeginRenderPass(self.handle, &.{
            .label = text(what.label),
            .colorAttachmentCount = what.colors.len,
            .colorAttachments = &colors,
            .depthStencilAttachment = if (what.depth != null) &depth_attachment else null,
            .timestampWrites = if (writes) |*pair| pair else null,
        }) };
    }

    fn timestamps(self: *Encoder, label: []const u8) ?c.WGPUPassTimestampWrites {
        return if (self.profiler) |profiler| (if (label.len > 0) profiler.pass(label) else null) else null;
    }
};

pub const ComputePass = struct {
    handle: c.WGPUComputePassEncoder,

    pub fn end(self: *ComputePass) void {
        c.wgpuComputePassEncoderEnd(self.handle);
        wgpu.release(self.handle);
    }

    pub fn setPipeline(self: *ComputePass, pipeline: *const ComputePipeline) void {
        c.wgpuComputePassEncoderSetPipeline(self.handle, pipeline.handle);
    }

    pub fn setBindGroup(self: *ComputePass, index: u32, group: *const BindGroup, offsets: []const u32) void {
        c.wgpuComputePassEncoderSetBindGroup(self.handle, index, group.handle, offsets.len, offsets.ptr);
    }

    pub fn dispatch(self: *ComputePass, groups: indirect.DispatchArgs) void {
        c.wgpuComputePassEncoderDispatchWorkgroups(self.handle, groups.x, groups.y, groups.z);
    }

    pub fn dispatchIndirect(self: *ComputePass, arguments: *const Buffer, offset: u64) void {
        c.wgpuComputePassEncoderDispatchWorkgroupsIndirect(self.handle, arguments.handle, offset);
    }
};

pub const RenderPass = struct {
    handle: c.WGPURenderPassEncoder,

    pub fn end(self: *RenderPass) void {
        c.wgpuRenderPassEncoderEnd(self.handle);
        wgpu.release(self.handle);
    }

    pub fn setPipeline(self: *RenderPass, pipeline: *const GraphicsPipeline) void {
        c.wgpuRenderPassEncoderSetPipeline(self.handle, pipeline.handle);
    }

    pub fn setBindGroup(self: *RenderPass, index: u32, group: *const BindGroup, offsets: []const u32) void {
        c.wgpuRenderPassEncoderSetBindGroup(self.handle, index, group.handle, offsets.len, offsets.ptr);
    }

    pub fn setIndexBuffer(self: *RenderPass, buffer: *const Buffer, offset: u64, format: zender.command.IndexFormat) void {
        c.wgpuRenderPassEncoderSetIndexBuffer(self.handle, buffer.handle, same(
            "WGPUIndexFormat",
            format,
        ), offset, wgpu.whole_size);
    }

    pub fn setViewport(self: *RenderPass, v: zender.command.Viewport) void {
        c.wgpuRenderPassEncoderSetViewport(self.handle, v.x, v.y, v.width, v.height, v.min_depth, v.max_depth);
    }

    pub fn setScissor(self: *RenderPass, scissor: zender.command.Scissor) void {
        c.wgpuRenderPassEncoderSetScissorRect(self.handle, scissor.x, scissor.y, scissor.width, scissor.height);
    }

    pub fn draw(self: *RenderPass, args: indirect.DrawArgs) void {
        c.wgpuRenderPassEncoderDraw(self.handle, args.vertices, args.instances, args.first_vertex, args.first_instance);
    }

    pub fn drawIndexed(self: *RenderPass, args: indirect.DrawIndexedArgs) void {
        c.wgpuRenderPassEncoderDrawIndexed(
            self.handle,
            args.indices,
            args.instances,
            args.first_index,
            args.base_vertex,
            args.first_instance,
        );
    }

    pub fn drawIndirect(
        self: *RenderPass,
        comptime kind: indirect.DrawKind,
        arguments: *const Buffer,
        offset: u64,
        draws: u32,
    ) void {
        if (wgpu.is_web) return self.drawIndirectEach(kind, arguments, offset, draws);
        switch (kind) {
            .vertices => c.wgpuRenderPassEncoderMultiDrawIndirect(self.handle, arguments.handle, offset, draws),
            .indexed => c.wgpuRenderPassEncoderMultiDrawIndexedIndirect(self.handle, arguments.handle, offset, draws),
            .mesh_tasks => comptime unreachable,
        }
    }

    /// Browsers take one at a time.
    fn drawIndirectEach(self: *RenderPass, comptime kind: indirect.DrawKind, arguments: *const Buffer, offset: u64, draws: u32) void {
        for (0..draws) |i| {
            const at = offset + i * @sizeOf(kind.Args());
            switch (kind) {
                .vertices => c.wgpuRenderPassEncoderDrawIndirect(self.handle, arguments.handle, at),
                .indexed => c.wgpuRenderPassEncoderDrawIndexedIndirect(self.handle, arguments.handle, at),
                .mesh_tasks => comptime unreachable,
            }
        }
    }
};

// Names

/// The constant of the C enum `name` that means the same as `from`.
fn same(comptime name: []const u8, from: anytype) @field(c, name) {
    return switch (from) {
        inline else => |tag| comptime @field(c, name ++ "_" ++ cName(@tagName(tag))),
    };
}

/// `one_minus_src_alpha` to `OneMinusSrcAlpha`, without the words WebGPU leaves out.
fn cName(comptime name: []const u8) []const u8 {
    comptime {
        var result: []const u8 = "";
        var words = std.mem.tokenizeScalar(u8, name, '_');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "or") or std.mem.eql(u8, word, "color")) continue;
            const known = if (std.mem.eql(u8, word, "mirrored")) "mirror" else word;
            result = result ++ .{std.ascii.toUpper(known[0])} ++ known[1..];
        }
        return result;
    }
}

fn dimensionOf(shape: desc.Texture.Shape) c.WGPUTextureViewDimension {
    return switch (shape) {
        .flat => c.WGPUTextureViewDimension_2D,
        .array => c.WGPUTextureViewDimension_2DArray,
        .cube => c.WGPUTextureViewDimension_Cube,
        .volume => c.WGPUTextureViewDimension_3D,
    };
}

/// Shaders write a cube as six layers.
fn storageDimensionOf(shape: desc.Texture.Shape) c.WGPUTextureViewDimension {
    return dimensionOf(if (shape == .cube) .array else shape);
}

fn formatOf(format: TextureFormat) c.WGPUTextureFormat {
    return switch (format) {
        .r8_unorm => c.WGPUTextureFormat_R8Unorm,
        .rg8_unorm => c.WGPUTextureFormat_RG8Unorm,
        .rgba8_unorm => c.WGPUTextureFormat_RGBA8Unorm,
        .rgba8_srgb => c.WGPUTextureFormat_RGBA8UnormSrgb,
        .bgra8_unorm => c.WGPUTextureFormat_BGRA8Unorm,
        .bgra8_srgb => c.WGPUTextureFormat_BGRA8UnormSrgb,
        .rgb10a2_unorm => c.WGPUTextureFormat_RGB10A2Unorm,
        .rg11b10_float => c.WGPUTextureFormat_RG11B10Ufloat,
        .r16_float => c.WGPUTextureFormat_R16Float,
        .rg16_float => c.WGPUTextureFormat_RG16Float,
        .rgba16_float => c.WGPUTextureFormat_RGBA16Float,
        .r32_uint => c.WGPUTextureFormat_R32Uint,
        .r32_float => c.WGPUTextureFormat_R32Float,
        .rg32_float => c.WGPUTextureFormat_RG32Float,
        .rgba32_float => c.WGPUTextureFormat_RGBA32Float,
        .depth32_float => c.WGPUTextureFormat_Depth32Float,
        .bc1_unorm => c.WGPUTextureFormat_BC1RGBAUnorm,
        .bc1_srgb => c.WGPUTextureFormat_BC1RGBAUnormSrgb,
        .bc4_unorm => c.WGPUTextureFormat_BC4RUnorm,
        .bc5_unorm => c.WGPUTextureFormat_BC5RGUnorm,
        .bc6h_float => c.WGPUTextureFormat_BC6HRGBUfloat,
        .bc7_unorm => c.WGPUTextureFormat_BC7RGBAUnorm,
        .bc7_srgb => c.WGPUTextureFormat_BC7RGBAUnormSrgb,
        .astc_4x4_unorm => c.WGPUTextureFormat_ASTC4x4Unorm,
        .astc_4x4_srgb => c.WGPUTextureFormat_ASTC4x4UnormSrgb,
    };
}
