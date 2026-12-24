// A mesh shader that covers the target with one red triangle.

enable wgpu_mesh_shader;

struct Vertex {
    @builtin(position) position: vec4f,
}

struct Triangle {
    @builtin(triangle_indices) indices: vec3u,
}

struct Output {
    @builtin(vertices) vertices: array<Vertex, 3>,
    @builtin(primitives) triangles: array<Triangle, 1>,
    @builtin(vertex_count) vertex_count: u32,
    @builtin(primitive_count) triangle_count: u32,
}

var<workgroup> output: Output;

@mesh(output) @workgroup_size(1)
fn ms_main() {
    output.vertex_count = 3u;
    output.triangle_count = 1u;
    output.vertices[0].position = vec4f(-1.0, -1.0, 0.5, 1.0);
    output.vertices[1].position = vec4f(3.0, -1.0, 0.5, 1.0);
    output.vertices[2].position = vec4f(-1.0, 3.0, 0.5, 1.0);
    output.triangles[0].indices = vec3u(0u, 1u, 2u);
}

@fragment
fn fs_main() -> @location(0) vec4f {
    return vec4f(1.0, 0.0, 0.0, 1.0);
}
