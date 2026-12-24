// Rectangles in pixels of an 8 by 8 target, one per instance.

struct Rect {
    area: vec4f, // left, top, right, bottom
    color: vec4f,
    depth: f32, // 1 is near
}

@group(0) @binding(0) var<storage, read> rects: array<Rect>;
@group(1) @binding(0) var<uniform> tint: vec4f;

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) color: vec4f,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Varyings {
    let rect = rects[instance];
    let pixel = vec2f(select(rect.area.x, rect.area.z, (vertex & 1u) == 1u), select(rect.area.y, rect.area.w, vertex >= 2u));
    return Varyings(vec4f(pixel / 4.0 * vec2f(1.0, -1.0) + vec2f(-1.0, 1.0), rect.depth, 1.0), rect.color);
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    return in.color * tint;
}
