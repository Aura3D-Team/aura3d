//! A window through SDL3, and the events that reach it. Gives zender the native handles it draws into, and keeps
//! `Input` up to date.
//!
//! Desktop Linux (X11 and Wayland), Windows, macOS and the web, where the window is the page. Android takes the same
//! calls once SDL is built for it.

const Window = @This();

const std = @import("std");
const builtin = @import("builtin");
const zender = @import("zender");
const Input = @import("Input.zig");
const sdl = @import("sdl");

const log = std.log.scoped(.aura3d_window);
/// The window is a page, and the browser runs the frames.
pub const is_web = builtin.os.tag == .emscripten;

handle: *sdl.SDL_Window,
/// macOS: what `native` draws into.
metal_view: sdl.SDL_MetalView = null,
/// Sees every event before `Input` does: an interface.
filter: ?Filter = null,

/// Someone who may take events before the app sees them.
pub const Filter = struct {
    context: *anyopaque,
    /// True keeps the event from `Input`.
    takes: *const fn (context: *anyopaque, event: *const sdl.SDL_Event) bool,
};

/// How the window opens.
pub const Options = struct {
    title: [:0]const u8 = "Aura3D",
    /// In points: the size on screen, before the display's scale.
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
    /// Off for a window that draws its own frame: see `examples/ui`.
    is_decorated: bool = true,
    is_fullscreen: bool = false,
};

/// What happened since the last `poll`, besides input.
pub const Events = struct {
    /// The user closed the window.
    quit: bool = false,
    /// Android: the window's surface is going away, or came back. Close and open the GPU's window around it.
    background: bool = false,
    foreground: bool = false,
};

pub const Error = error{ WindowSystemUnavailable, WindowCreationFailed, UnknownWindowSystem };

pub fn init(options: Options) Error!Window {
    if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_VIDEO)) {
        log.err("no window system: {s}", .{sdl.SDL_GetError()});
        return error.WindowSystemUnavailable;
    }
    errdefer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var flags: sdl.SDL_WindowFlags = sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY;
    if (is_web) flags |= sdl.SDL_WINDOW_FILL_DOCUMENT;
    if (options.resizable) flags |= sdl.SDL_WINDOW_RESIZABLE;
    if (!options.is_decorated) flags |= sdl.SDL_WINDOW_BORDERLESS;
    if (options.is_fullscreen) flags |= sdl.SDL_WINDOW_FULLSCREEN;
    const handle = sdl.SDL_CreateWindow(options.title, @intCast(options.width), @intCast(options.height), flags) orelse {
        log.err("cannot create the window: {s}", .{sdl.SDL_GetError()});
        return error.WindowCreationFailed;
    };
    return .{ .handle = handle };
}

pub fn deinit(self: *Window) void {
    if (self.metal_view != null) sdl.SDL_Metal_DestroyView(self.metal_view);
    sdl.SDL_DestroyWindow(self.handle);
    sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    self.* = undefined;
}

/// The handles zender draws into, for the window system SDL chose.
pub fn native(self: *Window) Error!zender.surface.NativeWindow {
    const properties = sdl.SDL_GetWindowProperties(self.handle);
    if (is_web) return .{ .canvas = std.mem.span(sdl.SDL_GetStringProperty(properties, sdl.SDL_PROP_WINDOW_EMSCRIPTEN_CANVAS_ID_STRING, "#canvas")) };
    const driver = std.mem.span(sdl.SDL_GetCurrentVideoDriver() orelse return error.UnknownWindowSystem);
    if (std.mem.eql(u8, driver, "wayland")) return .{ .wayland = .{
        .display = pointer(properties, sdl.SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER) orelse return error.UnknownWindowSystem,
        .surface = pointer(properties, sdl.SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER) orelse return error.UnknownWindowSystem,
    } };
    if (std.mem.eql(u8, driver, "x11")) return .{ .xlib = .{
        .display = pointer(properties, sdl.SDL_PROP_WINDOW_X11_DISPLAY_POINTER) orelse return error.UnknownWindowSystem,
        .window = @intCast(sdl.SDL_GetNumberProperty(properties, sdl.SDL_PROP_WINDOW_X11_WINDOW_NUMBER, 0)),
    } };
    if (std.mem.eql(u8, driver, "windows")) return .{ .win32 = .{
        .hinstance = pointer(properties, sdl.SDL_PROP_WINDOW_WIN32_INSTANCE_POINTER) orelse return error.UnknownWindowSystem,
        .hwnd = pointer(properties, sdl.SDL_PROP_WINDOW_WIN32_HWND_POINTER) orelse return error.UnknownWindowSystem,
    } };
    if (std.mem.eql(u8, driver, "android")) return .{
        .android = pointer(properties, sdl.SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER) orelse return error.UnknownWindowSystem,
    };
    if (std.mem.eql(u8, driver, "cocoa")) {
        if (self.metal_view == null) self.metal_view = sdl.SDL_Metal_CreateView(self.handle);
        return .{ .metal_layer = sdl.SDL_Metal_GetLayer(self.metal_view) orelse return error.UnknownWindowSystem };
    }
    log.err("zender cannot draw into a {s} window", .{driver});
    return error.UnknownWindowSystem;
}

/// The size in pixels, which the GPU draws: larger than the size in points on a scaled display. 0x0 while minimized.
pub fn pixelSize(self: *const Window) [2]u32 {
    if (sdl.SDL_GetWindowFlags(self.handle) & sdl.SDL_WINDOW_MINIMIZED != 0) return .{ 0, 0 };
    var width: c_int = 0;
    var height: c_int = 0;
    _ = sdl.SDL_GetWindowSizeInPixels(self.handle, &width, &height);
    return .{ @intCast(@max(width, 0)), @intCast(@max(height, 0)) };
}

/// Pixels per point: 2 on a display at 200%.
pub fn scale(self: *const Window) f32 {
    return sdl.SDL_GetWindowPixelDensity(self.handle);
}

/// Hides the pointer and keeps reporting `Input.mouse_delta` past the window's edges: for looking around.
pub fn captureMouse(self: *Window, captured: bool) void {
    _ = sdl.SDL_SetWindowRelativeMouseMode(self.handle, captured);
}

/// Covers the display at its own resolution, or goes back to a window. `pixelSize` follows.
pub fn setFullscreen(self: *Window, is_fullscreen: bool) void {
    _ = sdl.SDL_SetWindowFullscreen(self.handle, is_fullscreen);
}

/// Also when the system did it.
pub fn isFullscreen(self: *const Window) bool {
    return sdl.SDL_GetWindowFlags(self.handle) & sdl.SDL_WINDOW_FULLSCREEN != 0;
}

/// In the title bar and the task list.
pub fn setTitle(self: *Window, title: [:0]const u8) void {
    _ = sdl.SDL_SetWindowTitle(self.handle, title);
}

/// Reads every waiting event into `input`, after clearing what changed in the last frame.
pub fn poll(self: *Window, input: *Input) Events {
    input.beginFrame();
    var events: Events = .{};
    var event: sdl.SDL_Event = undefined;
    while (sdl.SDL_PollEvent(&event)) {
        if (self.filter) |filter| if (filter.takes(filter.context, &event)) switch (event.type) {
            // Not these: a key that goes up over the interface must not stay down for the game.
            sdl.SDL_EVENT_KEY_UP, sdl.SDL_EVENT_MOUSE_BUTTON_UP => {},
            else => continue,
        };
        switch (event.type) {
            sdl.SDL_EVENT_QUIT, sdl.SDL_EVENT_WINDOW_CLOSE_REQUESTED => events.quit = true,
            sdl.SDL_EVENT_WINDOW_FOCUS_LOST => input.releaseAll(),
            sdl.SDL_EVENT_WILL_ENTER_BACKGROUND => events.background = true,
            sdl.SDL_EVENT_DID_ENTER_FOREGROUND => events.foreground = true,
            sdl.SDL_EVENT_KEY_DOWN, sdl.SDL_EVENT_KEY_UP => if (!event.key.repeat)
                input.setKey(@fromBackingInt(@intCast(@as(u16, @intCast(event.key.scancode)))), event.type == sdl.SDL_EVENT_KEY_DOWN),
            sdl.SDL_EVENT_MOUSE_MOTION => {
                input.mouse = .{ event.motion.x, event.motion.y };
                input.mouse_delta[0] += event.motion.xrel;
                input.mouse_delta[1] += event.motion.yrel;
            },
            sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => if (buttonOf(event.button.button)) |button|
                input.setButton(button, event.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN),
            sdl.SDL_EVENT_MOUSE_WHEEL => {
                input.wheel[0] += event.wheel.x;
                input.wheel[1] += event.wheel.y;
            },
            else => {},
        }
    }
    return events;
}

fn pointer(properties: sdl.SDL_PropertiesID, name: [*:0]const u8) ?*anyopaque {
    return sdl.SDL_GetPointerProperty(properties, name, null);
}

fn buttonOf(sdl_button: u8) ?Input.Button {
    return switch (sdl_button) {
        sdl.SDL_BUTTON_LEFT => .left,
        sdl.SDL_BUTTON_MIDDLE => .middle,
        sdl.SDL_BUTTON_RIGHT => .right,
        sdl.SDL_BUTTON_X1 => .back,
        sdl.SDL_BUTTON_X2 => .forward,
        else => null,
    };
}
