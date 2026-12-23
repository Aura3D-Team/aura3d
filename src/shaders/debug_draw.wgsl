// Draws aura3d.DebugDraw: colored lines in world space.

struct Camera {
    view_projection: mat4x4f,
}

// Mirrors `DebugDraw.Vertex`: packed scalars, 16 bytes.
struct Vertex {
    x: f32,
    y: f32,
    z: f32,
    color: u32, // 8 bits a channel, linear
}

@group(0) @binding(0) var<uniform> camera: Camera;
@group(0) @binding(1) var<storage, read> vertices: array<Vertex>;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) color: vec4f,
}

@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> Varyings {
    let vertex = vertices[index];
    return Varyings(camera.view_projection * vec4f(vertex.x, vertex.y, vertex.z, 1.0), unpack4x8unorm(vertex.color));
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    return vec4f(in.color.rgb * in.color.a, in.color.a);
}
