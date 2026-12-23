//! A zui interface in the app host's window: takes the events first, drives cursor, text input and clipboard, and draws itself.
//! What it uses does not reach `Context.input`, so typing a name does not walk the camera.
//!
//! ```zig
//! const interface: *common.Interface = try .create(context, .{});
//! defer interface.destroy(context);
//! const panel = try interface.ui.setContent(zui.widgets.Box, .{ .part = .panel });
//! // each frame, in `update`, and then in the last pass over the window's image:
//! try interface.update(context);
//! try interface.draw(context, &pass);
//! ```

const Interface = @This();

const std = @import("std");
const zui = @import("zui");
const host = @import("aura3d").host;
const Painter = @import("Painter.zig");

const sdl = host.sdl;
const Context = host.Context;
const Gpu = host.Gpu;
const Input = host.Input;
const Window = host.Window;
const Region = zui.widgets.WindowFrame.Region;

allocator: std.mem.Allocator,
glyphs: zui.text.GlyphCache,
ui: zui.Ui,
painter: Painter,
window: *Window,
frame: ?*zui.widgets.WindowFrame = null,
cursors: std.EnumArray(zui.event.Cursor, ?*sdl.SDL_Cursor) = .initFill(null),
/// On top of the display's own scale. `Primary` with plus, minus and 0 changes it.
zoom: f32 = 1,
shown: zui.Ui.Output = .{ .cursor = .default, .text_input = null },
/// From an event, for `update` to return.
failure: ?std.mem.Allocator.Error = null,

/// How the interface looks.
pub const Options = struct {
    /// Must outlive the interface.
    font: *const zui.text.Font = &.builtin,
    theme: zui.Theme = .init(.dark),
};

/// One per window. On the heap, because widgets point to it.
pub fn create(context: *Context, options: Options) !*Interface {
    const self = try context.allocator.create(Interface);
    errdefer context.allocator.destroy(self);
    var glyphs: zui.text.GlyphCache = try .init(context.allocator);
    errdefer glyphs.deinit();
    self.* = .{
        .allocator = context.allocator,
        .glyphs = glyphs,
        .ui = .init(context.allocator, .{
            .font = options.font,
            .glyphs = &self.glyphs,
            .theme = options.theme,
            .clipboard = .{ .context = self, .read = readClipboard, .write = writeClipboard },
        }),
        .painter = try .init(context.gpu, context.allocator, context.gpu.surfaceFormat()),
        .window = context.window,
    };
    errdefer self.painter.deinit(context.gpu);
    errdefer self.ui.deinit();
    try self.ui.addShortcut(.parse("Primary+Equal"), self, zoomIn);
    try self.ui.addShortcut(.parse("Primary+Minus"), self, zoomOut);
    try self.ui.addShortcut(.parse("Primary+0"), self, resetZoom);
    context.window.filter = .{ .context = self, .takes = takes };
    return self;
}

/// With its widgets. Before the window goes.
pub fn destroy(self: *Interface, context: *Context) void {
    context.window.filter = null;
    if (self.frame != null) _ = sdl.SDL_SetWindowHitTest(self.window.handle, null, null);
    for (self.cursors.values) |cursor| if (cursor) |made| sdl.SDL_DestroyCursor(made);
    self.ui.deinit();
    self.painter.deinit(context.gpu);
    self.glyphs.deinit();
    self.allocator.destroy(self);
}

/// Lets `frame` move, resize and close a window made with `is_decorated = false`.
pub fn decorate(self: *Interface, frame: *zui.widgets.WindowFrame) !void {
    self.frame = frame;
    _ = try frame.minimize.clicked.connect(self, minimize);
    _ = try frame.maximize.clicked.connect(self, toggleMaximized);
    _ = try frame.close.clicked.connect(self, close);
    _ = sdl.SDL_SetWindowHitTest(self.window.handle, hitTest, self);
}

/// Once a frame: animations, layout, cursor and text input.
pub fn update(self: *Interface, context: *Context) !void {
    if (self.failure) |failure| return failure;
    self.ui.resize(context.size[0], context.size[1], self.window.scale() * self.zoom);
    try self.ui.update(context.dt);

    const wanted = self.ui.output();
    if (wanted.cursor != self.shown.cursor) {
        const cursor = self.cursors.getPtr(wanted.cursor);
        if (cursor.* == null) cursor.* = sdl.SDL_CreateSystemCursor(switch (wanted.cursor) {
            .default => sdl.SDL_SYSTEM_CURSOR_DEFAULT,
            .pointer => sdl.SDL_SYSTEM_CURSOR_POINTER,
            .text => sdl.SDL_SYSTEM_CURSOR_TEXT,
            .grabbing => sdl.SDL_SYSTEM_CURSOR_MOVE,
            .resize_horizontal => sdl.SDL_SYSTEM_CURSOR_EW_RESIZE,
            .resize_vertical => sdl.SDL_SYSTEM_CURSOR_NS_RESIZE,
            .resize_down => sdl.SDL_SYSTEM_CURSOR_NWSE_RESIZE,
            .resize_up => sdl.SDL_SYSTEM_CURSOR_NESW_RESIZE,
        });
        if (cursor.*) |made| _ = sdl.SDL_SetCursor(made);
    }
    if (!std.meta.eql(wanted.text_input, self.shown.text_input)) {
        if (wanted.text_input) |area| {
            // SDL counts in points, and opens the keyboard or the input method's window next to this.
            const points = area.scale(1 / self.window.scale()).round();
            const rect: sdl.SDL_Rect = .{
                .x = @intFromFloat(points.min.x),
                .y = @intFromFloat(points.min.y),
                .w = @intFromFloat(@max(1, points.size().width)),
                .h = @intFromFloat(points.size().height),
            };
            _ = sdl.SDL_SetTextInputArea(self.window.handle, &rect, 0);
            if (self.shown.text_input == null) _ = sdl.SDL_StartTextInput(self.window.handle);
        } else _ = sdl.SDL_StopTextInput(self.window.handle);
    }
    self.shown = wanted;
}

/// Into an open pass on the window's image.
pub fn draw(self: *Interface, context: *Context, pass: *Gpu.RenderPass) !void {
    try self.painter.draw(context.gpu, pass, try self.ui.paint(), context.size);
}

/// For `Window.poll`: whether the interface used the event.
fn takes(context: *anyopaque, event: *const sdl.SDL_Event) bool {
    const self: *Interface = @ptrCast(@alignCast(context));
    if (self.mouseOfFinger(event)) |position| return self.ui.widgetAt(position) != null;
    const translated = self.translate(event) orelse return false;
    return self.ui.handle(translated) catch |err| {
        self.failure = err;
        return true;
    };
}

fn translate(self: *const Interface, event: *const sdl.SDL_Event) ?zui.Event {
    switch (event.type) {
        sdl.SDL_EVENT_MOUSE_MOTION => {
            // A captured mouse looks around: it is nowhere in the interface.
            if (sdl.SDL_GetWindowRelativeMouseMode(self.window.handle)) return .pointer_leave;
            return .{ .pointer_move = .{ .position = self.pixels(event.motion.x, event.motion.y), .time_ns = event.motion.timestamp } };
        },
        sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => {
            const at: zui.event.Pointer = .{
                .position = self.pixels(event.button.x, event.button.y),
                .time_ns = event.button.timestamp,
                .button = switch (event.button.button) {
                    sdl.SDL_BUTTON_LEFT => .left,
                    sdl.SDL_BUTTON_RIGHT => .right,
                    sdl.SDL_BUTTON_MIDDLE => .middle,
                    else => return null,
                },
                .modifiers = modifiersOf(sdl.SDL_GetModState()),
            };
            return if (event.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN) .{ .pointer_down = at } else .{ .pointer_up = at };
        },
        sdl.SDL_EVENT_FINGER_DOWN, sdl.SDL_EVENT_FINGER_MOTION, sdl.SDL_EVENT_FINGER_UP, sdl.SDL_EVENT_FINGER_CANCELED => {
            // Fingers come as a share of the window.
            const size = self.window.pixelSize();
            const at: zui.event.Pointer = .{
                .position = .{ .x = event.tfinger.x * @as(f32, @floatFromInt(size[0])), .y = event.tfinger.y * @as(f32, @floatFromInt(size[1])) },
                .time_ns = event.tfinger.timestamp,
                .kind = .touch,
                .id = event.tfinger.fingerID,
            };
            return switch (event.type) {
                sdl.SDL_EVENT_FINGER_DOWN => .{ .pointer_down = at },
                sdl.SDL_EVENT_FINGER_MOTION => .{ .pointer_move = at },
                sdl.SDL_EVENT_FINGER_UP => .{ .pointer_up = at },
                else => .{ .pointer_cancel = at },
            };
        },
        // SDL's wheel is positive away from the user, which is towards the start.
        sdl.SDL_EVENT_MOUSE_WHEEL => return .{ .wheel = .{
            .position = self.pixels(event.wheel.mouse_x, event.wheel.mouse_y),
            .delta = .{ .x = event.wheel.x, .y = -event.wheel.y },
            .modifiers = modifiersOf(sdl.SDL_GetModState()),
        } },
        sdl.SDL_EVENT_KEY_DOWN, sdl.SDL_EVENT_KEY_UP => {
            const physical = keyOf(event.key.scancode);
            const press: zui.event.KeyPress = .{
                // Letters by the keyboard's layout, the others by their place.
                .key = switch (event.key.key) {
                    'a'...'z' => |letter| @fromBackingInt(@intCast(@backingInt(zui.event.Key.a) + (letter - 'a'))),
                    else => physical,
                },
                .physical = physical,
                .modifiers = modifiersOf(event.key.mod),
                .is_repeat = event.key.repeat,
            };
            return if (event.type == sdl.SDL_EVENT_KEY_DOWN) .{ .key_down = press } else .{ .key_up = press };
        },
        sdl.SDL_EVENT_TEXT_INPUT => return .{ .text = std.mem.span(event.text.text) },
        sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE => return .pointer_leave,
        sdl.SDL_EVENT_WINDOW_FOCUS_LOST => return .focus_lost,
        else => return null,
    }
}

/// Where, for the mouse event that SDL makes of a finger's and sends before it. The interface waits for the finger's:
/// with both, a tap would be two presses.
fn mouseOfFinger(self: *const Interface, event: *const sdl.SDL_Event) ?zui.geometry.Point {
    const which, const x, const y = switch (event.type) {
        sdl.SDL_EVENT_MOUSE_MOTION => .{ event.motion.which, event.motion.x, event.motion.y },
        sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => .{ event.button.which, event.button.x, event.button.y },
        else => return null,
    };
    return if (which == sdl.SDL_TOUCH_MOUSEID) self.pixels(x, y) else null;
}

fn pixels(self: *const Interface, x: f32, y: f32) zui.geometry.Point {
    return (zui.geometry.Point{ .x = x, .y = y }).scale(self.window.scale());
}

fn modifiersOf(state: sdl.SDL_Keymod) zui.event.Modifiers {
    return .{
        .ctrl = state & sdl.SDL_KMOD_CTRL != 0,
        .shift = state & sdl.SDL_KMOD_SHIFT != 0,
        .alt = state & sdl.SDL_KMOD_LALT != 0,
        .super = state & sdl.SDL_KMOD_GUI != 0,
    };
}

/// The two name their keys alike, but for a few.
fn keyOf(scancode: sdl.SDL_Scancode) zui.event.Key {
    const key: Input.Key = @fromBackingInt(@intCast(scancode));
    const name = std.enums.tagName(Input.Key, key) orelse return .unknown;
    if (key == .equals) return .equal;
    if (name.len == 1 and std.ascii.isDigit(name[0])) return @fromBackingInt(@intCast(@backingInt(zui.event.Key.digit_0) + (name[0] - '0')));
    return std.meta.stringToEnum(zui.event.Key, name) orelse .unknown;
}

fn readClipboard(_: *anyopaque, allocator: std.mem.Allocator) ?[]u8 {
    const text = sdl.SDL_GetClipboardText() orelse return null;
    defer sdl.SDL_free(text);
    return allocator.dupe(u8, std.mem.span(text)) catch null;
}

fn writeClipboard(context: *anyopaque, bytes: []const u8) void {
    const self: *Interface = @ptrCast(@alignCast(context));
    const copy = self.allocator.dupeSentinel(u8, bytes, 0) catch return;
    defer self.allocator.free(copy);
    _ = sdl.SDL_SetClipboardText(copy);
}

fn zoomIn(self: *Interface) void {
    self.zoom = @min(4, self.zoom * 1.1);
}

fn zoomOut(self: *Interface) void {
    self.zoom = @max(0.5, self.zoom / 1.1);
}

fn resetZoom(self: *Interface) void {
    self.zoom = 1;
}

fn minimize(self: *Interface) void {
    _ = sdl.SDL_MinimizeWindow(self.window.handle);
}

fn toggleMaximized(self: *Interface) void {
    _ = if (self.isMaximized()) sdl.SDL_RestoreWindow(self.window.handle) else sdl.SDL_MaximizeWindow(self.window.handle);
}

/// As if the system's own button was pressed: `run` ends the loop.
fn close(_: *Interface) void {
    var event = std.mem.zeroes(sdl.SDL_Event);
    event.type = sdl.SDL_EVENT_QUIT;
    _ = sdl.SDL_PushEvent(&event);
}

fn isMaximized(self: *const Interface) bool {
    return sdl.SDL_GetWindowFlags(self.window.handle) & sdl.SDL_WINDOW_MAXIMIZED != 0;
}

fn hitTest(_: ?*sdl.SDL_Window, at: [*c]const sdl.SDL_Point, context: ?*anyopaque) callconv(.c) sdl.SDL_HitTestResult {
    const self: *Interface = @ptrCast(@alignCast(context.?));
    // Without the zoom, points are what zui calls logical pixels.
    const point = (zui.geometry.Point{ .x = @floatFromInt(at.*.x), .y = @floatFromInt(at.*.y) }).scale(1 / self.zoom);
    const can_resize = sdl.SDL_GetWindowFlags(self.window.handle) & sdl.SDL_WINDOW_RESIZABLE != 0 and !self.isMaximized();
    return switch (self.frame.?.regionAt(point, can_resize)) {
        .client => sdl.SDL_HITTEST_NORMAL,
        .title => sdl.SDL_HITTEST_DRAGGABLE,
        .top_left => sdl.SDL_HITTEST_RESIZE_TOPLEFT,
        .top => sdl.SDL_HITTEST_RESIZE_TOP,
        .top_right => sdl.SDL_HITTEST_RESIZE_TOPRIGHT,
        .right => sdl.SDL_HITTEST_RESIZE_RIGHT,
        .bottom_right => sdl.SDL_HITTEST_RESIZE_BOTTOMRIGHT,
        .bottom => sdl.SDL_HITTEST_RESIZE_BOTTOM,
        .bottom_left => sdl.SDL_HITTEST_RESIZE_BOTTOMLEFT,
        .left => sdl.SDL_HITTEST_RESIZE_LEFT,
    };
}
