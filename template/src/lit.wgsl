// Meshes with one color, lit from one side.

// The framework's: reads the vertices of an aura3d.Mesh. There are no vertex layouts, shaders fetch by index.
// #include "mesh.wgsl"

struct Draw {
    view_projection: mat4x4f,
    model: mat4x4f,
    color: vec4f,
}

@group(1) @binding(0) var<uniform> draw: Draw;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) normal: vec3f,
}

@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> Varyings {
    let world = draw.model * vec4f(meshPosition(index), 1.0);
    let normal = draw.model * vec4f(meshNormal(index), 0.0);
    return Varyings(draw.view_projection * world, normal.xyz);
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    let light = max(dot(normalize(in.normal), normalize(vec3f(0.4, 1.0, 0.6))), 0.0);
    return vec4f(draw.color.rgb * (0.1 + 0.9 * light), 1.0);
}
