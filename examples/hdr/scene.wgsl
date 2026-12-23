// The lit pass of the HDR example, linear and unclamped into a half-float target. Tone mapping comes later, in
// present.wgsl, after bloom.

// #include "../common/lit.wgsl"

@fragment
fn fs_main(in: Varyings) -> @location(0) vec4f {
    return vec4f(shadeLights(surfaceOf(in)) + emissiveOf(in), 1.0);
}
