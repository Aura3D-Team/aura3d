// The PBR example: every light, tone mapped straight into the window.

// #include "../common/lit.wgsl"

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    return vec4f(toneMapNeutral(shadeLights(surfaceOf(in)) + emissiveOf(in)), 1.0);
}
