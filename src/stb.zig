//! The functions of stb_image that `Image` calls, compiled from `c/`. Declared by hand: translating the header would
//! need the target's libc headers, which Zig cannot reach for Android.

pub extern fn stbi_load_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]u8;

pub extern fn stbi_loadf_from_memory(
    buffer: [*]const u8,
    len: c_int,
    x: *c_int,
    y: *c_int,
    channels_in_file: *c_int,
    desired_channels: c_int,
) ?[*]f32;

pub extern fn stbi_image_free(data: ?*anyopaque) void;

/// Why the latest call on this thread failed.
pub extern fn stbi_failure_reason() ?[*:0]const u8;
