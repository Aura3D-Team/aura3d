// Tone mappers for the examples: from scene-referred light, any value from 0 up, to what a display shows, 0 to 1. Each
// takes and returns linear colors: an sRGB target encodes them. Not part of zender or the framework: copy them.

// Khronos PBR Neutral: keeps base colors as they are up to about 0.8, then rolls highlights off to white.
// https://github.com/KhronosGroup/ToneMapping/tree/main/PBR_Neutral
fn toneMapNeutral(color_in: vec3f) -> vec3f {
    let start_compression = 0.8 - 0.04;
    let desaturation = 0.15;
    let x = min(color_in.r, min(color_in.g, color_in.b));
    let offset = select(0.04, x - 6.25 * x * x, x < 0.08);
    var color = color_in - offset;
    let peak = max(color.r, max(color.g, color.b));
    if (peak < start_compression) {
        return color;
    }
    let d = 1.0 - start_compression;
    let new_peak = 1.0 - d * d / (peak + d - start_compression);
    color *= new_peak / peak;
    let g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0);
    return mix(color, vec3f(new_peak), g);
}

// Stephen Hill's fit of the ACES reference rendering and output transforms, for sRGB displays.
// https://github.com/TheRealMJP/BakingLab/blob/master/BakingLab/ACES.hlsl
fn toneMapAces(color: vec3f) -> vec3f {
    let input = mat3x3f(vec3f(0.59719, 0.07600, 0.02840), vec3f(0.35458, 0.90834, 0.13383), vec3f(0.04823, 0.01566, 0.83777));
    let output = mat3x3f(vec3f(1.60475, -0.10208, -0.00327), vec3f(-0.53108, 1.10813, -0.07276), vec3f(-0.07367, -0.00605, 1.07602));
    let v = input * color;
    let fitted = (v * (v + 0.0245786) - 0.000090537) / (v * (0.983729 * v + 0.4329510) + 0.238081);
    return clamp(output * fitted, vec3f(0.0), vec3f(1.0));
}

// AgX (Troy Sobotka), with Benjamin Wrensch's polynomial fit of its base contrast curve. It desaturates highlights
// toward white the way film does, where per-channel curves turn bright colors into pure hues.
// https://iolite-engine.com/blog_posts/minimal_agx_implementation
fn agxContrast(x: vec3f) -> vec3f {
    let x2 = x * x;
    let x4 = x2 * x2;
    return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
}

fn toneMapAgx(color: vec3f) -> vec3f {
    let inset = mat3x3f(vec3f(0.842479062253094, 0.0423282422610123, 0.0423756549057051),
                        vec3f(0.0784335999999992, 0.878468636469772, 0.0784336),
                        vec3f(0.0792237451477643, 0.0791661274605434, 0.879142973793104));
    let outset = mat3x3f(vec3f(1.19687900512017, -0.0528968517574562, -0.0529716355144438),
                         vec3f(-0.0980208811401368, 1.15190312990417, -0.0980434501171241),
                         vec3f(-0.0990297440797205, -0.0989611768448433, 1.15107367264116));
    let min_ev = -12.47393;
    let max_ev = 4.026069;
    var v = inset * color;
    v = clamp(log2(max(v, vec3f(1e-10))), vec3f(min_ev), vec3f(max_ev));
    v = (v - min_ev) / (max_ev - min_ev);
    v = outset * agxContrast(v);
    // The curve's output is display-encoded (gamma 2.2); the window wants linear.
    return pow(clamp(v, vec3f(0.0), vec3f(1.0)), vec3f(2.2));
}
