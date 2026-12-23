// One step up the bloom chain: the smaller level, blurred with a 3x3 tent, added to this level's downsampled image. The
// blurs of every level add up, so the glow is wide around bright cores and narrow around dim ones.

struct Step {
    // One texel of the smaller level, in UV, times the blur radius.
    smaller_texel: vec2f,
    padding: vec2f,
}

@group(0) @binding(0) var smaller: texture_2d<f32>;
@group(0) @binding(1) var same_size: texture_2d<f32>;
@group(0) @binding(2) var linear_sampler: sampler;
@group(0) @binding(3) var destination: texture_storage_2d<rgba16float, write>;
@group(0) @binding(4) var<uniform> step: Step;

fn tap(uv: vec2f, x: f32, y: f32) -> vec3f {
    return textureSampleLevel(smaller, linear_sampler, uv + vec2f(x, y) * step.smaller_texel, 0.0).rgb;
}

@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let size = textureDimensions(destination);
    if (id.x >= size.x || id.y >= size.y) {
        return;
    }
    let uv = (vec2f(id.xy) + 0.5) / vec2f(size);
    let blurred = (tap(uv, 0.0, 0.0) * 4.0
        + (tap(uv, 0.0, -1.0) + tap(uv, -1.0, 0.0) + tap(uv, 1.0, 0.0) + tap(uv, 0.0, 1.0)) * 2.0
        + tap(uv, -1.0, -1.0) + tap(uv, 1.0, -1.0) + tap(uv, -1.0, 1.0) + tap(uv, 1.0, 1.0)) / 16.0;
    let here = textureSampleLevel(same_size, linear_sampler, uv, 0.0).rgb;
    textureStore(destination, vec2i(id.xy), vec4f(here + blurred, 1.0));
}
