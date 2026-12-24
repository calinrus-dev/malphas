// The shapes behind the distance field, for rays without ray queries: a box or a sphere says exactly where a ray meets it.
#include "mesh_flags.slang"
#include "mesh_volume.slang"
#include "sdf_sample.slang"

struct SdfScene {
    uint64_t          clipmap;
    GpuInstanceXform* instances;
    GpuInstanceMeta*  metas;
    uint64_t          mesh_assets;
};

// Takes a ray to the space of an instance. Returns the scale of its axes, zero for a flattened one.
float3 instance_ray(GpuInstanceXform xf, float3 ro, float3 rd, out float3 lo, out float3 ld) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 dro = ro - float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float det = dot(c0, n0);
    float3 size2 = float3(dot(c0, c0), dot(c1, c1), dot(c2, c2));
    lo = float3(0.0f);
    ld = float3(0.0f);
    if (det * det <= 1e-12f * size2.x * size2.y * size2.z) return float3(0.0f);
    lo = float3(dot(n0, dro), dot(n1, dro), dot(n2, dro)) / det;
    ld = float3(dot(n0, rd),  dot(n1, rd),  dot(n2, rd))  / det;
    return sqrt(size2);
}

// Where a ray in mesh space meets the box of a mesh, with the outward normal: the front of the face where it enters or,
// if it starts inside or the mesh lacks that face, the back of the one where it leaves.
bool mesh_box(GpuMeshBounds32 box, float3 lo, float3 ld, out float t, out float3 n) {
    float3 inv = 1.0f / select(abs(ld) > 1e-7f, ld, float3(1e-7f));
    float3 t0 = (box.min_p - lo) * inv, t1 = (box.max_p - lo) * inv;
    float3 near_t = min(t0, t1), far_t = max(t0, t1);
    float enter = max(near_t.x, max(near_t.y, near_t.z)), leave = min(far_t.x, min(far_t.y, far_t.z));
    t = 0.0f;
    n = float3(0.0f, 1.0f, 0.0f);
    if (leave < max(enter, 0.008f)) return false;
    for (uint end = 0u; end < 2u; ++end) {
        float3 at = (end == 0u) ? near_t : far_t;
        t = (end == 0u) ? enter : leave;
        uint k = (at.x == t) ? 0u : ((at.y == t) ? 1u : 2u);
        bool high = (inv[k] > 0.0f) == (end == 1u);
        if (t <= 0.008f || (box.open_faces & (1u << (2u * k + (high ? 1u : 0u)))) != 0u) continue;
        n = float3(0.0f);
        n[k] = high ? 1.0f : -1.0f;
        return true;
    }
    return false;
}

static const uint SHAPE_MISSED = 0u, SHAPE_MET = 1u, SHAPE_VOLUME = 2u;

// Where a ray meets an instance. SHAPE_VOLUME: it crosses the box of a mesh whose volume knows better.
uint instance_shape(SdfScene s, uint slot, float3 ro, float3 rd, out float t, out float3 n) {
    t = 0.0f;
    n = float3(0.0f, 1.0f, 0.0f);
    GpuInstanceMeta m = s.metas[slot];
    GpuInstanceXform xf = s.instances[slot];
    float3 lo, ld, scale = instance_ray(xf, ro, rd, lo, ld);
    if (scale.x == 0.0f) return SHAPE_MISSED;
    if ((m.flags & MESH_SPHERE_PROXY) != 0u) {
        float a = max(dot(ld, ld), 1e-8f), b = dot(lo, ld), disc = b * b - a * (dot(lo, lo) - 0.25f);
        if (disc < 0.0f) return SHAPE_MISSED;
        t = (-b - sqrt(disc)) / a;
        if (t <= 0.008f) t = (-b + sqrt(disc)) / a;
        if (t <= 0.008f) return SHAPE_MISSED;
        n = lo + ld * t;
    } else {
        GpuMeshBounds32 box = (GpuMeshBounds32)0;
        box.min_p = float3(-0.5f);
        box.max_p = float3(0.5f);
        uint64_t volume = 0ULL;
        if (s.mesh_assets != 0ULL) {
            GpuMeshAsset* mesh = (GpuMeshAsset*)s.mesh_assets + ((m.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? m.mesh_asset_id : 0u);
            if (mesh[0].meshlet_bounds_bda != 0ULL) box = ((GpuMeshBounds32*)mesh[0].meshlet_bounds_bda)[0];
            volume = mesh[0].volume_bda;
        }
        if (!mesh_box(box, lo, ld, t, n)) return SHAPE_MISSED;
        if (volume != 0ULL && s.clipmap != 0ULL && mesh_volume_fits(scale)) return SHAPE_VOLUME;
    }
    n = sirius_xform_normal(xf, n);
    return SHAPE_MET;
}

// The surface where a march through the distance field ended, t along the ray. The field is a voxel off and rounds the
// corners of a room, which the World Cache does not know: ask the instance there for the exact point.
SiriusSurfaceHit sdf_surface(SdfScene s, float3 ro, float3 rd, float t, SiriusGlobalsGPU* scene, out float3 p, out float3 n) {
    p = ro + rd * t;
    uint slot = sdf_instance(s.clipmap, p);
    bool known = slot < scene[0].pad.w;
    slot = known ? slot : 0u;
    float at;
    if (known && instance_shape(s, slot, ro, rd, at, n) == SHAPE_MET && abs(at - t) < 2.0f * sdf_voxel_size((SdfClipmapHeader64*)s.clipmap, p)) {
        p = ro + rd * at;
    } else {
        n = sample_sdf_normal(s.clipmap, p);
        if (dot(n, rd) > 0.0f) n = -n;
    }
    // A box or a voxel has no UVs, so textures give their mean.
    GpuInstanceMeta m = s.metas[slot];
    SiriusSurfaceHit hit = sirius_load_secondary_surface(
        scene, m.entity_id, (m.material_id != 0u) ? m.material_id : (slot + 1u), float2(0.0f), 16.0f, 16.0f
    );
    if (!known) { hit.albedo = float3(0.5f); hit.emissive = float3(0.0f); }
    hit.albedo = min(hit.albedo, float3(0.95f));
    return hit;
}
