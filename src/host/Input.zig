//! The keyboard and mouse as of this frame: what is held, and what changed since the last one. The window fills it
//! from its events; the app only reads it.
//!
//! ```zig
//! if (input.isDown(.w)) move += forward;
//! if (input.wasPressed(.f12)) screenshot();
//! ```
//!
//! Keys are physical positions, named after a US keyboard: `.w` is the key left of `.e` on any layout. Their values
//! are USB HID usages, which SDL scancodes are too.

const Input = @This();

const std = @import("std");

const key_count = 512;

down: std.StaticBitSet(key_count) = .empty,
pressed: std.StaticBitSet(key_count) = .empty,
released: std.StaticBitSet(key_count) = .empty,
buttons_down: std.EnumSet(Button) = .empty,
buttons_pressed: std.EnumSet(Button) = .empty,
/// In points from the window's top-left corner, as `Context.overlay` counts: see `Window.scale`.
mouse: [2]f32 = .{ 0, 0 },
/// Movement this frame, in points. Keeps counting at the window's edge while the mouse is captured.
mouse_delta: [2]f32 = .{ 0, 0 },
/// Scrolled this frame: positive is up and right.
wheel: [2]f32 = .{ 0, 0 },

/// A place on the keyboard, not a letter.
pub const Key = enum(u16) {
    a = 4,
    b,
    c,
    d,
    e,
    f,
    g,
    h,
    i,
    j,
    k,
    l,
    m,
    n,
    o,
    p,
    q,
    r,
    s,
    t,
    u,
    v,
    w,
    x,
    y,
    z,
    @"1",
    @"2",
    @"3",
    @"4",
    @"5",
    @"6",
    @"7",
    @"8",
    @"9",
    @"0",
    enter,
    escape,
    backspace,
    tab,
    space,
    minus,
    equals,
    left_bracket,
    right_bracket,
    backslash,
    semicolon = 51,
    apostrophe,
    grave,
    comma,
    period,
    slash,
    caps_lock,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    print_screen,
    scroll_lock,
    pause,
    insert,
    home,
    page_up,
    delete,
    end,
    page_down,
    right,
    left,
    down,
    up,
    keypad_enter = 88,
    left_ctrl = 224,
    left_shift,
    left_alt,
    left_super,
    right_ctrl,
    right_shift,
    right_alt,
    right_super,
    _,
};

pub const Button = enum { left, middle, right, back, forward };

/// Held now.
pub fn isDown(self: *const Input, key: Key) bool {
    return inRange(key) and self.down.isSet(@backingInt(key));
}

/// Went down this frame. Not repeated while held.
pub fn wasPressed(self: *const Input, key: Key) bool {
    return inRange(key) and self.pressed.isSet(@backingInt(key));
}

/// Went up this frame.
pub fn wasReleased(self: *const Input, key: Key) bool {
    return inRange(key) and self.released.isSet(@backingInt(key));
}

/// Held now.
pub fn isButtonDown(self: *const Input, button: Button) bool {
    return self.buttons_down.contains(button);
}

/// Went down this frame.
pub fn wasButtonPressed(self: *const Input, button: Button) bool {
    return self.buttons_pressed.contains(button);
}

/// Forgets what changed: the window calls it before reading the frame's events.
pub fn beginFrame(self: *Input) void {
    self.pressed = .empty;
    self.released = .empty;
    self.buttons_pressed = .empty;
    self.mouse_delta = .{ 0, 0 };
    self.wheel = .{ 0, 0 };
}

/// For the window, from its events. Repeats of a held key change nothing.
pub fn setKey(self: *Input, key: Key, is_down: bool) void {
    if (!inRange(key)) return;
    const index = @backingInt(key);
    if (is_down and !self.down.isSet(index)) self.pressed.set(index);
    if (!is_down and self.down.isSet(index)) self.released.set(index);
    self.down.setValue(index, is_down);
}

/// For the window, from its events.
pub fn setButton(self: *Input, button: Button, is_down: bool) void {
    if (is_down and !self.buttons_down.contains(button)) self.buttons_pressed.insert(button);
    self.buttons_down.setPresent(button, is_down);
}

/// Lets go of everything, as when the window loses the focus and would miss the releases.
pub fn releaseAll(self: *Input) void {
    self.released.setUnion(self.down);
    self.down = .empty;
    self.buttons_down = .empty;
}

fn inRange(key: Key) bool {
    return @backingInt(key) < key_count;
}
