//! What every backend must do, on a real GPU or a CPU driver: draw and compute, then read back what came out. What the
//! validation layers complain about fails them too.

const std = @import("std");
const zender = @import("zender");
const aura3d = @import("aura3d");
const shaders = @import("shaders");

const testing = std.testing;
const Handle = zender.Handle;

/// Runs `body` on each backend of this build, or on those that have `feature`. Skipped when there is no GPU for any.
fn onEach(comptime feature: ?zender.Capabilities.Feature, comptime body: anytype) !void {
    var was_run = false;
    inline for (aura3d.backend.available) |Backend| {
        const Gpu = zender.Gpu(Backend);
        if (if (feature) |wanted| @field(Gpu.capabilities, @tagName(wanted)) else true) {
            if (try runOn(Gpu, feature, body)) was_run = true;
        }
    }
    if (!was_run) return error.SkipZigTest;
}

/// False when there is no GPU for it, or none that can.
fn runOn(comptime Gpu: type, comptime feature: ?zender.Capabilities.Feature, comptime body: anytype) !bool {
    var gpu = Gpu.init(testing.allocator, testing.io, .{ .upload_size = upload_size }) catch |err| switch (err) {
        error.NoAdapter => return false,
        else => return err,
    };
    defer gpu.deinit();
    if (feature) |wanted| if (!gpu.supports(wanted)) return false;
    try body(&gpu);
    return true;
}

const upload_size = 64 * 1024;

/// Mirrors `Rect` in rects.wgsl.
const Rect = extern struct { area: [4]f32, color: [4]f32, depth: f32 = 0.5, padding: [3]f32 = @splat(0) };

const red: [4]u8 = .{ 255, 0, 0, 255 };
const green: [4]u8 = .{ 0, 255, 0, 255 };
const blue: [4]u8 = .{ 0, 0, 255, 255 };
const black: [4]u8 = .{ 0, 0, 0, 255 };

/// A target of 8 by 8 pixels, and what draws rectangles into it.
fn Canvas(comptime Gpu: type) type {
    return struct {
        const Self = @This();

        gpu: *Gpu,
        target: Handle(.texture),
        rect_layout: Handle(.bind_group_layout),
        tint_layout: Handle(.bind_group_layout),
        /// Holds `tints`, 256 bytes apart: the offsets for `setBindGroup`.
        tint: Handle(.bind_group),

        const tints = [_][4]f32{ .{ 1, 1, 1, 1 }, .{ 0, 1, 0, 1 } };

        fn init(gpu: *Gpu) !Self {
            const tint_layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .uniform = .{ .dynamic = true } }} });
            var bytes: [tints.len * 256]u8 = @splat(0);
            for (tints, 0..) |tint, i| @memcpy(bytes[i * 256 ..][0..16], std.mem.asBytes(&tint));
            const buffer = try gpu.createBuffer(.{ .contents = &bytes });
            return .{
                .gpu = gpu,
                .target = try gpu.createTexture(.{ .format = .rgba8_unorm, .width = 8, .height = 8, .target = true }),
                .rect_layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .storage = .{} }} }),
                .tint_layout = tint_layout,
                .tint = try gpu.createBindGroup(.{
                    .layout = tint_layout,
                    .entries = &.{.{ .buffer = .{ .buffer = buffer, .size = 16 } }},
                }),
            };
        }

        fn rects(self: Self, all: []const Rect) !Handle(.bind_group) {
            const buffer = try self.gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(all) });
            return self.gpu.createBindGroup(.{ .layout = self.rect_layout, .entries = &.{.{ .buffer = .{ .buffer = buffer } }} });
        }

        /// Rectangles have four vertices as a strip, or six in a list with `list_indices`.
        fn pipeline(self: Self, topology: zender.desc.GraphicsPipeline.Topology, raster: zender.desc.Raster) !Handle(.graphics_pipeline) {
            var what = raster;
            what.cull = .none;
            return self.gpu.createGraphicsPipeline(.{
                .shader = shaders.rects,
                .topology = topology,
                .raster = what,
                .bind_group_layouts = &.{ self.rect_layout, self.tint_layout },
            });
        }

        fn expect(self: Self, expected: []const struct { [2]u32, [4]u8 }) !void {
            var pixels: [8][8][4]u8 = undefined;
            try self.gpu.readTexture(self.target, .{}, std.mem.asBytes(&pixels));
            for (expected) |one| {
                const at, const color = one;
                const found = pixels[at[1]][at[0]];
                // Drivers may round either way.
                for (color, found) |a, b| if (@max(a, b) - @min(a, b) > 1) {
                    std.debug.print("at {d}, {d}: {any}, not {any}\n", .{ at[0], at[1], found, color });
                    return error.TestUnexpectedResult;
                };
            }
        }
    };
}

/// Two pixels wide, all of the target high.
fn column(index: u32, color: [4]f32) Rect {
    const left: f32 = @floatFromInt(index * 2);
    return .{ .area = .{ left, 0, left + 2, 8 }, .color = color };
}

const list_indices = [_]u16{ 0, 1, 2, 2, 1, 3 };
const plain: zender.desc.Raster = .{ .colors = &.{.{ .format = .rgba8_unorm }} };

test "a compute shader doubles numbers" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const count = 1000;
            const numbers = try gpu.createBuffer(.{ .size = count * @sizeOf(u32), .label = "numbers" });
            const layout = try gpu.createBindGroupLayout(.{ .entries = &.{.{ .writable_storage = .{} }} });
            const group = try gpu.createBindGroup(.{ .layout = layout, .entries = &.{.{ .buffer = .{ .buffer = numbers } }} });
            const pipeline = try gpu.createComputePipeline(.{
                .shader = shaders.doubles,
                .workgroup_size = .{ 64, 1, 1 },
                .bind_group_layouts = &.{layout},
            });
            // The second half through a buffer that says how many.
            const arguments = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&zender.command.indirect.DispatchArgs{ .x = (count + 63) / 64 }) });

            for ([_]bool{ false, true }) |is_indirect| {
                try gpu.writeBuffer(numbers, 0, &@as([count * @sizeOf(u32)]u8, @splat(0)));
                var frame = try gpu.beginFrame();
                var pass = frame.computePass("doubles");
                try pass.setPipeline(pipeline);
                try pass.setBindGroup(0, group, &.{});
                if (is_indirect) try pass.dispatchIndirect(arguments, 0) else pass.dispatchItems(.{ count, 1, 1 });
                pass.end();
                try gpu.endFrame();

                var result: [count]u32 = undefined;
                try gpu.readBuffer(numbers, 0, std.mem.sliceAsBytes(&result));
                for (result, 0..) |number, i| try testing.expectEqual(i * 2, number);
            }
        }
    }.run);
}

test "what is set stays set until something else is" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const canvas: Canvas(@TypeOf(gpu.*)) = try .init(gpu);
            const reds = try canvas.rects(&.{ column(0, .{ 1, 0, 0, 1 }), column(1, .{ 1, 0, 0, 1 }), column(2, .{ 1, 1, 1, 1 }), column(3, .{ 1, 0, 0, 1 }) });
            const blues = try canvas.rects(&.{ column(0, .{ 0, 0, 1, 1 }), column(1, .{ 0, 0, 1, 1 }) });
            const replace = try canvas.pipeline(.triangle_strip, plain);
            const add = try canvas.pipeline(.triangle_strip, .{ .colors = &.{.{ .format = .rgba8_unorm, .blend = .additive }} });
            const list = try canvas.pipeline(.triangle_list, plain);
            const indices = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&list_indices) });

            var frame = try gpu.beginFrame();
            {
                var pass = try frame.renderPass(.{ .colors = &.{.{ .texture = canvas.target }} });
                defer pass.end();
                try pass.setPipeline(replace);
                try pass.setBindGroup(1, canvas.tint, &.{0});
                try pass.setBindGroup(0, reds, &.{});
                pass.draw(.{ .vertices = 4 });
                try pass.setPipeline(replace);
                try pass.setBindGroup(0, reds, &.{});
                pass.draw(.{ .vertices = 4, .first_instance = 1 });
                // Another group, and back.
                try pass.setBindGroup(0, blues, &.{});
                pass.draw(.{ .vertices = 4, .first_instance = 1 });
                try pass.setBindGroup(0, reds, &.{});
                // The same group at another offset.
                try pass.setBindGroup(1, canvas.tint, &.{256});
                pass.draw(.{ .vertices = 4, .first_instance = 2 });
                try pass.setBindGroup(1, canvas.tint, &.{0});
                // Another pipeline keeps the groups, and so does the first when it comes back.
                try pass.setPipeline(add);
                try pass.setBindGroup(0, blues, &.{});
                pass.draw(.{ .vertices = 4 });
                try pass.setPipeline(replace);
                try pass.setBindGroup(0, reds, &.{});
                try pass.setIndexBuffer(indices, 0, .uint16);
                try pass.setIndexBuffer(indices, 0, .uint16);
                try pass.setPipeline(list);
                pass.drawIndexed(.{ .indices = list_indices.len, .first_instance = 3 });
            }
            try gpu.endFrame();
            try canvas.expect(&.{ .{ .{ 0, 0 }, .{ 255, 0, 255, 255 } }, .{ .{ 3, 7 }, blue }, .{ .{ 4, 4 }, green }, .{ .{ 7, 7 }, red } });
        }
    }.run);
}

test "scissor, viewport, depth and smooth edges" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const canvas: Canvas(@TypeOf(gpu.*)) = try .init(gpu);
            const all: [4]f32 = .{ 0, 0, 8, 8 };
            const group = try canvas.rects(&.{
                .{ .area = all, .color = .{ 1, 0, 0, 1 }, .depth = 0.8 },
                .{ .area = all, .color = .{ 0, 1, 0, 1 }, .depth = 0.2 }, // behind
                .{ .area = .{ 0, 0, 2.5, 8 }, .color = .{ 0, 0, 1, 1 }, .depth = 0.9 }, // covers half of the third column
            });
            const flat: zender.desc.Texture = .{ .format = .rgba8_unorm, .width = 8, .height = 8, .samples = 4, .sampled = false, .target = true };
            const smooth = try gpu.createTexture(flat);
            var deep = flat;
            deep.format = .depth32_float;
            const depth = try gpu.createTexture(deep);
            const pipeline = try canvas.pipeline(.triangle_strip, .{ .colors = plain.colors, .depth = .{}, .samples = 4 });

            var frame = try gpu.beginFrame();
            {
                var pass = try frame.renderPass(.{
                    .colors = &.{.{ .texture = smooth, .resolve = canvas.target, .store = false }},
                    .depth = .{ .texture = depth },
                });
                defer pass.end();
                try pass.setPipeline(pipeline);
                try pass.setBindGroup(0, group, &.{});
                try pass.setBindGroup(1, canvas.tint, &.{0});
                pass.setScissor(.{ .width = 8, .height = 4 });
                pass.draw(.{ .vertices = 4, .instances = 3 });
                // Into the bottom right quarter, where nothing was drawn yet.
                pass.setScissor(.{ .width = 8, .height = 8 });
                pass.setViewport(.{ .x = 4, .y = 4, .width = 4, .height = 4 });
                pass.draw(.{ .vertices = 4, .first_instance = 1 });
            }
            try gpu.endFrame();
            try canvas.expect(&.{ .{ .{ 1, 0 }, blue }, .{ .{ 5, 3 }, red }, .{ .{ 0, 5 }, black }, .{ .{ 4, 4 }, green }, .{ .{ 7, 7 }, green } });
            // Two of four samples.
            try canvas.expect(&.{.{ .{ 2, 0 }, .{ 128, 0, 128, 255 } }});
        }
    }.run);
}

test "draws whose arguments are in a buffer" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const command = zender.command.indirect;
            const canvas: Canvas(@TypeOf(gpu.*)) = try .init(gpu);
            const group = try canvas.rects(&.{ column(0, .{ 1, 0, 0, 1 }), column(1, .{ 0, 1, 0, 1 }), column(2, .{ 0, 0, 1, 1 }), column(3, .{ 1, 0, 0, 1 }) });
            const pipeline = try canvas.pipeline(.triangle_strip, plain);
            const vertices = [_]command.DrawArgs{ .{ .vertices = 4 }, .{ .vertices = 4, .first_instance = 1 }, .{ .vertices = 4, .first_instance = 3 } };
            const arguments = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&vertices) });
            const indexed = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&command.DrawIndexedArgs{ .indices = list_indices.len, .first_instance = 2 }) });
            const list = try canvas.pipeline(.triangle_list, plain);
            const indices = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&list_indices) });
            const count = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&@as(u32, 1)) });
            const can_count = comptime @TypeOf(gpu.*).capabilities.indirect_count;

            var frame = try gpu.beginFrame();
            {
                var pass = try frame.renderPass(.{ .colors = &.{.{ .texture = canvas.target }} });
                defer pass.end();
                try pass.setPipeline(pipeline);
                try pass.setBindGroup(0, group, &.{});
                try pass.setBindGroup(1, canvas.tint, &.{0});
                try pass.drawIndirect(.vertices, .{ .arguments = arguments, .draws = 2 });
                // At most two, but the buffer says one: the last column stays black.
                if (can_count and gpu.supports(.indirect_count)) try pass.drawIndirectCount(.vertices, .{ .arguments = arguments, .offset = 16, .draws = 2 }, count, 0);
                try pass.setPipeline(list);
                try pass.setIndexBuffer(indices, 0, .uint16);
                try pass.drawIndirect(.indexed, .{ .arguments = indexed });
            }
            try gpu.endFrame();
            try canvas.expect(&.{ .{ .{ 0, 0 }, red }, .{ .{ 2, 0 }, green }, .{ .{ 4, 0 }, blue }, .{ .{ 7, 0 }, black } });
        }
    }.run);
}

test "encoders of several threads run in the order they were made" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const Gpu = @TypeOf(gpu.*);
            const canvas: Canvas(Gpu) = try .init(gpu);
            const colors = [_][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 }, .{ 1, 0, 0, 1 } };
            var all: [colors.len + 1]Rect = undefined;
            for (all[0..colors.len], colors, 0..) |*rect, color, i| rect.* = column(@intCast(i), color);
            // Of the first thread, and drawn over by the others.
            all[colors.len] = .{ .area = .{ 0, 0, 8, 8 }, .color = .{ 1, 1, 1, 1 } };
            const Job = struct {
                encoder: Gpu.Encoder,
                canvas: Canvas(Gpu),
                pipeline: Handle(.graphics_pipeline),
                group: Handle(.bind_group),
                index: u32,

                fn record(self: *@This()) !void {
                    for (0..50) |_| {
                        var pass = try self.encoder.renderPass(.{ .colors = &.{.{ .texture = self.canvas.target, .load = .keep }} });
                        defer pass.end();
                        try pass.setPipeline(self.pipeline);
                        try pass.setBindGroup(0, self.group, &.{});
                        try pass.setBindGroup(1, self.canvas.tint, &.{0});
                        if (self.index == 0) pass.draw(.{ .vertices = 4, .first_instance = colors.len });
                        pass.draw(.{ .vertices = 4, .first_instance = self.index });
                    }
                }
            };
            const pipeline = try canvas.pipeline(.triangle_strip, plain);
            const group = try canvas.rects(&all);
            for (0..3) |_| {
                _ = try gpu.beginFrame();
                var jobs: [colors.len]Job = undefined;
                for (&jobs, 0..) |*job, i| job.* = .{ .encoder = try gpu.createEncoder(), .canvas = canvas, .pipeline = pipeline, .group = group, .index = @intCast(i) };
                var tasks: [colors.len]std.Io.Future(@typeInfo(@TypeOf(Job.record)).@"fn".return_type.?) = undefined;
                for (&tasks, &jobs) |*task, *job| task.* = try testing.io.concurrent(Job.record, .{job});
                for (&tasks) |*task| try task.await(testing.io);
                try gpu.endFrame();
            }
            try canvas.expect(&.{ .{ .{ 0, 0 }, red }, .{ .{ 3, 5 }, green }, .{ .{ 4, 7 }, blue }, .{ .{ 7, 0 }, red } });
        }
    }.run);
}

test "mips average the level above, down to one texel" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            var checkers: [4][4][4]u8 = undefined;
            for (&checkers, 0..) |*row, y| for (row, 0..) |*texel, x| {
                texel.* = if ((x + y) % 2 == 0) .{ 200, 0, 0, 255 } else .{ 100, 0, 0, 255 };
            };
            const texture = try gpu.createTexture(.{ .format = .rgba8_unorm, .width = 4, .height = 4, .mip_levels = 3, .target = true, .contents = std.mem.asBytes(&checkers) });
            try gpu.generateMips(texture);
            var texel: [4]u8 = undefined;
            try gpu.readTexture(texture, .{ .mip = 2 }, &texel);
            try testing.expectEqual([4]u8{ 150, 0, 0, 255 }, texel);
        }
    }.run);
}

test "reading back without waiting" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            // Three texels a row: the GPU pads rows, and the result must not have the padding.
            var texels: [3 * 2 * 4]u8 = undefined;
            for (&texels, 0..) |*byte, i| byte.* = @intCast(i);
            const texture = try gpu.createTexture(.{ .format = .rgba8_unorm, .width = 3, .height = 2, .contents = &texels });
            const buffer = try gpu.createBuffer(.{ .contents = &texels });

            var frame = try gpu.beginFrame();
            const from_texture = try gpu.startReadTexture(&frame, texture, .{});
            const from_buffer = try gpu.startReadBuffer(&frame, buffer, 4, 8);
            const unwanted = try gpu.startReadBuffer(&frame, buffer, 0, 4);
            var read_texels: [texels.len]u8 = undefined;
            var read_bytes: [8]u8 = undefined;
            try testing.expect(!try gpu.finishRead(from_texture, &read_texels));
            try gpu.endFrame();
            try gpu.cancelRead(unwanted);
            var has_texels = false;
            var has_bytes = false;
            for (0..1000) |_| {
                _ = try gpu.beginFrame();
                if (!has_texels) has_texels = try gpu.finishRead(from_texture, &read_texels);
                if (!has_bytes) has_bytes = try gpu.finishRead(from_buffer, &read_bytes);
                try gpu.endFrame();
                if (has_texels and has_bytes) break;
            } else return error.NeverArrived;
            try testing.expectEqualSlices(u8, &texels, &read_texels);
            try testing.expectEqualSlices(u8, texels[4..12], &read_bytes);
        }
    }.run);
}

test "upload memory comes back, frame after frame" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const count = 64;
            const kept = try gpu.createBuffer(.{ .size = count * @sizeOf([64]u32) });
            // Many times around the ring, with sizes that never fit its end.
            for (0..4 * count) |i| {
                var frame = try gpu.beginFrame();
                const filler = try gpu.alloc(u32, 1000 + 777 * (i % 7));
                @memset(filler.items, 0xffffffff);
                const slice = try gpu.alloc(u32, 64);
                @memset(slice.items, @intCast(i));
                try frame.copyBuffer(slice.buffer, slice.offset, kept, i % count * @sizeOf([64]u32), @sizeOf([64]u32));
                try gpu.endFrame();
            }
            var numbers: [count][64]u32 = undefined;
            try gpu.readBuffer(kept, 0, std.mem.asBytes(&numbers));
            for (numbers, 3 * count..) |block, i| for (block) |number| try testing.expectEqual(i, number);

            // Too much for the ring is an error, and the next frame works again. Contents find room by themselves.
            _ = try gpu.beginFrame();
            try testing.expectError(error.UploadRingFull, gpu.alloc(u8, upload_size + 1));
            try gpu.endFrame();
            const large = try testing.allocator.alloc(u8, 3 * upload_size);
            defer testing.allocator.free(large);
            for (large, 0..) |*byte, i| byte.* = @truncate(i *% 31);
            const buffer = try gpu.createBuffer(.{ .contents = large });
            const read = try testing.allocator.alloc(u8, large.len);
            defer testing.allocator.free(read);
            try gpu.readBuffer(buffer, 0, read);
            try testing.expectEqualSlices(u8, large, read);
        }
    }.run);
}

test "what frames in flight use may be destroyed, and its handle goes stale" {
    try onEach(null, struct {
        fn run(gpu: anytype) !void {
            const canvas: Canvas(@TypeOf(gpu.*)) = try .init(gpu);
            const pipeline = try canvas.pipeline(.triangle_strip, plain);
            for (0..20) |i| {
                const color: [4]f32 = if (i % 2 == 0) .{ 1, 0, 0, 1 } else .{ 0, 0, 1, 1 };
                const buffer = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&Rect{ .area = .{ 0, 0, 8, 8 }, .color = color }) });
                const group = try gpu.createBindGroup(.{ .layout = canvas.rect_layout, .entries = &.{.{ .buffer = .{ .buffer = buffer } }} });
                var frame = try gpu.beginFrame();
                var pass = try frame.renderPass(.{ .colors = &.{.{ .texture = canvas.target }} });
                try pass.setPipeline(pipeline);
                try pass.setBindGroup(0, group, &.{});
                try pass.setBindGroup(1, canvas.tint, &.{0});
                pass.draw(.{ .vertices = 4 });
                pass.end();
                try gpu.destroy(group);
                try gpu.destroy(buffer);
                try testing.expectError(error.StaleHandle, gpu.destroy(buffer));
                try gpu.endFrame();
            }
            try canvas.expect(&.{.{ .{ 4, 4 }, blue }});
        }
    }.run);
}

test "any texture from the table, by index" {
    try onEach(.texture_table, struct {
        fn run(gpu: anytype) !void {
            const table = gpu.textureTable();
            var wanted: [3]zender.modern.texture_table.TextureIndex = .{ .missing, .missing, .missing };
            for (wanted[1..], [_][4]u8{ green, blue }) |*index, texel| {
                index.* = try gpu.textureIndex(try gpu.createTexture(.{ .format = .rgba8_unorm, .width = 1, .contents = &texel }));
            }
            const indices = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&wanted) });
            const texels = try gpu.createBuffer(.{ .size = wanted.len * @sizeOf([4]f32) });
            const layout = try gpu.createBindGroupLayout(.{ .entries = &.{ .{ .storage = .{} }, .{ .writable_storage = .{} } } });
            const group = try gpu.createBindGroup(.{ .layout = layout, .entries = &.{ .{ .buffer = .{ .buffer = indices } }, .{ .buffer = .{ .buffer = texels } } } });
            const pipeline = try gpu.createComputePipeline(.{ .shader = shaders.table, .bind_group_layouts = &.{ layout, table.layout } });

            var frame = try gpu.beginFrame();
            var pass = frame.computePass("table");
            try pass.setPipeline(pipeline);
            try pass.setBindGroup(0, group, &.{});
            try pass.setBindGroup(1, table.group, &.{});
            pass.dispatch(.{ .x = wanted.len });
            pass.end();
            try gpu.endFrame();
            var result: [wanted.len][4]f32 = undefined;
            try gpu.readBuffer(texels, 0, std.mem.asBytes(&result));
            try testing.expectEqual([3][4]f32{ .{ 1, 0, 1, 1 }, .{ 0, 1, 0, 1 }, .{ 0, 0, 1, 1 } }, result);
        }
    }.run);
}

test "a mesh shader draws" {
    try onEach(.mesh_shaders, struct {
        fn run(gpu: anytype) !void {
            const canvas: Canvas(@TypeOf(gpu.*)) = try .init(gpu);
            const pipeline = try gpu.createMeshPipeline(.{ .shader = shaders.mesh, .raster = .{ .colors = plain.colors, .cull = .none } });
            const arguments = try gpu.createBuffer(.{ .contents = std.mem.asBytes(&zender.command.indirect.DispatchArgs{ .x = 1 }) });
            for ([_]bool{ false, true }) |is_indirect| {
                var frame = try gpu.beginFrame();
                var pass = try frame.renderPass(.{ .colors = &.{.{ .texture = canvas.target }} });
                try pass.setPipeline(pipeline);
                if (is_indirect) try pass.drawIndirect(.mesh_tasks, .{ .arguments = arguments }) else pass.drawMeshTasks(.{ .x = 1 });
                pass.end();
                try gpu.endFrame();
                try canvas.expect(&.{ .{ .{ 0, 0 }, red }, .{ .{ 7, 7 }, red } });
            }
        }
    }.run);
}

test "rays find the instances of a scene" {
    try onEach(.ray_queries, struct {
        fn run(gpu: anytype) !void {
            const ray_query = zender.modern.ray_query;
            const positions = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&[_][3]f32{ .{ -0.5, -0.5, 0 }, .{ 0.5, -0.5, 0 }, .{ 0, 0.5, 0 } }) });
            const indices = try gpu.createBuffer(.{ .contents = std.mem.sliceAsBytes(&[_]u32{ 0, 1, 2 }) });
            const mesh = try gpu.createMeshAcceleration(.{ .positions = positions, .vertex_count = 3, .indices = indices, .triangle_count = 1 });
            const scene = try gpu.createSceneAcceleration(2);
            const hits = try gpu.createBuffer(.{ .size = 3 * @sizeOf([2]f32) });
            const layout = try gpu.createBindGroupLayout(.{ .entries = &.{ .acceleration, .{ .writable_storage = .{} } } });
            const group = try gpu.createBindGroup(.{ .layout = layout, .entries = &.{ .{ .acceleration = scene }, .{ .buffer = .{ .buffer = hits } } } });
            const pipeline = try gpu.createComputePipeline(.{ .shader = shaders.rays, .bind_group_layouts = &.{layout} });

            var frame = try gpu.beginFrame();
            // In front of the first ray at a distance of 5, and of the second at 7.
            const instances = try gpu.alloc(ray_query.Instance, 2);
            for (instances.items, 0..) |*instance, i| {
                const at: f32 = @floatFromInt(2 * i);
                instance.* = .{
                    .transform = .{ .{ 1, 0, 0, at }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, at } },
                    .index_and_mask = .{ .index = @intCast(i + 10) },
                    .mesh = try gpu.accelerationAddress(mesh),
                };
            }
            try frame.buildScene(scene, instances.buffer, instances.offset, 2);
            var pass = frame.computePass("rays");
            try pass.setPipeline(pipeline);
            try pass.setBindGroup(0, group, &.{});
            pass.dispatch(.{ .x = 3 });
            pass.end();
            try gpu.endFrame();
            var result: [3][2]f32 = undefined;
            try gpu.readBuffer(hits, 0, std.mem.asBytes(&result));
            try testing.expectEqual([3][2]f32{ .{ 5, 10 }, .{ 7, 11 }, .{ -1, -1 } }, result);
        }
    }.run);
}
