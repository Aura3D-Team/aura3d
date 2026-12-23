// The lit pass of the shadows example: the shared PBR shading, with the sun (light 0) dimmed by the cascaded shadow map.

// #include "../common/lit.wgsl"

const cascade_count: u32 = 4u;

// Mirrors `Shadow` in main.zig.
struct Shadow {
    // World to each cascade's clip space: x and y in [-1, 1], z the depth, reversed like the camera's.
    cascades: array<mat4x4f, 4>,
    // The view depth where each cascade ends.
    splits: vec4f,
    // One texel of each cascade, in meters: how far the normal offset moves a point.
    texel: vec4f,
    // 1 tints each cascade, to see where they meet.
    show_cascades: u32,
    // In texels of the cascade.
    normal_offset: f32,
    map_size: f32,
    padding: f32,
}

@group(2) @binding(2) var<uniform> shadow: Shadow;
@group(2) @binding(3) var shadow_map: texture_depth_2d_array;
@group(2) @binding(4) var shadow_sampler: sampler_comparison;

// The first cascade that reaches `depth`, or `cascade_count` past the last.
fn cascadeOf(depth: f32) -> u32 {
    for (var i = 0u; i < cascade_count; i++) {
        if (depth < shadow.splits[i]) {
            return i;
        }
    }
    return cascade_count;
}

// How much of the sun reaches `position`: 1 lit, 0 in shadow. Each tap compares four texels in hardware (the sampler
// filters linearly), and 3x3 taps soften the edge over about four texels: percentage-closer filtering.
fn sunVisibility(position: vec3f, normal: vec3f, cascade: u32) -> f32 {
    if (cascade >= cascade_count) {
        return 1.0;
    }
    // Moving the point along its normal by about a texel keeps a surface from shadowing itself (acne), at any slope.
    let offset_position = position + normal * shadow.texel[cascade] * shadow.normal_offset;
    let clip = shadow.cascades[cascade] * vec4f(offset_position, 1.0);
    // Clip Y is up, texture V is down.
    let uv = vec2f(clip.x * 0.5 + 0.5, 0.5 - clip.y * 0.5);
    let texel = 1.0 / shadow.map_size;
    var lit = 0.0;
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            // Lit where this point is at least as near the sun as what the map holds: reversed depth, so greater.
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, uv + vec2f(f32(x), f32(y)) * texel, cascade, clip.z);
        }
    }
    return lit / 9.0;
}

const cascade_tints = array<vec3f, 4>(vec3f(1.0, 0.4, 0.4), vec3f(0.4, 1.0, 0.4), vec3f(0.4, 0.5, 1.0), vec3f(1.0, 1.0, 0.4));

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    let surface = surfaceOf(in);
    // The builtin's w is 1 / the clip position's, which is the distance along the view.
    let depth = 1.0 / in.clip.w;
    let cascade = cascadeOf(depth);
    var sun = sunVisibility(in.position, normalize(in.normal), cascade);
    // Fades out before the last cascade ends, so the shadows do not stop at a line.
    let last = shadow.splits[cascade_count - 1u];
    sun = mix(sun, 1.0, smoothstep(last * 0.85, last, depth));

    var color = vec3f(0.0);
    for (var i = 0u; i < min(lighting.count, max_lights); i++) {
        let is_sun = i == 0u && lighting.lights[i].kind == light_directional;
        color += shadeLight(surface, i) * select(1.0, sun, is_sun);
    }
    if (shadow.show_cascades == 1u && cascade < cascade_count) {
        color *= cascade_tints[cascade];
    }
    return vec4f(toneMapNeutral(color), 1.0);
}
