// One step down the bloom chain: half the size, filtered with 13 taps, as in "Next generation post processing in Call of
// Duty: Advanced Warfare" (Jimenez, SIGGRAPH 2014). The 13 taps are five overlapping 2x2 boxes: the centre box weighs
// half, the four corner boxes an eighth each. Bilinear filtering makes each tap the average of four texels.
//
// The first step also takes a Karis average: each box is weighted by 1 / (1 + luma), so one very bright pixel cannot
// flicker through the whole chain as the camera moves (fireflies).

struct Step {
    // One texel of the source, in UV.
    source_texel: vec2f,
    // 1 on the first step.
    karis: u32,
    padding: u32,
}

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var linear_sampler: sampler;
@group(0) @binding(2) var destination: texture_storage_2d<rgba16float, write>;
@group(0) @binding(3) var<uniform> step: Step;

fn tap(uv: vec2f, x: f32, y: f32) -> vec3f {
    return textureSampleLevel(source, linear_sampler, uv + vec2f(x, y) * step.source_texel, 0.0).rgb;
}

fn karisWeight(c: vec3f) -> f32 {
    return 1.0 / (1.0 + dot(c, vec3f(0.2126, 0.7152, 0.0722)));
}

@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let size = textureDimensions(destination);
    if (id.x >= size.x || id.y >= size.y) {
        return;
    }
    // The centre of the destination texel, which is the shared corner of four source texels.
    let uv = (vec2f(id.xy) + 0.5) / vec2f(size);
    let a = tap(uv, -2.0, -2.0);
    let b = tap(uv, 0.0, -2.0);
    let c = tap(uv, 2.0, -2.0);
    let d = tap(uv, -2.0, 0.0);
    let e = tap(uv, 0.0, 0.0);
    let f = tap(uv, 2.0, 0.0);
    let g = tap(uv, -2.0, 2.0);
    let h = tap(uv, 0.0, 2.0);
    let i = tap(uv, 2.0, 2.0);
    let j = tap(uv, -1.0, -1.0);
    let k = tap(uv, 1.0, -1.0);
    let l = tap(uv, -1.0, 1.0);
    let m = tap(uv, 1.0, 1.0);

    var color: vec3f;
    if (step.karis == 1u) {
        let boxes = array<vec3f, 5>(
            (j + k + l + m) * 0.25,
            (a + b + d + e) * 0.25,
            (b + c + e + f) * 0.25,
            (d + e + g + h) * 0.25,
            (e + f + h + i) * 0.25,
        );
        let weights = array<f32, 5>(0.5, 0.125, 0.125, 0.125, 0.125);
        var total = 0.0;
        color = vec3f(0.0);
        for (var n = 0; n < 5; n++) {
            let w = weights[n] * karisWeight(boxes[n]);
            color += boxes[n] * w;
            total += w;
        }
        color /= total;
    } else {
        color = e * 0.125 + (a + c + g + i) * 0.03125 + (b + d + f + h) * 0.0625 + (j + k + l + m) * 0.125;
    }
    textureStore(destination, vec2i(id.xy), vec4f(color, 1.0));
}
