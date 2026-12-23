// A lit, textured mesh, for passes set up by `common.Lit`: the bindings, the vertex stages and the material lookup. The
// shader that includes this writes `fs_main`, and may add bindings to group 2 from 2 on.

// #include "mesh.wgsl"
// #include "pbr.wgsl"

struct Frame {
    view_projection: mat4x4f,
    camera_position: vec4f,
}

// Mirrors `common.MaterialUniform`.
struct Material {
    base_color: vec4f,
    emissive: vec3f,
    roughness: f32,
    metallic: f32,
    normal_scale: f32,
    alpha_cutoff: f32,
    maps: u32, // which of the maps below there are
}

const has_base_color_map: u32 = 1u;
const has_metallic_roughness_map: u32 = 2u;
const has_normal_map: u32 = 4u;
const has_emissive_map: u32 = 8u;

struct Instance {
    model: mat4x4f,
    // The upper 3x3 carries normals: transpose(inverse(model)).
    normal: mat4x4f,
}

@group(1) @binding(0) var<uniform> material: Material;
@group(1) @binding(1) var base_color_map: texture_2d<f32>;
@group(1) @binding(2) var metallic_roughness_map: texture_2d<f32>;
@group(1) @binding(3) var normal_map: texture_2d<f32>;
@group(1) @binding(4) var emissive_map: texture_2d<f32>;
@group(1) @binding(5) var material_sampler: sampler;

@group(2) @binding(0) var<uniform> frame: Frame;
@group(2) @binding(1) var<uniform> lighting: Lighting;

// `vs_main` reads the first, `vs_skinned` the others: two layouts of one group.
@group(3) @binding(0) var<storage, read> instances: array<Instance>;
@group(3) @binding(0) var<storage, read> joint_matrices: array<mat4x4f>;
@group(3) @binding(1) var<storage, read> vertex_joints: array<vec2u>; // four u16
@group(3) @binding(2) var<storage, read> vertex_weights: array<vec4f>;

struct Varyings {
    @builtin(position) clip: vec4f,
    @location(0) position: vec3f,
    @location(1) normal: vec3f,
    @location(2) uv: vec2f,
    @location(3) color: vec4f,
}

fn placed(index: u32, model: mat4x4f, normal: mat4x4f) -> Varyings {
    let world = model * vec4f(meshPosition(index), 1.0);
    return Varyings(frame.view_projection * world, world.xyz, (normal * vec4f(meshNormal(index), 0.0)).xyz, meshUv(index),
                    meshColor(index));
}

@vertex
fn vs_main(@builtin(vertex_index) index: u32, @builtin(instance_index) instance: u32) -> Varyings {
    return placed(index, instances[instance].model, instances[instance].normal);
}

@vertex
fn vs_skinned(@builtin(vertex_index) index: u32) -> Varyings {
    let joints = vertex_joints[index];
    let weights = vertex_weights[index];
    // From the bind pose to the world. Joints rarely scale unevenly, so normals take the same matrix.
    let skin = joint_matrices[joints.x & 0xffffu] * weights.x + joint_matrices[joints.x >> 16u] * weights.y
        + joint_matrices[joints.y & 0xffffu] * weights.z + joint_matrices[joints.y >> 16u] * weights.w;
    return placed(index, skin, skin);
}

// What to light at this pixel. Discards what the material cuts out. A map that is not there is not read: the branches are
// on a uniform, so all pixels of a draw take the same one, which `textureSample` needs.
fn surfaceOf(in: Varyings) -> Surface {
    var albedo = material.base_color * in.color;
    if ((material.maps & has_base_color_map) != 0u) {
        albedo *= textureSample(base_color_map, material_sampler, in.uv);
    }
    if (albedo.a < material.alpha_cutoff) {
        discard;
    }
    var normal = normalize(in.normal);
    if ((material.maps & has_normal_map) != 0u) {
        let texel = textureSample(normal_map, material_sampler, in.uv).rgb;
        normal = perturbNormal(normal, in.position, in.uv, texel, material.normal_scale);
    }
    var roughness = material.roughness;
    var metallic = material.metallic;
    if ((material.maps & has_metallic_roughness_map) != 0u) {
        let texel = textureSample(metallic_roughness_map, material_sampler, in.uv);
        roughness *= texel.g;
        metallic *= texel.b;
    }
    return Surface(albedo.rgb, normal, normalize(frame.camera_position.xyz - in.position), in.position, roughness, metallic);
}

fn emissiveOf(in: Varyings) -> vec3f {
    if ((material.maps & has_emissive_map) == 0u) {
        return material.emissive;
    }
    return material.emissive * textureSample(emissive_map, material_sampler, in.uv).rgb;
}
