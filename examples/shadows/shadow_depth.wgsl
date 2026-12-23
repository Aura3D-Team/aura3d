// The depth-only pass: draws every caster from the sun, into one layer of the shadow map per cascade. No fragment
// stage, only depth.

// #include "mesh.wgsl"

// The cascade this pass draws: world to the sun's clip space.
struct Cascade {
    view_projection: mat4x4f,
}

// Mirrors `Instance` in lit.wgsl: the same objects serve both passes.
struct Instance {
    model: mat4x4f,
    normal: mat4x4f,
}

@group(1) @binding(0) var<uniform> cascade: Cascade;
@group(2) @binding(0) var<storage, read> instances: array<Instance>;

@vertex
fn vs_main(@builtin(vertex_index) index: u32, @builtin(instance_index) instance: u32) -> @builtin(position) vec4f {
    return cascade.view_projection * instances[instance].model * vec4f(meshPosition(index), 1.0);
}
