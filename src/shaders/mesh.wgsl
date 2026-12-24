// The streams of an aura3d.Mesh, for vertex shaders: `meshPosition(index)` and its siblings read the vertex this
// shader runs for. Include it with `// #include "mesh.wgsl"` and bind `Mesh.Buffers.group` at group 0. The streams are
// packed floats: WGSL would pad an array<vec3f> to 16 bytes a vertex.

@group(0) @binding(0) var<storage, read> mesh_positions: array<f32>;
@group(0) @binding(1) var<storage, read> mesh_normals: array<f32>;
@group(0) @binding(2) var<storage, read> mesh_uvs: array<f32>;
@group(0) @binding(3) var<storage, read> mesh_colors: array<vec4f>;

fn meshPosition(index: u32) -> vec3f {
    return vec3f(mesh_positions[3u * index], mesh_positions[3u * index + 1u], mesh_positions[3u * index + 2u]);
}

fn meshNormal(index: u32) -> vec3f {
    return vec3f(mesh_normals[3u * index], mesh_normals[3u * index + 1u], mesh_normals[3u * index + 2u]);
}

// A normal of the mesh in the world, not of length 1. A normal is a cross product of two directions on the surface, so
// it turns with the cross products of the matrix's columns: right for uneven scales too, without an inverse. For a model
// matrix that mirrors, those point inwards.
fn normalToWorld(model: mat4x4f, normal: vec3f) -> vec3f {
    let x = cross(model[1].xyz, model[2].xyz);
    let y = cross(model[2].xyz, model[0].xyz);
    let z = cross(model[0].xyz, model[1].xyz);
    return (x * normal.x + y * normal.y + z * normal.z) * select(1.0, -1.0, dot(model[0].xyz, x) < 0.0);
}

fn meshUv(index: u32) -> vec2f {
    return vec2f(mesh_uvs[2u * index], mesh_uvs[2u * index + 1u]);
}

// White for a mesh without colors, whose stream has one entry.
fn meshColor(index: u32) -> vec4f {
    if (index >= arrayLength(&mesh_colors)) {
        return vec4f(1.0);
    }
    return mesh_colors[index];
}
