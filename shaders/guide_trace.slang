// Rays of the World Cache through the scene: hardware ray queries, or boxes, spheres and distance volumes without them.
#include "mesh_volume.slang"
#include "sdf_sample.slang"

#ifndef USE_HW_RAY_QUERY
// Takes a ray to the space of an instance. Returns the scale of its axes, zero for a flattened one.
float3 guide_local(SiriusInstanceXformGPU xf, float3 ro, float3 rd, out float3 lo, out float3 ld) {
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
bool guide_box(uint mesh_id, float3 lo, float3 ld, out float t, out float3 n) {
    float3 bmin = float3(-0.5f), bmax = float3(0.5f);
    uint open_faces = 0u;
    if (spc.bda_mesh_assets != 0ULL) {
        SiriusMeshAssetGPU* mtbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
        uint mid = (mesh_id < 2048u) ? mesh_id : 0u;
        if (mtbl[mid].meshlet_bounds_bda != 0ULL) {
            SiriusMeshBounds32* mb = (SiriusMeshBounds32*)mtbl[mid].meshlet_bounds_bda;
            bmin = mb[0].min_p; bmax = mb[0].max_p; open_faces = mb[0].open_faces;
        }
    }
    float3 inv = 1.0f / select(abs(ld) > 1e-7f, ld, float3(1e-7f));
    float3 t0 = (bmin - lo) * inv, t1 = (bmax - lo) * inv;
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
        if (t <= 0.008f || (open_faces & (1u << (2u * k + (high ? 1u : 0u)))) != 0u) continue;
        n = float3(0.0f);
        n[k] = high ? 1.0f : -1.0f;
        return true;
    }
    return false;
}

// Distance volume of a mesh in an instance of this scale, 0 if its box stands for it.
uint64_t guide_volume(uint mesh_id, float3 scale) {
    if (spc.bda_mesh_assets == 0ULL || spc.bda_sdf_clipmap == 0ULL || !mesh_volume_fits(scale)) return 0ULL;
    return ((SiriusMeshAssetGPU*)spc.bda_mesh_assets)[(mesh_id < 2048u) ? mesh_id : 0u].volume_bda;
}

// The mesh with a volume whose surface is closest to p, within two voxels of the distance field. Moves p onto it.
uint guide_volume_at(inout float3 p, uint inst_cap, out float3 out_n) {
    uint found = 0xFFFFFFFFu;
    float near_d = 2.0f * sdf_voxel_size((SdfClipmapHeader64*)spc.bda_sdf_clipmap, p), reach = near_d, cell = 1.0f;
    float3 at = float3(0.0f);
    uint64_t surface = 0ULL;
    out_n = float3(0.0f, 1.0f, 0.0f);
    GuideRay ray = guide_ray(out_n, inst_cap);
    while (ray.cursor < ray.end) {
        uint j = guide_candidate_near(ray, p, reach);
        if (j >= inst_cap) continue;
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
        if (m.flags == 0u || (m.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
        float3 lp, unused, scale = guide_local(spc.bda_instances[j], p, out_n, lp, unused);
        uint64_t volume = guide_volume(m.mesh_asset_id, scale);
        if (volume == 0ULL) continue;
        float c;
        float d = mesh_volume_distance(volume, lp, c) * c * min(scale.x, min(scale.y, scale.z));
        if (d < near_d) { near_d = d; found = j; at = lp; cell = c; surface = volume; }
    }
    if (found == 0xFFFFFFFFu) return found;
    // The distance has no sign, but p is still in front of the surface, where it grows away from it.
    float3 n;
    for (uint k = 0u; k < 3u; ++k) {
        float3 o = float3(0.0f);
        o[k] = cell;
        float c;
        n[k] = mesh_volume_distance(surface, at + o, c) - mesh_volume_distance(surface, at - o, c);
    }
    out_n = sirius_xform_normal(spc.bda_instances[found], n);
    p -= out_n * near_d;
    return found;
}
#endif

// Shadow ray test: Tier 1 hardware VK_KHR_ray_query per-triangle BVH, Tier 0 analytic fallback
bool test_shadow_ray_sirius(float3 ro, float3 rd, uint ignore_inst, uint inst_cap) {
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = 64.0f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT);
#else
    bool volumes = false;
    GuideRay ray = guide_ray(rd, inst_cap);
    while (ray.cursor < ray.end) {
        uint j = guide_candidate(ray, ro, 1e20f);
        if (j >= inst_cap) continue;
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
        if (m.flags == 0u || (m.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
        if ((m.flags & MESH_SKYLIGHT) != 0u) continue;

        SiriusInstanceXformGPU xf = spc.bda_instances[j];
        float3 oc = ro - xf.bound_sphere.xyz;
        float bs = dot(oc, rd);
        float rs = max(xf.bound_sphere.w, 0.05f) + 0.04f;
        float cs = dot(oc, oc) - rs * rs;
        if (cs > 0.0f && bs > 0.0f) continue;
        if (bs * bs - cs < 0.0f) continue;

        float3 lo, ld, scale = guide_local(xf, ro, rd, lo, ld);
        if (scale.x == 0.0f) continue;

        if ((m.flags & MESH_SPHERE_PROXY) != 0u) {
            float qa = dot(ld, ld), qb = dot(lo, ld), qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (j != ignore_inst && disc >= 0.0f && ((-qb + sqrt(disc)) / max(qa, 1e-8f)) > 0.008f) return true;
        } else {
            float t;
            float3 n;
            if (!guide_box(m.mesh_asset_id, lo, ld, t, n)) continue;
            if (guide_volume(m.mesh_asset_id, scale) != 0ULL) volumes = true;
            else if (j != ignore_inst) return true;
        }
    }
    // The box of a mesh with rooms says nothing, and the mesh can shade itself. Ask the distance field.
    return volumes && !sdf_visible(spc.bda_sdf_clipmap, ro, rd, 64.0f);
#endif
}

// Secondary GI bounce ray intersection: Tier 1 hardware per-triangle BVH, Tier 0 analytic fallback
bool trace_scene_ray(
    float3 ro, float3 rd, uint ignore_inst, uint inst_cap,
    out uint out_hit_inst, out float3 out_hit_p, out float3 out_hit_n, out uint out_hit_mat, out float3 out_uv_lod
) {
    out_hit_inst = 0u;
    out_hit_p = float3(0.0f, 0.0f, 0.0f);
    out_hit_n = float3(0.0f, 1.0f, 0.0f);
    out_hit_mat = 1u;
    out_uv_lod = float3(0, 0, 16); // Proxies have no UVs. Sample the coarsest available mip.
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = 64.0f;
    RayQuery<RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_FORCE_OPAQUE, 0xFFu, ray);
    q.Proceed();
    if (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT) return false;

    uint hit_i = q.CommittedInstanceID();
    uint prim  = q.CommittedPrimitiveIndex();
    float2 bc  = q.CommittedTriangleBarycentrics();
    float t    = q.CommittedRayT();

    SiriusInstanceMetaGPU m = spc.bda_inst_meta[hit_i];
    SiriusInstanceXformGPU xf = spc.bda_instances[hit_i];
    out_hit_inst = hit_i;
    out_hit_p    = ro + rd * t;
    out_hit_mat  = (m.material_id != 0u) ? m.material_id : (hit_i + 1u);

    float3 b = float3(1.0f - bc.x - bc.y, bc.x, bc.y);
    uint mid = (m.mesh_asset_id < 2048u) ? m.mesh_asset_id : 0u;
    if (spc.bda_mesh_assets != 0ULL) {
        SiriusMeshAssetGPU* mtbl = (SiriusMeshAssetGPU*)spc.bda_mesh_assets;
        SiriusMeshAssetGPU mesh = mtbl[mid];
        if (mesh.index_bda != 0ULL && prim * 3u + 2u < mesh.index_count) {
            uint* idxs = (uint*)mesh.index_bda;
            uint i0 = idxs[prim * 3u], i1 = idxs[prim * 3u + 1u], i2 = idxs[prim * 3u + 2u];
            if (mesh.vertex_attr_bda != 0ULL) {
                SiriusVertexAttr32* attrs = (SiriusVertexAttr32*)mesh.vertex_attr_bda;
                float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
                out_uv_lod = float3(attrs[i0].uv * b.x + attrs[i1].uv * b.y + attrs[i2].uv * b.z, 0.0f);
                out_hit_n = sirius_xform_normal(xf, sirius_front_normal(ln, (float3*)mesh.vertex_pos_bda, i0, i1, i2));
            } else if (mesh.vertex_pos_bda != 0ULL) {
                float3* verts = (float3*)mesh.vertex_pos_bda;
                float3 fn = cross(verts[i1] - verts[i0], verts[i2] - verts[i0]);
                out_hit_n = sirius_xform_normal(xf, fn);
            }
        }
    }
    return true;
#else
    float best_t = 1e20f;
    bool hit_any = false, volumes = false;

    GuideRay ray = guide_ray(rd, inst_cap);
    while (ray.cursor < ray.end) {
        uint j = guide_candidate(ray, ro, best_t);
        if (j >= inst_cap) continue;
        SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
        if (m.flags == 0u || (m.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;

        SiriusInstanceXformGPU xf = spc.bda_instances[j];
        float3 oc = ro - xf.bound_sphere.xyz;
        float bs = dot(oc, rd);
        float rs = max(xf.bound_sphere.w, 0.05f) + 0.04f;
        float cs = dot(oc, oc) - rs * rs;
        if (cs > 0.0f && bs > 0.0f) continue;
        float ds = bs * bs - cs;
        if (ds < 0.0f) continue;
        if (max(0.0f, -bs - sqrt(ds)) > best_t) continue;

        float3 lo, ld, scale = guide_local(xf, ro, rd, lo, ld);
        if (scale.x == 0.0f) continue;

        float t_hit = -1.0f;
        float3 ln = float3(0.0f, 1.0f, 0.0f);
        if ((m.flags & MESH_SPHERE_PROXY) != 0u) {
            float qa = dot(ld, ld), qb = dot(lo, ld), qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (disc >= 0.0f && j != ignore_inst) {
                float t = (-qb - sqrt(disc)) / max(qa, 1e-8f);
                if (t > 0.008f && t <= best_t) {
                    t_hit = t;
                    ln = normalize(lo + ld * t);
                }
            }
        } else {
            float t;
            if (!guide_box(m.mesh_asset_id, lo, ld, t, ln)) continue;
            if (guide_volume(m.mesh_asset_id, scale) != 0ULL) volumes = true;
            else if (j != ignore_inst) t_hit = t;
        }

        if (t_hit > 0.008f && (t_hit < best_t || (t_hit == best_t && j < out_hit_inst))) {
            best_t = t_hit;
            hit_any = true;
            out_hit_inst = j;
            out_hit_p = ro + rd * t_hit;
            out_hit_n = sirius_xform_normal(xf, ln);
            out_hit_mat = (m.material_id != 0u) ? m.material_id : (j + 1u);
        }
    }
    // Boxes are exact above. For meshes with rooms, the distance field tells how far the ray gets, and then which one it is.
    float t;
    if (volumes && sdf_trace(spc.bda_sdf_clipmap, ro, rd, min(best_t, 64.0f), t)) {
        float3 p = ro + rd * t, n;
        uint j = guide_volume_at(p, inst_cap, n);
        if (j < inst_cap) {
            hit_any = true;
            out_hit_inst = j;
            out_hit_p = p;
            out_hit_n = (dot(n, rd) > 0.0f) ? -n : n;
            out_hit_mat = (spc.bda_inst_meta[j].material_id != 0u) ? spc.bda_inst_meta[j].material_id : (j + 1u);
        }
    }
    return hit_any;
#endif
}
