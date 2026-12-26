// The shapes behind the distance field, for rays without ray queries: a box or a sphere says exactly where a ray meets it.
#include "mesh_flags.slang"
#include "mesh_volume.slang"
#include "sdf_sample.slang"

// Match GuideNode32. Packed transforms stay fixed until the mesh pool is replaced.
struct GuideNode32 {
    float3 lo;
    uint escape;
    float3 hi;
    uint slot;
};

struct SdfScene {
    uint64_t          clipmap;
    uint64_t          nodes; // BVH of the instances that a box or a sphere describes in full
    GpuInstanceXform* instances;
    GpuInstanceMeta*  metas;
    uint64_t          mesh_assets;
    uint              count;
};

SdfScene sdf_scene(uint64_t clipmap, GpuInstanceXform* instances, GpuInstanceMeta* metas, uint64_t mesh_assets, SiriusGlobalsGPU* globals) {
    SdfScene s;
    s.clipmap     = clipmap;
    s.nodes       = 0ULL;
    s.instances   = instances;
    s.metas       = metas;
    s.mesh_assets = mesh_assets;
    s.count       = 0u;
    if (globals != nullptr) {
        s.count = globals[0].pad.w;
        FrameExt320* ext = (FrameExt320*)globals[0].bda_radiance_staging;
        if (ext != nullptr) s.nodes = ext[0].bda_solid_nodes;
    }
    return s;
}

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
// if it starts inside or the mesh lacks that face, the back of the one where it leaves. A hull has no back.
bool mesh_box(GpuMeshBounds32 box, float3 lo, float3 ld, out float t, out float3 n) {
    float3 inv = 1.0f / select(abs(ld) > 1e-7f, ld, float3(1e-7f));
    float3 t0 = (box.min_p - lo) * inv, t1 = (box.max_p - lo) * inv;
    float3 near_t = min(t0, t1), far_t = max(t0, t1);
    float enter = max(near_t.x, max(near_t.y, near_t.z)), leave = min(far_t.x, min(far_t.y, far_t.z));
    t = 0.0f;
    n = float3(0.0f, 1.0f, 0.0f);
    if (leave < max(enter, 0.008f)) return false;
    uint ends = (box.open_faces == MESH_HULL) ? 1u : 2u;
    for (uint end = 0u; end < ends; ++end) {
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

static const uint SHAPE_MISSED = 0u, SHAPE_MET = 1u, SHAPE_VOLUME = 2u, SHAPE_TURNED = 3u;

// A box that is turned in its own mesh has a volume, which rounds its edges. A mesh of 12 triangles is met exactly instead.
static const uint TURNED_BOX_INDICES = 36u;

// Where a ray meets an instance. SHAPE_VOLUME: it crosses the box of a mesh whose volume knows better. SHAPE_TURNED: ask
// turned_box.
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
        uint indices = 0u;
        if (s.mesh_assets != 0ULL) {
            GpuMeshAsset* mesh = (GpuMeshAsset*)s.mesh_assets + ((m.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? m.mesh_asset_id : 0u);
            if (mesh[0].meshlet_bounds_bda != 0ULL) box = ((GpuMeshBounds32*)mesh[0].meshlet_bounds_bda)[0];
            volume = mesh[0].volume_bda;
            indices = mesh[0].index_count;
        }
        if (!mesh_box(box, lo, ld, t, n)) return SHAPE_MISSED;
        if (volume != 0ULL && s.clipmap != 0ULL) return (indices == TURNED_BOX_INDICES) ? SHAPE_TURNED : SHAPE_VOLUME;
    }
    n = sirius_xform_normal(xf, n);
    return SHAPE_MET;
}

GpuMeshAsset* instance_mesh(SdfScene s, uint slot) {
    uint mesh = s.metas[slot].mesh_asset_id;
    return (GpuMeshAsset*)s.mesh_assets + ((mesh < MAX_MESH_ASSETS_GPU) ? mesh : 0u);
}

// Whether only the volume of an instance says where its surface is.
bool instance_needs_volume(SdfScene s, uint slot) {
    bool needs = false;
    if (s.mesh_assets != 0ULL) {
        GpuMeshAsset* mesh = instance_mesh(s, slot);
        needs = mesh[0].volume_bda != 0ULL && mesh[0].index_count != TURNED_BOX_INDICES;
    }
    return needs;
}

// Whether exact_shape gives the surface itself. The triangles of a sphere lie inside it, so spheres do not count.
bool instance_is_exact(SdfScene s, uint slot) {
    // Separate guards prevent llvmpipe SIMD from speculating on nullable BDA pointers.
    if (slot == SDF_NONE) return false;
    if (s.metas == nullptr) return false;
    if (s.instances == nullptr) return false;
    if (slot >= s.count) return false;
    GpuInstanceMeta m = s.metas[slot];
    if (m.flags == 0u) return false;
    return (m.flags & MESH_SPHERE_PROXY) == 0u && !instance_needs_volume(s, slot);
}

// Where a ray meets the triangles of a turned box, with the normal by winding.
bool turned_box(SdfScene s, uint slot, float3 ro, float3 rd, out float t, out float3 n) {
    t = 1e20f;
    n = float3(0.0f);
    if (s.mesh_assets == 0ULL) return false;
    GpuInstanceXform xf = s.instances[slot];
    GpuMeshAsset* mesh = instance_mesh(s, slot);
    if (mesh[0].index_bda == 0ULL || mesh[0].vertex_pos_bda == 0ULL) return false;
    uint* idxs = (uint*)mesh[0].index_bda;
    float3* verts = (float3*)mesh[0].vertex_pos_bda;
    float3 lo, ld, face = float3(0.0f);
    instance_ray(xf, ro, rd, lo, ld);
    for (uint i = 0u; i < TURNED_BOX_INDICES; i += 3u) {
        float3 a = verts[idxs[i]], ab = verts[idxs[i + 1u]] - a, ac = verts[idxs[i + 2u]] - a;
        float3 out_n = cross(ab, ac), ao = lo - a, q = cross(ao, ld);
        float det = -dot(ld, out_n);
        if (!(abs(det) > 1e-12f)) continue;
        float u = dot(ac, q) / det, v = -dot(ab, q) / det, at = dot(ao, out_n) / det;
        if (!(u >= 0.0f && v >= 0.0f && u + v <= 1.0f && at > 0.008f && at < t)) continue;
        t = at;
        face = out_n;
    }
    n = sirius_xform_normal(xf, face);
    return t < 1e20f;
}

// instance_shape with turned boxes resolved.
uint exact_shape(SdfScene s, uint slot, float3 ro, float3 rd, out float t, out float3 n) {
    uint shape = instance_shape(s, slot, ro, rd, t, n);
    if (shape == SHAPE_TURNED) shape = turned_box(s, slot, ro, rd, t, n) ? SHAPE_MET : SHAPE_MISSED;
    return shape;
}

static const uint BVH_NONE = 0xFFFFFFFFu;

// Closest instance that a ray meets before `to`, or any of them. Boxes that end before `from` are skipped.
uint bvh_trace(SdfScene s, float3 ro, float3 rd, float from, inout float to, bool any_hit, out float3 n) {
    uint found = BVH_NONE;
    float last = to;
    n = -rd;
    if (s.nodes != 0ULL) {
        GuideNode32* nodes = (GuideNode32*)s.nodes;
        float3 inv = 1.0f / select(abs(rd) > 1e-7f, rd, float3(1e-7f));
        uint end = nodes[0].escape;
        for (uint i = 0u; i < end;) {
            // Two 16-byte loads, as in guide_candidate.
            float4* node = (float4*)(nodes + i);
            float4 lo_escape = loadAligned<16>(node), hi_slot = loadAligned<16>(node + 1);
            float3 a = (lo_escape.xyz - ro) * inv, b = (hi_slot.xyz - ro) * inv, lo = min(a, b), hi = max(a, b);
            float enter = max(max(from, lo.x), max(lo.y, lo.z)), leave = min(min(to, hi.x), min(hi.y, hi.z));
            if (enter > leave) { i = asuint(lo_escape.w); continue; }
            ++i;
            uint slot = asuint(hi_slot.w);
            if (slot == BVH_NONE) continue;
            GpuInstanceMeta m = s.metas[slot];
            if (m.flags == 0u || (m.flags & (MESH_SKYLIGHT | INSTANCE_EMPTY_COVERAGE)) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
            float t;
            float3 at_n;
            if (instance_shape(s, slot, ro, rd, t, at_n) == SHAPE_MET && t < to) {
                if ((m.flags & MESH_SPHERE_PROXY) != 0u) {
                    // The triangles of a sphere lie inside it. A sphere around an end of the ray is the surface there.
                    float3 first, step;
                    instance_ray(s.instances[slot], ro, rd, first, step);
                    float3 end_p = first + step * last;
                    if (min(dot(first, first), dot(end_p, end_p)) < 0.25f) continue;
                }
                to = t;
                n = at_n;
                found = slot;
                if (any_hit) break;
            }
        }
    }
    return found;
}

// Where a ray meets the distance field from t on. The nearest voxel moves a face by up to 0.87 voxels, so where the
// field meets an exact instance, its shape decides. Any other surface leaves `slot` at BVH_NONE.
// One flat loop avoids nesting sdf_trace inside an exact-shape skip loop across inlined call sites.
bool field_trace(SdfScene s, float3 ro, float3 rd, float t_end, inout float t, out uint slot, out float3 n) {
    slot = BVH_NONE;
    n = -rd;
    if (s.clipmap == 0ULL) return false;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)s.clipmap;
    if (hdr[0].flags == 0u) return false;
    SdfField field = sdf_field(s.clipmap);
    bool beside = true;
    for (uint st = 0u; st < 72u && t < t_end; ++st) {
        float3 p = ro + rd * t;
        uint cas;
        float d = sample_sdf(field, p, cas);
        if (cas >= 3u) return false;
        float eps = 0.015f * float(1u << cas);
        float voxel = field.base_voxel * float(1u << cas);
        if (d <= eps) {
            if (!beside || d < -0.6f * voxel || dot(sdf_gradient(s.clipmap, p), rd) <= 0.0f) {
                uint near = sdf_instance(s.clipmap, p);
                if (!instance_is_exact(s, near)) return true;
                float at;
                float3 at_n;
                if (exact_shape(s, near, ro, rd, at, at_n) == SHAPE_MET && at <= min(t + voxel, t_end)) {
                    t = at;
                    slot = near;
                    n = at_n;
                    return true;
                }
            }
            t += 0.5f * voxel;
        } else {
            beside = false;
            t += sdf_step(d, voxel);
        }
    }
    return false;
}

// Where a ray meets the scene: boxes and spheres at any distance, the distance field up to the border of the clipmap.
bool scene_trace(SdfScene s, float3 ro, float3 rd, float t_end, inout float t, out uint slot, out float3 n) {
    float to = t_end;
    uint solid = bvh_trace(s, ro, rd, t, to, false, n);
    float3 field_n;
    if (field_trace(s, ro, rd, to, t, slot, field_n)) {
        n = field_n;
        return true;
    }
    t = to;
    slot = solid;
    return slot != BVH_NONE;
}

// The field ends two voxels before t_max, where a surface at the end of the ray would count. A thin wall there needs the BVH.
bool scene_visible(SdfScene s, float3 ro, float3 rd, float t_max) {
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)s.clipmap;
    if (s.clipmap == 0ULL) return true;
    if (hdr[0].flags == 0u) return true;
    float t_end = t_max - 2.0f * sdf_voxel_size(hdr, ro + rd * t_max);
    float t = 0.0f, to = t_max - 0.01f;
    uint slot;
    float3 n;
    return bvh_trace(s, ro, rd, 0.0f, to, true, n) == BVH_NONE && !field_trace(s, ro, rd, t_end, t, slot, n);
}

// Where a ray from the surface of an instance starts. An exact shape does not end its own rays, so two centimetres will do.
float3 scene_origin(SdfScene s, uint slot, float3 p, float3 n) {
    return instance_is_exact(s, slot) ? p + n * 0.02f : sdf_origin(s.clipmap, p, n);
}

// The surface where scene_trace ended, t along the ray. The BVH gives the instance and the normal. The field is a voxel
// off and rounds the corners of a room, which the World Cache does not know: ask the instance there for the exact point.
SiriusSurfaceHit sdf_surface(SdfScene s, float3 ro, float3 rd, float t, uint slot, SiriusGlobalsGPU* scene, out float3 p, inout float3 n) {
    p = ro + rd * t;
    bool exact = slot != BVH_NONE;
    if (!exact) slot = sdf_instance(s.clipmap, p);
    bool known = slot < scene[0].pad.w;
    slot = known ? slot : 0u;
    float at;
    if (!exact && known && exact_shape(s, slot, ro, rd, at, n) == SHAPE_MET && abs(at - t) < 2.0f * sdf_voxel_size((SdfClipmapHeader64*)s.clipmap, p)) {
        p = ro + rd * at;
    } else if (!exact) {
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
