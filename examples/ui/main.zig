//! Every widget of zui in one window that draws its own frame. `zig build run-ui -- Inter.ttf` uses that font.

const std = @import("std");
const zender = @import("zender");
const zui = @import("zui");
const aura3d = @import("aura3d");
const common = @import("common");

const host = aura3d.host;
const widgets = zui.widgets;

pub fn main(init: std.process.Init) !void {
    try host.run(Demo, init, .{ .window = .{ .title = "Aura3D: ui", .is_decorated = false } });
}

const themes = [_][]const u8{ "Dark", "Light" };

const Demo = struct {
    state: *State,

    pub fn init(context: *host.Context) !Demo {
        // On the heap: the widgets' signals point to it.
        const state = try context.allocator.create(State);
        errdefer context.allocator.destroy(state);
        state.font = .builtin;
        if (context.args.len > 1) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(context.io, context.args[1], context.allocator, .unlimited);
            defer context.allocator.free(bytes);
            state.font = try .init(context.allocator, bytes);
        }
        var checkers = try aura3d.Image.checkerboard(context.allocator, 64, 8, .{ 40, 44, 52, 255 }, .{ 220, 160, 60, 255 });
        defer checkers.deinit(context.allocator);
        state.texture = try checkers.upload(context.gpu, .{ .role = .color, .label = "checkers" });
        state.interface = try .create(context, .{ .font = &state.font });
        try state.build();
        return .{ .state = state };
    }

    pub fn deinit(self: *Demo, context: *host.Context) void {
        self.state.interface.destroy(context);
        context.gpu.destroy(self.state.texture) catch {};
        self.state.font.deinit(context.allocator);
        context.allocator.destroy(self.state);
    }

    pub fn update(self: *Demo, context: *host.Context) !void {
        try self.state.interface.update(context);
    }

    pub fn render(self: *Demo, context: *host.Context, encoder: *host.Gpu.Encoder, target: zender.Handle(.texture)) !void {
        var pass = try encoder.renderPass(.{
            .colors = &.{.{ .texture = target, .load = .{ .clear = .{ 0.01, 0.012, 0.016, 1 } } }},
            .label = "ui",
        });
        defer pass.end();
        try self.state.interface.draw(context, &pass);
    }
};

const State = struct {
    interface: *common.Interface,
    font: zui.text.Font,
    texture: zender.Handle(.texture),
    clicks: u32,
    status: *widgets.Label,
    progress: *widgets.ProgressBar,
    menu_button: *widgets.Button,

    fn build(self: *State) !void {
        self.clicks = 0;
        const root = try self.interface.ui.setContent(widgets.Box, .{ .part = .panel });
        try self.interface.decorate(try root.widget.add(widgets.WindowFrame, .{ .title = "Aura3D: every widget" }));
        const tabs = try root.widget.add(widgets.TabView, .{});
        tabs.widget.layout().* = .{ .height = .{ .fill = 1 }, .margin = .all(8) };
        try self.buildControls(try tabs.addTab("Controls"));
        try buildLists(try tabs.addTab("Lists"));
        self.status = try root.widget.add(widgets.Label, .{ .text = "Ready" });
        self.status.widget.layout().margin = .symmetric(12, 4);
    }

    fn buildControls(self: *State, page: *widgets.Box) !void {
        page.widget.layout().padding = .all(12);
        page.edit().gap = 10;
        const form = try page.widget.add(widgets.Grid, .{ .columns = &.{ .auto, .{ .fill = 1 } }, .gap = 8 });
        const names = [_][]const u8{ "Name", "Password", "Volume", "Theme", "Options", "Quality", "Progress" };
        for (names, 0..) |name, row| {
            const label = try form.widget.add(widgets.Label, .{ .text = name });
            label.widget.layout().cell = .{ .row = @intCast(row) };
        }
        const name = try addField(form, 0, widgets.TextField, .{ .placeholder = "Who are you?" });
        _ = try name.submitted.connect(name, greet);
        _ = try addField(form, 1, widgets.TextField, .{ .text = "secret", .is_password = true });
        const volume = try addField(form, 2, widgets.Slider, .{ .value = 0.4 });
        _ = try volume.value.changed.connect(self, setVolume);
        const theme = try addField(form, 3, widgets.Dropdown, .{ .items = &themes, .selected = 0 });
        _ = try theme.selected.changed.connect(self, setTheme);
        const options = try addField(form, 4, widgets.Box, .{ .axis = .horizontal, .gap = 16 });
        _ = try options.widget.add(widgets.CheckBox, .{ .text = "Shadows", .checked = true });
        _ = try options.widget.add(widgets.CheckBox, .{ .text = "Bloom" });
        (try options.widget.add(widgets.CheckBox, .{ .text = "Ray tracing" })).widget.setEnabled(false);
        _ = try addField(form, 5, widgets.RadioGroup, .{ .items = &.{ "Low", "Medium", "High" }, .selected = 1 });
        self.progress = try addField(form, 6, widgets.ProgressBar, .{ .value = 0.4 });
        self.progress.widget.layout().vertical = .center;

        _ = try page.widget.add(widgets.Separator, .{});
        const buttons = try page.widget.add(widgets.Box, .{ .axis = .horizontal, .gap = 8 });
        const click = try buttons.widget.add(widgets.Button, .{ .text = "Click me" });
        _ = try click.clicked.connect(self, countClick);
        self.menu_button = try buttons.widget.add(widgets.Button, .{ .text = "Menu" });
        _ = try self.menu_button.clicked.connect(self, openMenu);
        const dialog = try buttons.widget.add(widgets.Button, .{ .text = "Dialog" });
        _ = try dialog.clicked.connect(self, openDialog);

        const picture = try page.widget.add(widgets.Stack, .{});
        picture.widget.layout().* = .{ .width = .{ .px = 96 }, .height = .{ .px = 96 }, .horizontal = .start };
        _ = try picture.widget.add(widgets.Image, .{
            .texture = common.Painter.image(self.texture),
            .size = .{ .width = 64, .height = 64 },
            .tint = .{ .radii = .all(12) },
            .name = "A checkerboard",
        });
        _ = try picture.widget.add(widgets.Label, .{ .text = "64 px", .alignment = .center });
    }

    fn addField(form: *widgets.Grid, row: u16, comptime W: type, options: W.Options) !*W {
        const field = try form.widget.add(W, options);
        field.widget.layout().cell = .{ .row = row, .column = 1 };
        return field;
    }

    fn buildLists(page: *widgets.Box) !void {
        page.edit().axis = .horizontal;
        page.widget.layout().padding = .all(12);
        const scroll = try page.widget.add(widgets.ScrollView, .{});
        scroll.widget.layout().width = .{ .fill = 1 };
        const rows = try scroll.widget.add(widgets.Box, .{});
        for (0..60) |i| {
            var text: [32]u8 = undefined;
            const row = try rows.widget.add(widgets.Selectable, .{
                .text = std.fmt.bufPrint(&text, "Row {d}", .{i}) catch unreachable, // two digits
                .detail = if (i % 7 == 0) "every seventh" else "",
            });
            _ = try row.activated.connect(rows, selectRow);
        }
        const side = try page.widget.add(widgets.Box, .{ .gap = 8 });
        side.widget.layout().* = .{ .width = .{ .fill = 1 }, .margin = .symmetric(12, 0) };
        const about = try side.widget.add(widgets.Disclosure, .{ .title = "About", .is_expanded = true });
        _ = try about.content.widget.add(widgets.Label, .{
            .text = "This paragraph wraps where its column ends, and is measured again when the window changes its size.",
            .wraps = true,
        });
        const tree = try side.widget.add(widgets.Disclosure, .{ .title = "Scene", .part = .tree_node, .is_expanded = true });
        const camera = try tree.content.widget.add(widgets.Disclosure, .{ .title = "Camera", .part = .tree_node });
        const lights = try tree.content.widget.add(widgets.Disclosure, .{ .title = "Lights", .part = .tree_node });
        _ = try lights.content.widget.add(widgets.Disclosure, .{ .title = "Sun", .part = .tree_node });
        camera.setSelected(true);
    }

    fn say(self: *State, comptime format: []const u8, args: anytype) void {
        self.status.print(format, args) catch {}; // the old text stays
    }

    fn greet(name: *widgets.TextField) void {
        name.setText("Hello!") catch {}; // the old text stays
    }

    fn countClick(self: *State) void {
        self.clicks += 1;
        self.say("Clicked {d} times", .{self.clicks});
    }

    fn setVolume(self: *State, volume: f32) void {
        self.progress.set(volume);
        self.say("Volume {d:.2}", .{volume});
    }

    fn setTheme(self: *State, selected: ?usize) void {
        self.interface.ui.setTheme(.init(if (selected == 1) .light else .dark));
    }

    fn selectRow(rows: *widgets.Box, chosen: *widgets.Selectable) void {
        var i: usize = 0;
        while (rows.widget.childAt(i)) |row| : (i += 1) row.as(widgets.Selectable).setSelected(row.as(widgets.Selectable) == chosen);
    }

    fn openMenu(self: *State) void {
        self.fillMenu() catch {}; // no memory for a menu: the next click tries again
    }

    fn fillMenu(self: *State) !void {
        const button = &self.menu_button.widget;
        const menu = try self.interface.ui.overlay.open(&self.interface.ui, widgets.Menu, .{}, .{ .anchor = button.bounds, .owner = button });
        _ = try (try menu.addItem("New", "Ctrl+N")).activated.connect(self, choose);
        _ = try (try menu.addItem("Open...", "Ctrl+O")).activated.connect(self, choose);
        _ = try menu.addSubmenu("Recent", self, fillRecent);
        try menu.addSeparator();
        _ = try (try menu.addItem("Quit", "")).activated.connect(self, choose);
    }

    fn fillRecent(self: *State, menu: *widgets.Menu) void {
        for ([_][]const u8{ "castle.glb", "forest.glb" }) |name| {
            const item = menu.addItem(name, "") catch return;
            _ = item.activated.connect(self, choose) catch return;
        }
    }

    fn choose(self: *State, item: *widgets.Selectable) void {
        self.say("Chose {s}", .{item.label.text});
    }

    fn openDialog(self: *State) void {
        const ui = &self.interface.ui;
        const box = ui.overlay.open(ui, widgets.Box, .{ .part = .popup, .gap = 12 }, .{ .placement = .center, .is_modal = true }) catch return;
        box.widget.layout().padding = .all(16);
        _ = box.widget.add(widgets.Label, .{ .text = "Nothing behind this can be used until it closes." }) catch return;
        const button = box.widget.add(widgets.Button, .{ .text = "Close" }) catch return;
        _ = button.clicked.connect(&box.widget, zui.Widget.remove) catch return;
    }
};
