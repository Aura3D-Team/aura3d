//! A first-person camera on the keyboard and mouse: hold the right button to look around, WASD to move, Q and E to go
//! down and up, Shift to go faster.

const FlyCamera = @This();

const std = @import("std");
const Camera = @import("../Camera.zig");
const math = @import("../math.zig");
const Context = @import("Context.zig");

yaw: f32,
pitch: f32,
/// Units per second.
speed: f32 = 3,
/// Radians per point of mouse movement.
sensitivity: f32 = 0.003,

/// Starts from where `camera` looks.
pub fn init(camera: *const Camera) FlyCamera {
    const forward = camera.forward();
    return .{ .yaw = std.math.atan2(forward[2], forward[0]), .pitch = std.math.asin(forward[1]) };
}

/// Moves `camera` by this frame's input. Puts the camera in free look.
pub fn update(self: *FlyCamera, camera: *Camera, context: *Context) void {
    const input = context.input;
    const is_looking = input.isButtonDown(.right);
    context.window.captureMouse(is_looking);
    if (is_looking) {
        self.yaw += input.mouse_delta[0] * self.sensitivity;
        self.pitch = std.math.clamp(self.pitch - input.mouse_delta[1] * self.sensitivity, -Camera.max_pitch, Camera.max_pitch);
    }
    camera.setRotation(self.yaw, self.pitch);

    const forward = camera.forward();
    const right = camera.right();
    var move: math.Vec3 = @splat(0);
    if (input.isDown(.w)) move += forward;
    if (input.isDown(.s)) move -= forward;
    if (input.isDown(.d)) move += right;
    if (input.isDown(.a)) move -= right;
    if (input.isDown(.e)) move += camera.up;
    if (input.isDown(.q)) move -= camera.up;
    if (math.length(move) == 0) return;
    const boost: f32 = if (input.isDown(.left_shift)) 4 else 1;
    camera.setPosition(camera.position + math.scale(math.normalize(move), self.speed * boost * context.dt));
}
