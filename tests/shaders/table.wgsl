// Reads the texel of the textures it is told, out of the table of all.

enable wgpu_binding_array;

@group(0) @binding(0) var<storage, read> wanted: array<u32>;
@group(0) @binding(1) var<storage, read_write> texels: array<vec4f>;
@group(1) @binding(0) var textures: binding_array<texture_2d<f32>>;

@compute @workgroup_size(1)
fn main(@builtin(global_invocation_id) id: vec3u) {
    texels[id.x] = textureLoad(textures[wanted[id.x]], vec2u(0u), 0);
}
