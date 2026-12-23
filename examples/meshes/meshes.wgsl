// Meshes pulled from their streams, lit by one directional light.

// #include "mesh.wgsl"

struct Draw {
    view_projection: mat4x4f,
    model: mat4x4f,
    // The upper 3x3 carries normals: transpose(inverse(model)).
    normal: mat4x4f,
    color: vec4f,
};

@group(1) @binding(0) var<uniform> draw: Draw;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) normal: vec3f,
    @location(1) uv: vec2f,
};

@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> Varyings {
    var out: Varyings;
    out.clip = draw.view_projection * draw.model * vec4f(meshPosition(index), 1.0);
    out.normal = (draw.normal * vec4f(meshNormal(index), 0.0)).xyz;
    out.uv = meshUv(index);
    return out;
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    let light = normalize(vec3f(0.4, 1.0, 0.6));
    let diffuse = max(dot(normalize(in.normal), light), 0.0);
    // A faint checker from the UVs shows how they wrap.
    let checker = select(0.85, 1.0, (u32(floor(in.uv.x * 8.0)) + u32(floor(in.uv.y * 8.0))) % 2u == 0u);
    return vec4f(draw.color.rgb * (0.15 + 0.85 * diffuse) * checker, 1.0);
}
