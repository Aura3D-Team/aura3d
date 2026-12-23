// Metallic-roughness shading for the examples: the glTF BRDF, and punctual lights. Not part of zender or the framework:
// copy it, change it.
//
// The shader that includes this declares `lighting`, a `Lighting`, wherever it binds it. Tone mappers come with it.
//
// #include "tone_map.wgsl"
//
// The BRDF:     https://google.github.io/filament/Filament.md.html#materialsystem/specularbrdf
// Point lights: https://google.github.io/filament/Filament.md.html#lighting/directlighting/punctuallights

const pi: f32 = 3.14159265;
const max_lights: u32 = 8u;

// What `common.Light.Kind` numbers.
const light_directional: u32 = 0u;
const light_point: u32 = 1u;
const light_spot: u32 = 2u;
const light_ambient: u32 = 3u;

// Mirrors `common.Light`.
struct Light {
    position_range: vec4f,
    color_intensity: vec4f,
    // xyz where it shines, w the cosine of a spot's outer angle (-2 for none).
    direction_cos_outer: vec4f,
    // x the cosine of a spot's inner angle.
    cos_inner: f32,
    kind: u32,
    padding: vec2u,
}

// Mirrors `common.Lighting`. Three scalars pad `count`, not a vec3u: that would be aligned to 16 bytes and move the
// lights to offset 32.
struct Lighting {
    count: u32,
    padding0: u32,
    padding1: u32,
    padding2: u32,
    lights: array<Light, 8>,
}

struct Surface {
    albedo: vec3f,
    normal: vec3f,
    view: vec3f, // towards the camera
    position: vec3f,
    roughness: f32,
    metallic: f32,
}

// A tangent frame from screen-space derivatives, so meshes need no tangents. A glTF normal map's +Y points up the
// image, against +v, hence the negated bitangent. Derivatives need uniform control flow: call it outside branches on
// per-pixel values. https://www.w3.org/TR/WGSL/#uniformity
fn perturbNormal(n: vec3f, p: vec3f, uv: vec2f, texel: vec3f, strength: f32) -> vec3f {
    let dp1 = dpdx(p);
    let dp2 = dpdy(p);
    let duv1 = dpdx(uv);
    let duv2 = dpdy(uv);
    let dp2perp = cross(dp2, n);
    let dp1perp = cross(n, dp1);
    let t = dp2perp * duv1.x + dp1perp * duv2.x;
    let b = dp2perp * duv1.y + dp1perp * duv2.y;
    let scale = inverseSqrt(max(max(dot(t, t), dot(b, b)), 1e-20));
    let tangent_normal = (texel * 2.0 - 1.0) * vec3f(strength, strength, 1.0);
    return normalize(mat3x3f(t * scale, -b * scale, n) * tangent_normal);
}

// GGX distribution, height-correlated Smith visibility, Schlick Fresnel.
fn brdf(s: Surface, to_light: vec3f, radiance: vec3f) -> vec3f {
    let n_dot_l = dot(s.normal, to_light);
    if (n_dot_l <= 0.0) {
        return vec3f(0.0);
    }
    let h = normalize(to_light + s.view);
    let n_dot_v = max(dot(s.normal, s.view), 1e-4);
    let n_dot_h = max(dot(s.normal, h), 0.0);
    let v_dot_h = max(dot(s.view, h), 0.0);
    let alpha = max(s.roughness * s.roughness, 2e-3);
    let a2 = alpha * alpha;
    let d = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
    let distribution = a2 / (pi * d * d);
    let gv = n_dot_l * sqrt(n_dot_v * n_dot_v * (1.0 - a2) + a2);
    let gl = n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2);
    let visibility = 0.5 / max(gv + gl, 1e-6);
    let f0 = mix(vec3f(0.04), s.albedo, s.metallic);
    // Clamped: pow() of a negative base is undefined, and rounding can take v_dot_h a hair past 1.
    let fresnel = f0 + (1.0 - f0) * pow(max(1.0 - v_dot_h, 0.0), 5.0);
    let diffuse = (1.0 - fresnel) * (1.0 - s.metallic) * s.albedo / pi;
    return (diffuse + fresnel * distribution * visibility) * radiance * n_dot_l;
}

// Radiance times pi: intensity 1 lights a matte white surface facing the light to white.
fn shadePunctual(s: Surface, index: u32) -> vec3f {
    let light = &lighting.lights[index];
    let offset = light.position_range.xyz - s.position;
    let distance2 = max(dot(offset, offset), 1e-4);
    let to_light = offset * inverseSqrt(distance2);
    // Inverse square, windowed to reach zero at the range.
    let ratio = distance2 / (light.position_range.w * light.position_range.w);
    let window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
    var attenuation = window * window / distance2;
    if (light.kind == light_spot) {
        let cos_outer = light.direction_cos_outer.w;
        attenuation *= smoothstep(cos_outer, max(light.cos_inner, cos_outer + 1e-4), dot(-to_light, light.direction_cos_outer.xyz));
    }
    return brdf(s, to_light, light.color_intensity.rgb * light.color_intensity.a * pi * attenuation);
}

// One light of any kind, by index: a copy of it would go through memory. For shadows, scale what it returns by how much
// of the light gets through.
fn shadeLight(s: Surface, index: u32) -> vec3f {
    let light = &lighting.lights[index];
    let radiance = light.color_intensity.rgb * light.color_intensity.a;
    switch (light.kind) {
        case 0u: { return brdf(s, normalize(-light.direction_cos_outer.xyz), radiance * pi); }
        case 3u: { return radiance * s.albedo; }
        default: { return shadePunctual(s, index); }
    }
}

// Every light, in order, unshadowed.
fn shadeLights(s: Surface) -> vec3f {
    var color = vec3f(0.0);
    for (var i = 0u; i < min(lighting.count, max_lights); i++) {
        color += shadeLight(s, i);
    }
    return color;
}
