// Draws `Quads.Quad`s: one instance each, a strip of four vertices.

struct Quad {
    position: vec2f,
    size: u32, // two f16
    color: u32, // 8 bits a channel, sRGB
    uv: vec2u, // left, top, right, bottom: u16
}

@group(0) @binding(0) var<storage, read> quads: array<Quad>;
@group(0) @binding(1) var<uniform> scale: vec4f; // from pixels to clip space
@group(0) @binding(2) var texture: texture_2d<f32>;
@group(0) @binding(3) var texture_sampler: sampler;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) uv: vec2f,
    @location(1) @interpolate(flat) color: vec4f,
}

// https://registry.khronos.org/DataFormat/specs/1.3/dataformat.1.3.html#TRANSFER_SRGB
fn linear(encoded: vec4f) -> vec4f {
    let high = pow((encoded.rgb + 0.055) / 1.055, vec3f(2.4));
    return vec4f(select(high, encoded.rgb / 12.92, encoded.rgb <= vec3f(0.04045)), encoded.a);
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) index: u32) -> Varyings {
    let quad = quads[index];
    // A strip: (0, 0) (1, 0) (0, 1) (1, 1).
    let corner = vec2f(f32(vertex & 1u), f32(vertex >> 1u));
    let uv = mix(unpack2x16unorm(quad.uv.x), unpack2x16unorm(quad.uv.y), corner);
    let clip = (quad.position + corner * unpack2x16float(quad.size)) * scale.xy + vec2f(-1.0, 1.0);
    return Varyings(vec4f(clip, 0.0, 1.0), uv, linear(unpack4x8unorm(quad.color)));
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    return textureSample(texture, texture_sampler, in.uv) * in.color;
}
