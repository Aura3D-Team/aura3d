// One ray along +Z per thread, two apart on X: the distance of what it hits and the index of its instance, or -1.

enable wgpu_ray_query;

@group(0) @binding(0) var scene: acceleration_structure;
@group(0) @binding(1) var<storage, read_write> hits: array<vec2f>;

@compute @workgroup_size(1)
fn main(@builtin(global_invocation_id) id: vec3u) {
    var query: ray_query;
    rayQueryInitialize(&query, scene, RayDesc(0u, 0xffu, 0.01, 100.0, vec3f(f32(id.x) * 2.0, 0.0, -5.0), vec3f(0.0, 0.0, 1.0)));
    while (rayQueryProceed(&query)) {
    }
    let hit = rayQueryGetCommittedIntersection(&query);
    hits[id.x] = vec2f(-1.0, -1.0);
    if (hit.kind != RAY_QUERY_INTERSECTION_NONE) {
        hits[id.x] = vec2f(hit.t, f32(hit.instance_custom_data));
    }
}
