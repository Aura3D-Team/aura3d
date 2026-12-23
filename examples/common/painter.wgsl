// Draws zui's `draw.List.Instance`s: one quad per instance, solid, a glyph or an image, rounded and bordered by a
// distance function.
// https://iquilezles.org/articles/distfunctions2d/

struct Instance {
    rect: vec4f, // left, top, right, bottom, in pixels
    clip: vec4f,
    fill: vec2u, // four f16 each: linear, premultiplied
    detail: vec2u, // solid: the border's four f16. Else the texture's left, top, right, bottom: u16, 0x8000 is 1
    radii: vec2u, // top left, top right, bottom right, bottom left
    border_width: f32,
    kind: u32, // 0 solid, 1 glyph, 2 image
}

struct Painted {
    size: vec2f, // of the target, in pixels
    instances: array<Instance>,
}

@group(0) @binding(0) var<storage, read> painted: Painted;
@group(0) @binding(1) var glyphs: texture_2d<f32>;
@group(0) @binding(2) var picture: texture_2d<f32>;
@group(0) @binding(3) var linear_sampler: sampler;

struct Varyings {
    @builtin(position) position: vec4f,
    @location(0) pixel: vec2f,
    @location(1) @interpolate(flat) index: u32,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) index: u32) -> Varyings {
    let instance = painted.instances[index];
    // Only what the clip lets through. An empty one makes a quad without area.
    let low = max(instance.rect.xy, instance.clip.xy);
    let high = max(low, min(instance.rect.zw, instance.clip.zw));
    // A strip: (0, 0) (1, 0) (0, 1) (1, 1).
    let corner = vec2f(f32(vertex & 1u), f32(vertex >> 1u));
    let pixel = mix(low, high, corner);
    let clip = pixel / painted.size * vec2f(2.0, -2.0) + vec2f(-1.0, 1.0);
    return Varyings(vec4f(clip, 0.0, 1.0), pixel, index);
}

fn half4(pair: vec2u) -> vec4f {
    return vec4f(unpack2x16float(pair.x), unpack2x16float(pair.y));
}

// Negative inside. `radii` per corner, with y pointing down.
fn roundedBox(point: vec2f, half_size: vec2f, radii: vec4f) -> f32 {
    let side = select(radii.wz, radii.xy, point.y < 0.0);
    let radius = select(side.x, side.y, point.x > 0.0);
    let q = abs(point) - half_size + radius;
    return min(max(q.x, q.y), 0.0) + length(max(q, vec2f(0.0))) - radius;
}

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    let instance = painted.instances[in.index];
    let size = instance.rect.zw - instance.rect.xy;
    // Each branch samples level 0, which needs no derivatives.
    let edges = vec4f(vec4u(instance.detail & vec2u(0xffffu), instance.detail >> vec2u(16u)).xzyw) / 32768.0;
    let uv = mix(edges.xy, edges.zw, (in.pixel - instance.rect.xy) / size);
    var fill = half4(instance.fill);
    if (instance.kind == 1u) {
        return fill * textureSampleLevel(glyphs, linear_sampler, uv, 0.0).r;
    }
    if (instance.kind == 2u) {
        let texel = textureSampleLevel(picture, linear_sampler, uv, 0.0);
        fill *= vec4f(texel.rgb * texel.a, texel.a);
    }
    let center = (instance.rect.xy + instance.rect.zw) * 0.5;
    let distance = roundedBox(in.pixel - center, size * 0.5, half4(instance.radii));
    // About one pixel of soft edge.
    let outside = clamp(0.5 - distance, 0.0, 1.0);
    let inside = clamp(0.5 - distance - instance.border_width, 0.0, 1.0);
    return fill * inside + half4(instance.detail) * (outside - inside);
}
