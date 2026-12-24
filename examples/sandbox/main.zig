//! Everything together: a lit scene, a panel of widgets that changes it, and sound in 3D. Spawn crates and orbs, fly
//! around with WASD and the right mouse button, and hear the glowing orb hum from where it is. `F1` hides the panel.

const std = @import("std");
const zender = @import("zender");
const zound = @import("zound");
const Speaker = @import("zound_sdl3");
const zui = @import("zui");
const aura3d = @import("aura3d");
const common = @import("common");
const shaders = @import("shaders");

const host = aura3d.host;
const math = aura3d.math;
const widgets = zui.widgets;
const Handle = zender.Handle;

pub fn main(init: std.process.Init) !void {
    try host.run(Example, init, .{ .window = .{ .title = "Aura3D: sandbox" } });
}

const Example = struct {
    /// On the heap: the interface and the audio device point into it.
    sandbox: *Sandbox,

    pub fn init(context: *host.Context) !Example {
        const sandbox = try context.allocator.create(Sandbox);
        errdefer context.allocator.destroy(sandbox);
        try sandbox.open(context);
        return .{ .sandbox = sandbox };
    }

    pub fn deinit(self: *Example, context: *host.Context) void {
        self.sandbox.close(context);
        context.allocator.destroy(self.sandbox);
    }

    pub fn update(self: *Example, context: *host.Context) !void {
        try self.sandbox.update(context);
    }

    pub fn render(self: *Example, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        try self.sandbox.render(context, encoder, target);
    }
};

const Object = struct { shape: common.Lit.Shape, material: usize, position: math.Vec3, size: f32, turns: f32 = 0 };

const max_objects = 48;
const orb_position: math.Vec3 = .{ 0, 1.2, -2 };
const start_position: math.Vec3 = .{ 0, 2.2, 6 };

const Sandbox = struct {
    lit: common.Lit,
    batch: common.Batch,
    pipeline: Handle(.graphics_pipeline),
    crate: Handle(.texture),
    /// Floor, crate, orb, and the orb that glows.
    materials: [4]common.Material,
    camera: aura3d.Camera,
    fly: host.FlyCamera,
    objects: std.ArrayList(Object),
    allocator: std.mem.Allocator,

    interface: *common.Interface,
    panel: *widgets.Box,
    count: *widgets.Label,
    sun: *widgets.Slider,
    ambient: *widgets.Slider,
    spin: *widgets.CheckBox,

    mixer: zound.Mixer,
    /// Null on a machine without sound, where everything else still works.
    speaker: ?Speaker,
    blip: zound.Mixer.ClipHandle,

    fn open(self: *Sandbox, context: *host.Context) !void {
        const gpu = context.gpu;
        const allocator = context.allocator;
        self.allocator = allocator;
        self.lit = try .init(gpu, allocator, &.{});
        self.batch = .init(allocator);
        self.pipeline = try self.lit.createPipeline(gpu, shaders.pbr, gpu.surfaceFormat(), .static);
        var image = try aura3d.Image.decode(allocator, @embedFile("crate.png"));
        defer image.deinit(allocator);
        self.crate = try image.upload(gpu, .{ .role = .color, .label = "crate" });
        self.materials = .{
            try self.lit.materials.create(gpu, .{ .base_color = .{ 0.3, 0.32, 0.36, 1 }, .roughness = 0.9 }, .{}),
            try self.lit.materials.create(gpu, .{ .roughness = 0.7 }, .{ .base_color = self.crate }),
            try self.lit.materials.create(gpu, .{ .base_color = .{ 0.9, 0.6, 0.3, 1 }, .roughness = 0.25, .metallic = 0.9 }, .{}),
            try self.lit.materials.create(gpu, .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 0.3, 0.8, 1.6 } }, .{}),
        };
        self.camera = .perspective(.{ .aspect = context.aspect() });
        self.resetCamera();
        self.objects = try .initCapacity(allocator, max_objects);
        for (0..3) |_| self.spawn(.cube);
        for (0..2) |_| self.spawn(.sphere);

        try self.openAudio();
        self.interface = try .create(context, .{});
        try self.buildPanel();
        self.showCount();
    }

    fn close(self: *Sandbox, context: *host.Context) void {
        const gpu = context.gpu;
        if (self.speaker) |*speaker| speaker.close();
        self.mixer.deinit();
        self.interface.destroy(context);
        self.objects.deinit(self.allocator);
        for (&self.materials) |*material| material.deinit(gpu);
        gpu.destroy(self.crate) catch {}; // the app ends
        gpu.destroy(self.pipeline) catch {}; // the app ends
        self.batch.deinit();
        self.lit.deinit(gpu);
    }

    fn update(self: *Sandbox, context: *host.Context) !void {
        self.camera.setAspect(context.aspect());
        self.fly.update(&self.camera, context);
        if (context.input.wasPressed(.f1)) {
            const panel = &self.panel.widget;
            panel.setVisibility(if (panel.visibility == .visible) .hidden else .visible);
        }
        try self.interface.update(context);
        if (self.spin.checked.value) for (self.objects.items) |*object| {
            object.turns += context.dt * 0.6;
        };
        self.mixer.setListener(.{ .position = self.camera.position, .forward = self.camera.forward(), .up = self.camera.up });
        self.mixer.update();
    }

    fn render(self: *Sandbox, context: *host.Context, encoder: *host.Gpu.Encoder, target: Handle(.texture)) !void {
        const gpu = context.gpu;
        const lighting: common.Lighting = .init(&.{
            .directional(.{ -0.4, -1, -0.5 }, .{ 1, 0.96, 0.9 }, self.sun.value.value),
            .point(orb_position, 9, .{ 0.2, 0.55, 1 }, 8),
            .ambient(.{ 0.6, 0.7, 1 }, self.ambient.value.value),
        });
        {
            var pass = try encoder.renderPass(.{
                .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.02, 0.025, 0.035, 1 } } }},
                .depth = .{ .texture = try self.lit.depth.fit(gpu, context.size) },
                .label = "scene",
            });
            defer pass.end();
            try pass.setPipeline(self.pipeline);
            try self.lit.begin(gpu, &pass, &self.camera, &lighting, &.{}, &.{});
            self.batch.clear();
            try self.addShape(.plane, 0, .scaling(.{ 40, 1, 40 }));
            try self.addShape(.sphere, 3, .trs(orb_position, .identity, @splat(0.6)));
            for (self.objects.items) |object| {
                const spin: math.Quat = .fromAxisAngle(.{ 0, 1, 0 }, object.turns);
                try self.addShape(object.shape, object.material, .trs(object.position, spin, @splat(object.size)));
            }
            try self.batch.place(gpu, &self.lit, self.camera.frustum());
            try self.batch.draw(&pass, &self.lit);
        }
        // On its own, without the scene's depth.
        var pass = try encoder.renderPass(.{ .colors = &.{.{ .texture = target, .load = .keep }}, .label = "interface" });
        defer pass.end();
        try self.interface.draw(context, &pass);
    }

    fn addShape(self: *Sandbox, shape: common.Lit.Shape, material: usize, model: math.Mat4) !void {
        try self.batch.add(self.lit.shapes.getPtrConst(shape), &self.materials[material], model);
    }

    fn openAudio(self: *Sandbox) !void {
        const gpa = self.allocator;
        const format = Speaker.preferredFormat();
        self.mixer = try .init(gpa, .{ .sample_rate = format.sample_rate, .channels = format.channels });
        errdefer self.mixer.deinit();
        self.speaker = @as(Speaker, undefined);
        self.speaker.?.open(gpa, &self.mixer) catch |err| {
            std.log.scoped(.sandbox).warn("no sound: {t}", .{err});
            self.speaker = null;
        };
        self.blip = try self.mixer.addClip(try .decode(gpa, @embedFile("blip.wav")));
        const hum = try self.mixer.addClip(try .decode(gpa, @embedFile("orb_hum.wav")));
        _ = self.mixer.play(.{ .clip = hum, .loop = true, .spatial = true, .position = orb_position, .max_distance = 15 });
        const music = try self.mixer.addStream(try zound.Stream.vorbisSource(gpa, @embedFile("music.ogg")), .{});
        _ = self.mixer.play(.{ .clip = music, .loop = true, .gain = 0.2 });
    }

    fn buildPanel(self: *Sandbox) !void {
        const root = try self.interface.ui.setContent(widgets.Stack, .{});
        self.panel = try root.widget.add(widgets.Box, .{ .part = .panel, .gap = 8 });
        self.panel.widget.layout().* = .{ .width = .{ .px = 240 }, .horizontal = .start, .padding = .all(12) };

        const scene = try self.addCard("Scene");
        self.sun = try addSlider(scene, "Sun", 3, 2);
        self.ambient = try addSlider(scene, "Ambient", 1, 0.15);
        self.spin = try scene.widget.add(widgets.CheckBox, .{ .text = "Spin objects", .checked = true });
        _ = try (try scene.widget.add(widgets.Button, .{ .text = "Reset camera" })).clicked.connect(self, resetCamera);

        const objects = try self.addCard("Objects");
        self.count = try objects.widget.add(widgets.Label, .{});
        const row = try objects.widget.add(widgets.Box, .{ .axis = .horizontal, .gap = 6 });
        inline for (.{ .{ "+ Crate", spawnCrate }, .{ "+ Orb", spawnOrb }, .{ "Remove", removeLast } }) |entry| {
            const button = try row.widget.add(widgets.Button, .{ .text = entry[0] });
            button.widget.layout().width = .{ .fill = 1 };
            _ = try button.clicked.connect(self, entry[1]);
        }

        const sound = try self.addCard("Sound");
        const volume = try addSlider(sound, "Volume", 1, 1);
        _ = try volume.value.changed.connect(self, setVolume);
    }

    fn addCard(self: *Sandbox, title: []const u8) !*widgets.Box {
        const card = try self.panel.widget.add(widgets.Disclosure, .{ .title = title, .is_expanded = true });
        card.content.edit().gap = 6;
        card.content.widget.layout().padding = .all(6);
        return card.content;
    }

    fn addSlider(card: *widgets.Box, name: []const u8, max: f32, value: f32) !*widgets.Slider {
        _ = try card.widget.add(widgets.Label, .{ .text = name });
        return card.widget.add(widgets.Slider, .{ .max = max, .value = value, .name = name });
    }

    fn resetCamera(self: *Sandbox) void {
        self.camera.setPosition(start_position);
        self.camera.lookAt(.{ 0, 0.8, -2 });
        self.fly = .init(&self.camera);
    }

    fn setVolume(self: *Sandbox, volume: f32) void {
        self.mixer.setMasterVolume(volume);
    }

    fn spawnCrate(self: *Sandbox) void {
        self.spawn(.cube);
        self.announce();
    }

    fn spawnOrb(self: *Sandbox) void {
        self.spawn(.sphere);
        self.announce();
    }

    fn removeLast(self: *Sandbox) void {
        _ = self.objects.pop();
        self.announce();
    }

    fn announce(self: *Sandbox) void {
        _ = self.mixer.play(.{ .clip = self.blip, .gain = 0.8 });
        self.showCount();
    }

    fn showCount(self: *Sandbox) void {
        self.count.print("{d} / {d} spawned", .{ self.objects.items.len, max_objects }) catch {}; // the old text stays
    }

    /// On a spiral of golden angles, where no two land on each other however many there are.
    fn spawn(self: *Sandbox, shape: common.Lit.Shape) void {
        if (self.objects.items.len == max_objects) return;
        const index: f32 = @floatFromInt(self.objects.items.len);
        const angle = index * 2.399963;
        const radius = 1.4 * @sqrt(index + 1);
        const size: f32 = if (shape == .cube) 0.9 else 0.8;
        self.objects.appendAssumeCapacity(.{
            .shape = shape,
            .material = if (shape == .cube) 1 else 2,
            .position = .{ radius * @cos(angle), size / 2, -2 + radius * @sin(angle) },
            .size = size,
        });
    }
};
