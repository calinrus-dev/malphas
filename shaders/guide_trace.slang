// Rays of the World Cache through the scene: hardware ray queries, or boxes, spheres and distance volumes without them.
#include "sdf_surface.slang"
#include "voxel_grid.slang"

#ifndef USE_HW_RAY_QUERY
SdfScene guide_scene() {
    SdfScene s;
    s.clipmap     = spc.bda_sdf_clipmap;
    s.nodes       = 0ULL;
    s.instances   = spc.bda_instances;
    s.metas       = spc.bda_inst_meta;
    s.mesh_assets = spc.bda_mesh_assets;
    s.count       = spc.scene_slots;
    return s;
}

// True if the ray reaches the bounding sphere of an instance that takes part in lighting before far_t.
bool guide_reaches(uint j, float3 ro, float3 rd, float far_t) {
    SiriusInstanceMetaGPU m = spc.bda_inst_meta[j];
    if (m.flags == 0u || (m.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) return false;
    float4 sphere = spc.bda_instances[j].bound_sphere;
    float3 oc = ro - sphere.xyz;
    float b = dot(oc, rd), r = max(sphere.w, 0.05f) + 0.04f, c = dot(oc, oc) - r * r, disc = b * b - c;
    return (c <= 0.0f || b <= 0.0f) && disc >= 0.0f && max(0.0f, -b - sqrt(max(disc, 0.0f))) <= far_t;
}

// A march for the meshes whose box says nothing: those with rooms, which can also shade themselves.
bool guide_march(float3 ro, float3 rd, float t_end, out float t) {
    t = 1.65f * sdf_voxel_size((SdfClipmapHeader64*)spc.bda_sdf_clipmap, ro);
    return sdf_trace(spc.bda_sdf_clipmap, ro, rd, t_end, t);
}

// Only packs have an index. Past this many slots a full scan per ray costs more than a march of the clipmap, which blurs
// walls thinner than a voxel. tests/test_guide_bvh.c covers both sides of the limit. DIRTY_AABB_CAPACITY has the same value
// but is unrelated.
static const uint GUIDE_SCAN_SLOTS = 8192u;

bool guide_marches(uint inst_cap) {
    return uint64_t(spc.guide_nodes) == 0ULL && inst_cap > GUIDE_SCAN_SLOTS && spc.bda_sdf_clipmap != 0ULL;
}

// Closest surface that the clipmap shows. An exact shape does not end its own rays. Other origins start past their voxel.
// field_trace also returns false when a ray runs out of its 72 steps or leaves the clipmap, about 30 m from its center along
// an axis. Callers take that as a miss: a shadow ray is unoccluded, sirius_guide bounces see the sky, and bounce_probe keeps the probe where it was.
bool guide_field(SdfScene s, float3 ro, float3 rd, uint ignore_inst, out float t, out uint slot, out float3 n) {
    t = instance_is_exact(s, ignore_inst) ? 0.0f : 1.65f * sdf_voxel_size((SdfClipmapHeader64*)s.clipmap, ro);
    return field_trace(s, ro, rd, 64.0f, t, slot, n);
}

// Moves p onto the surface of the closest instance and gives its normal. False if its box stands for it, or if it is not
// there.
bool guide_volume_surface(uint j, inout float3 p, out float3 out_n) {
    out_n = float3(0.0f, 1.0f, 0.0f);
    SiriusInstanceXformGPU xf = spc.bda_instances[j];
    uint mesh = spc.bda_inst_meta[j].mesh_asset_id;
    float3 at, unused, scale = instance_ray(xf, p, out_n, at, unused);
    uint64_t volume = ((SiriusMeshAssetGPU*)spc.bda_mesh_assets)[(mesh < 2048u) ? mesh : 0u].volume_bda;
    if (volume == 0ULL) return false;
    float cell, c, step = ((MeshVolumeHeader32*)volume)[0].cell;
    float d = mesh_volume_metres(volume, at, scale, cell);
    if (d > 2.0f * sdf_voxel_size((SdfClipmapHeader64*)spc.bda_sdf_clipmap, p)) return false;
    // The distance has no sign, but p is still in front of the surface, where it grows away from it.
    float3 n;
    for (uint k = 0u; k < 3u; ++k) {
        float3 o = float3(0.0f);
        o[k] = step;
        n[k] = mesh_volume_metres(volume, at + o, scale, c) - mesh_volume_metres(volume, at - o, scale, c);
    }
    out_n = sirius_xform_normal(xf, n);
    p -= out_n * d;
    return true;
}
#endif

// Shadow ray test: Tier 1 hardware VK_KHR_ray_query per-triangle BVH, Tier 0 analytic fallback
bool test_shadow_ray_sirius(float3 ro, float3 rd, uint ignore_inst, uint inst_cap) {
    if (voxels_occlude(spc.bda_sirius_globals, ro, rd, 64.0f)) return true;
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
    SdfScene scene = guide_scene();
    bool volumes = false; // Needs the march. From then on, other volumes along the ray change nothing.
    float t;
    float3 n;
    uint slot;
    if (guide_marches(inst_cap)) return guide_field(scene, ro, rd, ignore_inst, t, slot, n);
    GuideRay ray = guide_ray(rd, inst_cap);
    while (ray.cursor < ray.end) {
        uint j = guide_candidate(ray, ro, 1e20f);
        if (j >= inst_cap || (volumes && instance_needs_volume(scene, j)) || !guide_reaches(j, ro, rd, 1e20f) || (spc.bda_inst_meta[j].flags & MESH_SKYLIGHT) != 0u) continue;
        uint shape = exact_shape(scene, j, ro, rd, t, n);
        if (shape == SHAPE_MET && j != ignore_inst) return true;
        volumes = volumes || shape == SHAPE_VOLUME;
        if (volumes && uint64_t(spc.guide_nodes) != 0ULL) break; // The index lists these meshes last.
    }
    return volumes && guide_march(ro, rd, 64.0f, t);
#endif
}

// Secondary GI bounce ray intersection: Tier 1 hardware per-triangle BVH, Tier 0 analytic fallback
bool trace_mesh_ray(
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
    SdfScene scene = guide_scene();
    float best_t = 1e20f, t;
    float3 n;
    bool volumes = false;
    GuideRay ray = guide_ray(rd, inst_cap);
    bool marches = guide_marches(inst_cap);
    float3 field_p = ro;
    if (marches) {
        uint slot;
        if (!guide_field(scene, ro, rd, ignore_inst, t, slot, n)) return false;
        field_p = ro + rd * t;
        if (slot == BVH_NONE) {
            // The field is a voxel off. Ask the instance there for the exact point.
            slot = sdf_instance(scene.clipmap, field_p);
            if (slot >= inst_cap) return false;
            float at;
            if (!guide_volume_surface(slot, field_p, n)) {
                if (exact_shape(scene, slot, ro, rd, at, n) == SHAPE_MET && abs(at - t) < 2.0f * sdf_voxel_size((SdfClipmapHeader64*)scene.clipmap, field_p)) {
                    field_p = ro + rd * at;
                } else {
                    n = sample_sdf_normal(scene.clipmap, field_p);
                }
            }
            if (dot(n, rd) > 0.0f) n = -n;
        }
        best_t = t;
        out_hit_inst = slot;
        out_hit_n = n;
        ray.cursor = ray.end;
    }
    while (ray.cursor < ray.end) {
        uint j = guide_candidate(ray, ro, best_t);
        if (j >= inst_cap || (volumes && instance_needs_volume(scene, j)) || !guide_reaches(j, ro, rd, best_t)) continue;
        uint shape = exact_shape(scene, j, ro, rd, t, n);
        volumes = volumes || shape == SHAPE_VOLUME;
        if (volumes && uint64_t(spc.guide_nodes) != 0ULL) break; // The index lists these meshes last.
        if (shape == SHAPE_MET && j != ignore_inst && (t < best_t || (t == best_t && j < out_hit_inst))) {
            best_t = t;
            out_hit_inst = j;
            out_hit_n = n;
        }
    }
    bool found = best_t < 1e20f;
    out_hit_p = marches ? field_p : ro + rd * (found ? best_t : 0.0f);
    // Boxes are exact above. For meshes with rooms, the distance field tells how far the ray gets.
    if (volumes && guide_march(ro, rd, min(best_t, 64.0f), t)) {
        float3 p = ro + rd * t;
        uint j = sdf_instance(spc.bda_sdf_clipmap, p);
        if (j < inst_cap && guide_volume_surface(j, p, n)) {
            found = true;
            out_hit_inst = j;
            out_hit_p = p;
            out_hit_n = (dot(n, rd) > 0.0f) ? -n : n;
        }
    }
    if (!found) return false;
    uint material = spc.bda_inst_meta[out_hit_inst].material_id;
    out_hit_mat = (material != 0u) ? material : (out_hit_inst + 1u);
    return true;
#endif
}

// The closest mesh or voxel. A voxel gives its slot in the instance table, past inst_cap.
bool trace_scene_ray(
    float3 ro, float3 rd, uint ignore_inst, uint inst_cap,
    out uint out_hit_inst, out float3 out_hit_p, out float3 out_hit_n, out uint out_hit_mat, out float3 out_uv_lod
) {
    bool met = trace_mesh_ray(ro, rd, ignore_inst, inst_cap, out_hit_inst, out_hit_p, out_hit_n, out_hit_mat, out_uv_lod);
    float to = met ? dot(out_hit_p - ro, rd) : 64.0f;
    float3 n;
    uint voxel = voxel_grid_trace(voxel_grid_address(spc.bda_sirius_globals), ro, rd, false, to, n);
    if (voxel == VOXEL_NONE) return met;
    out_hit_inst = voxel;
    out_hit_p    = ro + rd * to;
    out_hit_n    = n;
    out_hit_mat  = 0u; // guide_surface reads the color of the instance
    return true;
}

SiriusSurfaceHit guide_surface(uint inst, uint mat, float3 uv_lod) {
    SiriusInstanceMetaGPU meta = spc.bda_inst_meta[inst];
    if ((meta.flags & INSTANCE_VOXEL_ARGB) != 0u) {
        GpuMaterial32 m = voxel_instance_material(meta);
        SiriusSurfaceHit hit = (SiriusSurfaceHit)0;
        hit.albedo    = m.albedo;
        hit.emissive  = m.emissive;
        hit.roughness = m.roughness;
        hit.metallic  = m.metallic;
        return hit;
    }
    return sirius_load_secondary_surface(
        spc.bda_sirius_globals, meta.entity_id, mat, uv_lod.xy, max(uv_lod.z, 2.0f), uv_lod.z
    );
}
