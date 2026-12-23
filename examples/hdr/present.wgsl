// The last pass: the HDR image plus bloom, exposed and tone mapped into the window. The window's format is sRGB, so the
// colors written here are linear and the hardware encodes them.

// #include "../common/tone_map.wgsl"

struct Present {
    exposure: f32,
    // How much of the bloom is mixed in: a little goes a long way.
    bloom_strength: f32,
    // The levels the bloom chain added up: its sum is divided by them.
    bloom_levels: f32,
    // 0 Khronos PBR Neutral, 1 ACES (fitted), 2 AgX, 3 none (clamped).
    tone_mapper: u32,
}

@group(0) @binding(0) var hdr: texture_2d<f32>;
@group(0) @binding(1) var bloom: texture_2d<f32>;
@group(0) @binding(2) var linear_sampler: sampler;
@group(0) @binding(3) var<uniform> present: Present;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) uv: vec2f,
}

// One triangle that covers the screen: no vertex buffer.
@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> Varyings {
    let uv = vec2f(f32((index << 1u) & 2u), f32(index & 2u));
    var out: Varyings;
    out.clip = vec4f(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    out.uv = uv;
    return out;
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    let scene = textureSampleLevel(hdr, linear_sampler, in.uv, 0.0).rgb;
    let glow = textureSampleLevel(bloom, linear_sampler, in.uv, 0.0).rgb / max(present.bloom_levels, 1.0);
    let color = mix(scene, glow, present.bloom_strength) * present.exposure;
    switch (present.tone_mapper) {
        case 0u: { return vec4f(toneMapNeutral(color), 1.0); }
        case 1u: { return vec4f(toneMapAces(color), 1.0); }
        case 2u: { return vec4f(toneMapAgx(color), 1.0); }
        default: { return vec4f(clamp(color, vec3f(0.0), vec3f(1.0)), 1.0); }
    }
}
