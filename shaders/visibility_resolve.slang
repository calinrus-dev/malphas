// Fullscreen Visibility Buffer Resolve (Barycentric GGX PBR + Hardware RT ALPHA_MASK Shadows + Sirius RCPG GI + 0.00ms Picking).

#include "scene_common.slang"

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

float4 sample_bindless_pbr(uint slot, float2 uv, float2 ddx_uv, float2 ddy_uv) {
    return g_bindless_textures[NonUniformResourceIndex(slot)]
        .SampleGrad(g_bindless_samplers[1], uv, ddx_uv, ddy_uv);
}

struct ResolveVSOut {
    float4 sv_pos : SV_Position;
};

[shader("vertex")]
ResolveVSOut vs_resolve(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    ResolveVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    return o;
}

GpuMaterial32 load_pbr_material(uint material_id) {
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
        uint idx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterial32* mats = (GpuMaterial32*)pc.bda_sirius_globals[0].bda_materials;
        return mats[idx];
    }
    GpuMaterial32 fallback;
    uint idx = material_id % 6u;
    fallback.albedo = (idx == 1u) ? float3(0.42f, 0.62f, 0.92f)
        : (idx == 2u) ? float3(0.94f, 0.52f, 0.24f)
        : (idx == 3u) ? float3(0.18f, 0.80f, 0.58f)
        : (idx == 4u) ? float3(0.76f, 0.77f, 0.80f)
        : (idx == 5u) ? float3(0.88f, 0.14f, 0.11f)
        : float3(0.72f, 0.74f, 0.78f);
    fallback.roughness = (idx == 4u || idx == 5u) ? 0.78f : 0.28f;
    fallback.emissive  = float3(0.0f, 0.0f, 0.0f);
    fallback.metallic  = (idx == 1u) ? 0.75f : (idx == 2u ? 0.55f : 0.05f);
    return fallback;
}

float3 gizmo_axis_color(uint entity_id, uint material_id) {
    uint handle = entity_id & VIS_ENTITY_ID_MASK;
    uint axis = (material_id > 0u) ? (material_id & 3u) : (handle & 3u);
    if (axis == 1u) return float3(0.95f, 0.26f, 0.26f);
    if (axis == 2u) return float3(0.22f, 0.86f, 0.42f);
    if (axis == 3u) return float3(0.26f, 0.56f, 0.98f);
    return float3(0.98f, 0.82f, 0.22f);
}

bool resolve_instance_full(
    uint entity_id,
    out uint out_inst_idx,
    out GpuInstanceXform out_xf,
    out GpuInstanceMeta out_meta
) {
    out_inst_idx = 0u;
    out_xf = (GpuInstanceXform)0;
    out_meta = (GpuInstanceMeta)0;
    if (pc.bda_instances == nullptr || pc.bda_inst_meta == nullptr) return false;
    uint raw_id = entity_id & VIS_ENTITY_ID_MASK;
    uint max_inst = 65536u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].pad.w > max_inst) {
        max_inst = pc.bda_sirius_globals[0].pad.w;
    }
    uint guess = ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u)
        ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (guess < max_inst) {
        GpuInstanceMeta m = pc.bda_inst_meta[guess];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_inst_idx = guess; out_xf = pc.bda_instances[guess]; out_meta = m; return true;
        }
    }
    uint scan_max = 64u;
    if (pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].active_instance_count > 0u) {
        scan_max = min(pc.bda_sirius_globals[0].active_instance_count, 64u);
    }
    for (uint i = 0u; i < scan_max; ++i) {
        GpuInstanceMeta m = pc.bda_inst_meta[i];
        if (m.flags != 0u && m.entity_id == entity_id) {
            out_inst_idx = i; out_xf = pc.bda_instances[i]; out_meta = m; return true;
        }
    }
    return false;
}

float3 transform_normal_cofactor(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2);
    float3 n1 = cross(c2, c0);
    float3 n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

// Perspective-correct Visibility Buffer barycentric surface reconstruction + analytic UV gradients
void reconstruct_barycentric_surface(
    GpuInstanceXform xf,
    GpuInstanceMeta  meta,
    uint             prim_id,
    float2           ndc_p,
    float2           inv_vp_size,
    out float3       out_world_p,
    out float3       out_world_n,
    out float3       out_world_t,
    out float        out_bitan_sign,
    out float2       out_uv,
    out float2       out_duv_dx,
    out float2       out_duv_dy
) {
    out_world_p    = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_world_n    = float3(0.0f, 1.0f, 0.0f);
    out_world_t    = float3(1.0f, 0.0f, 0.0f);
    out_bitan_sign = 1.0f;
    out_uv         = float2(0.0f, 0.0f);
    out_duv_dx     = float2(0.002f, 0.0f);
    out_duv_dy     = float2(0.0f, 0.002f);

    if (pc.bda_mesh_assets == nullptr || pc.bda_camera == nullptr) return;
    uint mesh_id = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
    uint tri_base = prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tri_base + 2u >= mesh.index_count) return;

    uint*   indices   = (uint*)mesh.index_bda;
    float3* positions = (float3*)mesh.vertex_pos_bda;
    uint i0 = indices[tri_base + 0u];
    uint i1 = indices[tri_base + 1u];
    uint i2 = indices[tri_base + 2u];

    float3 wp0 = mul(xf.world_rel_cam, float4(positions[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(positions[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(positions[i2], 1.0f));

    float4x4 vp = pc.bda_camera->view_proj;
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));

    float inv_w0 = 1.0f / max(abs(c0.w), 1e-5f);
    float inv_w1 = 1.0f / max(abs(c1.w), 1e-5f);
    float inv_w2 = 1.0f / max(abs(c2.w), 1e-5f);
    float2 s0 = c0.xy * inv_w0;
    float2 s1 = c1.xy * inv_w1;
    float2 s2 = c2.xy * inv_w2;

    float2 e1 = s1 - s0;
    float2 e2 = s2 - s0;
    float2 ep = ndc_p - s0;
    float det = e1.x * e2.y - e1.y * e2.x;
    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    float2 dl1 = float2(0.0f, 0.0f);
    float2 dl2 = float2(0.0f, 0.0f);
    if (abs(det) > 1e-12f) {
        float inv_det = 1.0f / det;
        float l1 = (ep.x * e2.y - ep.y * e2.x) * inv_det;
        float l2 = (e1.x * ep.y - e1.y * ep.x) * inv_det;
        float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
        l1 = clamp(l1, -0.25f, 1.25f);
        l2 = clamp(l2, -0.25f, 1.25f);
        float pw0 = l0 * inv_w0, pw1 = l1 * inv_w1, pw2 = l2 * inv_w2;
        float psum = pw0 + pw1 + pw2;
        if (abs(psum) > 1e-8f) b = float3(pw0, pw1, pw2) * (1.0f / psum);
        float2 ndc_step = 2.0f * inv_vp_size;
        dl1 = float2( e2.y * inv_det * ndc_step.x, -e2.x * inv_det * ndc_step.y);
        dl2 = float2(-e1.y * inv_det * ndc_step.x,  e1.x * inv_det * ndc_step.y);
    }

    out_world_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        GpuVertexAttr32 a0 = attrs[i0], a1 = attrs[i1], a2 = attrs[i2];
        float3 ln = a0.normal * b.x + a1.normal * b.y + a2.normal * b.z;
        out_world_n = transform_normal_cofactor(xf, ln);
        float3 lt = a0.tangent * b.x + a1.tangent * b.y + a2.tangent * b.z;
        float t_hand = (dot(lt, lt) < 0.56f) ? -1.0f : 1.0f;
        float3 xc0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
        float3 xc1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
        float3 xc2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
        float xf_hand = (dot(xc0, cross(xc1, xc2)) < 0.0f) ? -1.0f : 1.0f;
        out_bitan_sign = t_hand * xf_hand;
        float3 wt = float3(
            dot(xf.world_rel_cam[0].xyz, lt),
            dot(xf.world_rel_cam[1].xyz, lt),
            dot(xf.world_rel_cam[2].xyz, lt)
        );
        wt = wt - out_world_n * dot(wt, out_world_n);
        float tl2 = dot(wt, wt);
        if (tl2 > 1e-10f) {
            out_world_t = wt * rsqrt(tl2);
        } else {
            float3 up = (abs(out_world_n.y) < 0.9f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
            out_world_t = normalize(cross(up, out_world_n));
        }
        out_uv = a0.uv * b.x + a1.uv * b.y + a2.uv * b.z;
        float2 d1 = a1.uv - a0.uv;
        float2 d2 = a2.uv - a0.uv;
        out_duv_dx = clamp(d1 * dl1.x + d2 * dl2.x, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
        out_duv_dy = clamp(d1 * dl1.y + d2 * dl2.y, float2(-0.5f, -0.5f), float2(0.5f, 0.5f));
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        out_world_n = (fl2 > 1e-12f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);
    }
}

// Shadow occlusion test: Tier 1 hardware VK_KHR_ray_query with leaf-accurate ALPHA_MASK cutout, Tier 0 OBB fallback
bool test_shadow_ray(float3 ro, float3 rd, float t_max_ray, uint ignore_inst, uint inst_cap, bool small_studio) {
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.012f;
    ray.TMax      = t_max_ray;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {
            uint ci  = q.CandidateInstanceID();
            uint pid = q.CandidatePrimitiveIndex();
            float2 b = q.CandidateTriangleBarycentrics();
            bool solid = true;
            if (pc.bda_inst_meta != nullptr && pc.bda_mesh_assets != nullptr &&
                pc.bda_sirius_globals != nullptr && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
                GpuInstanceMeta cm = pc.bda_inst_meta[ci];
                uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
                uint midx = (cm.material_id > 0u) ? ((cm.material_id - 1u) % mcnt) : 0u;
                GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
                GpuMaterialTexInfo16 ti = tinfos[midx];
                if ((ti.flags & 4u) != 0u && (ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
                    uint mesh_id = (cm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? cm.mesh_asset_id : 0u;
                    GpuMeshAsset mesh = pc.bda_mesh_assets[mesh_id];
                    uint tb = pid * 3u;
                    if (mesh.index_bda != 0ULL && mesh.vertex_attr_bda != 0ULL && tb + 2u < mesh.index_count) {
                        uint* idxs = (uint*)mesh.index_bda;
                        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
                        float2 uv = attrs[idxs[tb]].uv * (1.0f - b.x - b.y)
                                  + attrs[idxs[tb + 1u]].uv * b.x
                                  + attrs[idxs[tb + 2u]].uv * b.y;
                        float cutoff = float((ti.flags >> 8u) & 0xFFu) * (1.0f / 255.0f);
                        float alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                            .SampleLevel(g_bindless_samplers[1], uv * ti.uv_scale, 0.0f).a;
                        solid = (alpha >= cutoff);
                    }
                }
            }
            if (solid) q.CommitNonOpaqueTriangleHit();
        }
    }
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT);
#else
    for (uint j = 0u; j < inst_cap; ++j) {
        if (j == ignore_inst) continue;
        GpuInstanceMeta m = pc.bda_inst_meta[j];
        if (m.flags == 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) continue;
        if (small_studio && m.mesh_asset_id == 5u) continue;

        GpuInstanceXform xf = pc.bda_instances[j];
        float3 oc = ro - xf.bound_sphere.xyz;
        float bs = dot(oc, rd);
        float rs = max(xf.bound_sphere.w, 0.05f) + 0.04f;
        float cs = dot(oc, oc) - rs * rs;
        if (cs > 0.0f && bs > 0.0f) continue;
        if (bs * bs - cs < 0.0f) continue;

        float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
        float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
        float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
        float3 tr = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
        float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
        float det = dot(c0, n0);
        if (abs(det) < 1e-9f) continue;
        float inv_det = 1.0f / det;
        float3 d_ro = ro - tr;
        float3 lo = float3(dot(n0, d_ro), dot(n1, d_ro), dot(n2, d_ro)) * inv_det;
        float3 ld = float3(dot(n0, rd),   dot(n1, rd),   dot(n2, rd))   * inv_det;

        if (small_studio && m.mesh_asset_id == 1u) {
            float qa = dot(ld, ld);
            float qb = dot(lo, ld);
            float qc = dot(lo, lo) - 0.25f;
            float disc = qb * qb - qa * qc;
            if (disc >= 0.0f) {
                float t_far = (-qb + sqrt(disc)) / max(qa, 1e-8f);
                if (t_far > 0.005f && t_far < t_max_ray) return true;
            }
        } else {
            float3 bmin = float3(-0.5f, -0.5f, -0.5f);
            float3 bmax = float3( 0.5f,  0.5f,  0.5f);
            uint mid = (m.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? m.mesh_asset_id : 0u;
            if (pc.bda_mesh_assets != nullptr && pc.bda_mesh_assets[mid].meshlet_bounds_bda != 0ULL) {
                GpuMeshBounds32* mb = (GpuMeshBounds32*)pc.bda_mesh_assets[mid].meshlet_bounds_bda;
                bmin = mb[0].min_p; bmax = mb[0].max_p;
            }
            float3 safe_ld = select(abs(ld) > float3(1e-7f, 1e-7f, 1e-7f), ld, float3(1e-7f, 1e-7f, 1e-7f));
            float3 inv_ld = float3(1.0f, 1.0f, 1.0f) / safe_ld;
            float3 t0 = (bmin - lo) * inv_ld;
            float3 t1 = (bmax - lo) * inv_ld;
            float3 tsm = min(t0, t1);
            float3 tbg = max(t0, t1);
            float tmin = max(max(tsm.x, tsm.y), tsm.z);
            float tmax = min(min(tbg.x, tbg.y), tbg.z);
            if (tmax >= max(tmin, 0.005f) && tmin < t_max_ray) return true;
        }
    }
    return false;
#endif
}

float eval_soft_sun_shadow(float3 P, float3 N, float3 sun, uint self_inst, uint inst_cap, uint entity_id, bool small_studio) {
    if ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) != 0u) return 1.0f;
    if (dot(N, sun) <= 0.0f) return 0.0f;
    float3 up = (abs(sun.y) > 0.9f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
    float3 st = normalize(cross(up, sun));
    float3 sb = cross(sun, st);
    float3 ro = P + N * 0.028f;
    float lit = 0.0f;
    lit += test_shadow_ray(ro, sun, 64.0f, self_inst, inst_cap, small_studio) ? 0.0f : 1.0f;
    lit += test_shadow_ray(ro, normalize(sun + st * 0.026f + sb * 0.015f), 64.0f, self_inst, inst_cap, small_studio) ? 0.0f : 1.0f;
    lit += test_shadow_ray(ro, normalize(sun - st * 0.022f - sb * 0.018f), 64.0f, self_inst, inst_cap, small_studio) ? 0.0f : 1.0f;
    return lit * (1.0f / 3.0f);
}

bool probe_sirius_corner(
    LightGuideBucketVis* table, uint bucket_mask, int3 cc, uint base_c, float3 N, float3 R,
    uint qx, uint qy, bool is_curved, int2 n0, int2 n1, float2 nw,
    out float3 out_rad, out float out_sl, out float out_nl
) {
    out_rad = float3(0.0f, 0.0f, 0.0f); out_sl = 0.0f; out_nl = 0.0f;
    if (!is_curved) {
        uint64_t key = pack_guide_key_raw_vis(cc, base_c, qx, qy);
        LightGuideCellVis cell;
        if (probe_bucket_pair_vis(table, bucket_mask, key, cell) && ((cell.count_and_age & 0xFFFFu) >= 1u)) {
            out_rad = unpack_rgb9e5_vis(cell.radiance_rgb9e5);
            out_sl  = eval_guide_lobe_norm(cell, R);
            out_nl  = eval_guide_lobe_norm(cell, N);
            return true;
        }
        return false;
    }
    float3 crad = float3(0.0f, 0.0f, 0.0f);
    float csl = 0.0f, cnl = 0.0f, cw = 0.0f;
    for (uint ni = 0u; ni < 4u; ++ni) {
        uint nxs = ni & 1u, nys = (ni >> 1u) & 1u;
        uint bqx = uint((nxs != 0u) ? n1.x : n0.x);
        uint bqy = uint((nys != 0u) ? n1.y : n0.y);
        float nwt = ((nxs != 0u) ? nw.x : (1.0f - nw.x)) * ((nys != 0u) ? nw.y : (1.0f - nw.y));
        if (nwt < 0.05f) continue;
        uint64_t key = pack_guide_key_raw_vis(cc, base_c, bqx, bqy);
        LightGuideCellVis cell;
        if (probe_bucket_pair_vis(table, bucket_mask, key, cell) && ((cell.count_and_age & 0xFFFFu) >= 1u)) {
            crad += unpack_rgb9e5_vis(cell.radiance_rgb9e5) * nwt;
            csl  += eval_guide_lobe_norm(cell, R) * nwt;
            cnl  += eval_guide_lobe_norm(cell, N) * nwt;
            cw   += nwt;
        }
    }
    if (cw <= 0.0f) return false;
    float icw = 1.0f / cw;
    out_rad = crad * icw; out_sl = csl * icw; out_nl = cnl * icw;
    return true;
}

// Continuous C1 trilinear spatial + adaptive bilinear normal Sirius GI lookup
bool sample_sirius_gi_smooth(
    LightGuideBucketVis* table, uint bucket_mask, float3 P, float3 N, float3 R,
    float3 origin, float base_cell, uint cascade_cnt,
    out float3 out_irrad, out float out_spec_lobe, out float out_norm_lobe
) {
    out_irrad = float3(0.0f, 0.0f, 0.0f); out_spec_lobe = 0.5f; out_norm_lobe = 0.5f;
    if (table == nullptr) return false;

    uint base_c = select_sirius_cascade_vis(P, origin, base_cell, cascade_cnt);
    float csz = base_cell * float(1u << base_c);
    float inv_c = 1.0f / max(csz, 1e-4f);

    float3 fp = P * inv_c - 0.5f;
    int3 p0 = int3(floor_i32_18b_vis(fp.x), floor_i32_18b_vis(fp.y), floor_i32_18b_vis(fp.z));
    float3 pw = saturate(fp - float3(p0));

    float2 ng = clarberg_encode_vis(N) * 8.0f;
    uint qx = min(uint(ng.x), 7u), qy = min(uint(ng.y), 7u);
    bool is_curved = max(abs(N.x), max(abs(N.y), abs(N.z))) < 0.96f;
    float2 ngb = ng - 0.5f;
    int2 n0 = clamp(int2(floor(ngb)), int2(0, 0), int2(7, 7));
    int2 n1 = min(n0 + int2(1, 1), int2(7, 7));
    float2 nw = saturate(ngb - float2(n0));

    float3 rad_sum = float3(0.0f, 0.0f, 0.0f);
    float sl_sum = 0.0f, nl_sum = 0.0f, w_sum = 0.0f;

    for (uint ci = 0u; ci < 8u; ++ci) {
        uint dx = ci & 1u, dy = (ci >> 1u) & 1u, dz = (ci >> 2u) & 1u;
        float sw = ((dx != 0u) ? pw.x : (1.0f - pw.x))
                 * ((dy != 0u) ? pw.y : (1.0f - pw.y))
                 * ((dz != 0u) ? pw.z : (1.0f - pw.z));
        if (sw < 0.02f) continue;

        int3 cc = p0 + int3(int(dx), int(dy), int(dz));
        float3 crad; float csl, cnl;
        if (probe_sirius_corner(table, bucket_mask, cc, base_c, N, R, qx, qy, is_curved, n0, n1, nw, crad, csl, cnl)) {
            rad_sum += crad * sw; sl_sum += csl * sw; nl_sum += cnl * sw; w_sum += sw;
        }
    }

    if (w_sum <= 1e-4f) {
        uint64_t fkey = make_spatial_guide_key_vis(P, N, csz, base_c);
        LightGuideCellVis fcell;
        bool ok = probe_bucket_pair_vis(table, bucket_mask, fkey, fcell) && ((fcell.count_and_age & 0xFFFFu) >= 1u);
        if (!ok && base_c + 1u < cascade_cnt) {
            uint64_t ckey = make_spatial_guide_key_vis(P, N, csz * 2.0f, base_c + 1u);
            ok = probe_bucket_pair_vis(table, bucket_mask, ckey, fcell) && ((fcell.count_and_age & 0xFFFFu) >= 1u);
        }
        if (!ok) return false;
        out_irrad = unpack_rgb9e5_vis(fcell.radiance_rgb9e5);
        out_spec_lobe = eval_guide_lobe_norm(fcell, R);
        out_norm_lobe = eval_guide_lobe_norm(fcell, N);
        return true;
    }

    float inv_w = 1.0f / w_sum;
    out_irrad = rad_sum * inv_w; out_spec_lobe = sl_sum * inv_w; out_norm_lobe = nl_sum * inv_w;
    return true;
}

// Cook-Torrance GGX Metallic-Roughness direct lighting
float3 eval_ggx_direct(float3 N, float3 V, float3 L, float3 albedo, float roughness, float metallic, float3 light_rad) {
    float ndl = max(dot(N, L), 0.0f);
    if (ndl <= 0.0f) return float3(0.0f, 0.0f, 0.0f);
    float ndv = max(dot(N, V), 0.02f);
    float3 H  = normalize(V + L);
    float ndh = max(dot(N, H), 0.0f);
    float hdv = max(dot(H, V), 0.0f);

    float a  = max(roughness * roughness, 0.002f);
    float a2 = a * a;
    float d_den = ndh * ndh * (a2 - 1.0f) + 1.0f;
    float D = a2 / max(PI * d_den * d_den, 1e-6f);

    float k = (roughness + 1.0f);
    k = (k * k) * 0.125f;
    float gv = ndv / (ndv * (1.0f - k) + k);
    float gl = ndl / (ndl * (1.0f - k) + k);
    float G  = gv * gl;

    float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), albedo, metallic);
    float3 F  = F0 + (1.0f - F0) * pow(1.0f - hdv, 5.0f);

    float3 spec = ((D * G * F) / max(4.0f * ndv * ndl, 1e-4f)) * eval_ggx_ms_compensation(ndv, roughness, F0);
    float3 kD   = (float3(1.0f, 1.0f, 1.0f) - F) * (1.0f - metallic);
    return (kD * albedo * (1.0f / PI) + spec) * light_rad * ndl;
}

float3 eval_multi_lights_bda(
    GpuLightEnvHeader32 lh, uint64_t bda_lights,
    float3 P, float3 N, float3 N_geom, float3 V,
    float3 albedo, float roughness, float metallic,
    uint inst_idx, uint active_inst, uint entity_id, bool small_studio
) {
    if (lh.light_count == 0u || bda_lights == 0ULL) return float3(0.0f, 0.0f, 0.0f);
    GpuLight64* lights = (GpuLight64*)bda_lights;
    uint n = min(lh.light_count, MAX_GPU_LIGHTS_GPU);
    bool allow_rt = ((lh.flags & ENV_FLAG_LOCAL_RT_SHADOWS) != 0u) && ((entity_id & VIS_ENTITY_GPU_SWARM_BIT) == 0u);
    uint shadow_rays_used = 0u;
    float3 acc = float3(0.0f, 0.0f, 0.0f);

    for (uint i = 0u; i < n; ++i) {
        GpuLight64 lt = lights[i];
        uint lflags = asuint(lt.outer_kind_flags.z);
        if ((lflags & LIGHT_FLAG_ENABLED) == 0u) continue;
        uint lkind = asuint(lt.outer_kind_flags.y);
        float3 lcol = lt.color_intensity.rgb * lt.color_intensity.w;
        float3 L = float3(0.0f, 1.0f, 0.0f);
        float atten = 1.0f;
        float ray_dist = 64.0f;

        if (lkind == LIGHT_KIND_DIRECTIONAL) {
            L = normalize(-lt.dir_inner.xyz);
        } else {
            float3 to_l = lt.pos_range.xyz - P;
            float dist = length(to_l);
            if (dist >= lt.pos_range.w || dist < 1e-4f) continue;
            L = to_l / dist;
            atten = eval_punctual_attenuation(dist, lt.pos_range.w);
            ray_dist = max(dist - 0.04f, 0.02f);
            if (lkind == LIGHT_KIND_SPOT) {
                float spot_cos = dot(-L, normalize(lt.dir_inner.xyz));
                float cone = saturate((spot_cos - lt.outer_kind_flags.x) / max(lt.dir_inner.w - lt.outer_kind_flags.x, 1e-4f));
                atten *= cone * cone;
                if (atten <= 1e-5f) continue;
            }
        }
        if (dot(N, L) <= 0.0f) continue;
        float vis = 1.0f;
        if (allow_rt && ((lflags & LIGHT_FLAG_SHADOWS) != 0u) && shadow_rays_used < 6u) {
            shadow_rays_used++;
            vis = test_shadow_ray(P + N_geom * 0.028f, L, ray_dist, inst_idx, active_inst, small_studio) ? 0.0f : 1.0f;
        }
        if (vis > 0.0f) {
            acc += eval_ggx_direct(N, V, L, albedo, roughness, metallic, lcol * (atten * vis));
        }
    }
    return acc;
}

bool is_selection_edge(int2 px, uint entity_id) {
    uint n_l = g_vis_buffer.Load(int3(max(px.x - 2, 0), px.y, 0)).x;
    uint n_r = g_vis_buffer.Load(int3(min(px.x + 2, int(pc.fb_width) - 1), px.y, 0)).x;
    uint n_u = g_vis_buffer.Load(int3(px.x, max(px.y - 2, 0), 0)).x;
    uint n_d = g_vis_buffer.Load(int3(px.x, min(px.y + 2, int(pc.fb_height) - 1), 0)).x;
    return (n_l != entity_id) || (n_r != entity_id) || (n_u != entity_id) || (n_d != entity_id);
}

bool try_shade_overlay_or_bg(
    int2 px, float2 frag_xy, float2 vp_uv, uint entity_id, uint material_id,
    uint selected_id, uint show_guides_overlay, uint vp_origin_x, uint vp_bottom_y,
    bool has_g, FrameExt320* ext, bool hdr_mode, out float4 out_col
) {
    out_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    bool handled = false;
    if (!hdr_mode && show_guides_overlay != 0u && pc.bda_light_guides != 0ULL && vp_bottom_y > 120u) {
        int gx0 = int(vp_origin_x) + 14;
        int gy0 = int(vp_bottom_y) - 110;
        int gsize = 96;
        if (px.x >= gx0 && px.x < gx0 + gsize && px.y >= gy0 && px.y < gy0 + gsize) {
            uint rel_x = uint(px.x - gx0), rel_y = uint(px.y - gy0);
            uint cell_col = min((rel_x * 4u) / uint(gsize), 3u);
            uint cell_row = min((rel_y * 4u) / uint(gsize), 3u);
            float w_norm = 0.05f;
            if (has_g && pc.bda_sirius_globals[0].bda_guide_readback != 0ULL) {
                LightGuideCellVis* rb = (LightGuideCellVis*)pc.bda_sirius_globals[0].bda_guide_readback;
                LightGuideCellVis icell = rb[0];
                if ((icell.key & 1ULL) != 0ULL) {
                    w_norm = float(guide_bin_u8(icell, cell_row, cell_col)) * (1.0f / 255.0f);
                }
            }
            float3 hc = heatmap_sirius(w_norm);
            if (((rel_x * 4u) % uint(gsize)) < 4u || ((rel_y * 4u) % uint(gsize)) < 4u) hc = float3(0.08f, 0.10f, 0.14f);
            if (rel_x < 2u || rel_y < 2u || rel_x >= uint(gsize - 2) || rel_y >= uint(gsize - 2)) hc = float3(0.23f, 0.51f, 0.96f);
            out_col = float4(hc, 1.0f);
            handled = true;
        }
    }
    if (!handled && entity_id == 0u) {
        GpuLightEnvHeader32 lh = (GpuLightEnvHeader32)0;
        if (pc.bda_camera != nullptr) {
            lh = ((GpuLightEnvHeader32*)(uint64_t(pc.bda_camera) + 96ULL))[0];
        }
        bool want_sky = (has_g && ((pc.bda_sirius_globals[0].flags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u)) || (lh.sky_mode != 0u);
        if (want_sky) {
            float3 ray_d = (ext != nullptr)
                ? unproject_camera_ray(ext[0].inv_unjit_view_proj, vp_uv)
                : normalize(float3((vp_uv.x * 2.0f - 1.0f) * 1.15f, (1.0f - vp_uv.y * 2.0f) * 0.72f + 0.18f, -1.0f));
            float3 sky_hdr = eval_physical_sky(ray_d, pc.sun_dir, lh.sky_mode);
            if (hdr_mode) {
                out_col = float4(max(sky_hdr, float3(0.0f, 0.0f, 0.0f)), 1.0f);
            } else {
                float exp_mul = ((lh.flags & ENV_FLAG_EXPOSURE) != 0u) ? exp2(-lh.exposure_ev100) : 1.0f;
                out_col = float4(apply_tonemap_srgb(sky_hdr * exp_mul, lh.tonemap_mode), 1.0f);
            }
        } else {
            float3 top_col = float3(0.024f, 0.028f, 0.038f);
            float3 bot_col = float3(0.046f, 0.054f, 0.070f);
            float3 bg = lerp(top_col, bot_col, saturate(vp_uv.y));
            float2 g = abs(frac(frag_xy * (1.0f / 40.0f)) - 0.5f);
            float grid = (min(g.x, g.y) < 0.018f) ? 0.010f : 0.0f;
            out_col = float4(bg + grid, 1.0f);
        }
        handled = true;
    }
    if (!handled && (entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        if (!hdr_mode) {
            float3 gcol = gizmo_axis_color(entity_id, material_id);
            bool active_gizmo = (selected_id != 0u && entity_id == selected_id) || ((entity_id & 0x100u) != 0u);
            if (active_gizmo) {
                bool edge = is_selection_edge(px, entity_id);
                gcol = edge ? float3(1.0f, 0.96f, 0.72f) : lerp(gcol, float3(1.0f, 0.96f, 0.85f), 0.30f);
            }
            out_col = float4(saturate(gcol), 1.0f);
        }
        handled = true;
    }
    return handled;
}

[shader("fragment")]
float4 fs_resolve(ResolveVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    uint prim_id = vis.y & 0x003FFFFFu;
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = entity_id & VIS_ENTITY_ID_MASK;

    uint2 cursor = uint2(pc.cursor_packed_xy & 0xFFFFu, pc.cursor_packed_xy >> 16u);
    if (uint(px.x) == cursor.x && uint(px.y) == cursor.y && pc.bda_pick_readback != nullptr) {
        pc.bda_pick_readback[0] = entity_id;
    }

    uint selected_id = pc.pad.x;
    uint show_guides_overlay = pc.pad.y;
    uint vp_origin_x = pc.pad.z & 0xFFFFu;
    uint vp_bottom_y = (pc.pad.z >> 16u) & 0xFFFFu;

    bool has_g = (pc.bda_sirius_globals != nullptr);
    uint sflags = has_g ? pc.bda_sirius_globals[0].flags : 0u;
    bool outdoor = (sflags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    bool small_studio = (sflags & SIRIUS_FLAG_SMALL_STUDIO) != 0u;

    float base_cell = (has_g && pc.bda_sirius_globals[0].base_cell_size > 1e-4f)
        ? pc.bda_sirius_globals[0].base_cell_size : 0.45f;
    float3 sirius_origin = has_g ? pc.bda_sirius_globals[0].origin : float3(0.0f, 0.0f, 0.0f);
    uint cascade_cnt = (has_g && pc.bda_sirius_globals[0].cascade_count > 0u)
        ? pc.bda_sirius_globals[0].cascade_count : 4u;
    uint active_inst = (has_g && pc.bda_sirius_globals[0].active_instance_count > 0u)
        ? min(pc.bda_sirius_globals[0].active_instance_count, 48u) : 4u;

    float vp_x = has_g ? float(pc.bda_sirius_globals[0].pad.y & 0xFFFFu) : 0.0f;
    float vp_y = has_g ? float((pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu) : 0.0f;
    float vp_w = (has_g && (pc.bda_sirius_globals[0].pad.z & 0xFFFFu) > 0u)
        ? float(pc.bda_sirius_globals[0].pad.z & 0xFFFFu) : max(float(pc.fb_width), 1.0f);
    float vp_h = (has_g && ((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu) > 0u)
        ? float((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu) : max(float(pc.fb_height), 1.0f);

    uint64_t ext_bda = has_g ? pc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool hdr_mode = (ext_bda != 0ULL && ext[0].hdr_tex_slot < 4096u);

    float2 vp_uv = (frag_coord.xy - float2(vp_x, vp_y)) / float2(vp_w, vp_h);
    float4 final_col = float4(0.0f, 0.0f, 0.0f, 1.0f);
    if (!try_shade_overlay_or_bg(px, frag_coord.xy, vp_uv, entity_id, material_id,
                                 selected_id, show_guides_overlay, vp_origin_x, vp_bottom_y,
                                 has_g, ext, hdr_mode, final_col)) {
        uint inst_idx = 0u;
        GpuInstanceXform inst_xf;
        GpuInstanceMeta  inst_meta;
        float3 P = float3(0.0f, 0.5f, 0.0f);
        float3 N = float3(0.0f, 1.0f, 0.0f);
        float3 T = float3(1.0f, 0.0f, 0.0f);
        float  bitan_sign = 1.0f;
        float2 surf_uv = float2(0.0f, 0.0f);
        float2 duv_dx  = float2(0.002f, 0.0f);
        float2 duv_dy  = float2(0.0f, 0.002f);

        if (resolve_instance_full(entity_id, inst_idx, inst_xf, inst_meta)) {
            float2 ndc_p = vp_uv * 2.0f - 1.0f;
            reconstruct_barycentric_surface(
                inst_xf, inst_meta, prim_id, ndc_p, float2(1.0f / vp_w, 1.0f / vp_h),
                P, N, T, bitan_sign, surf_uv, duv_dx, duv_dy
            );
        }

        float3 N_geom = N;
        GpuMaterial32 mat = load_pbr_material(material_id);
        if (has_g && pc.bda_sirius_globals[0].bda_materials != 0ULL) {
            uint mcnt = max(pc.bda_sirius_globals[0].pad.x, 1u);
            uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
            GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(pc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
            GpuMaterialTexInfo16 ti = tinfos[midx];
            float2 suv = surf_uv * ti.uv_scale;
            float2 sdx = duv_dx  * ti.uv_scale;
            float2 sdy = duv_dy  * ti.uv_scale;
            if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
                float3 tex_alb = sample_bindless_pbr(ti.albedo_slot, suv, sdx, sdy).rgb;
                mat.albedo = small_studio ? tex_alb : (mat.albedo * tex_alb);
            }
            if ((ti.flags & 2u) != 0u && ti.nrm_arm_slot < 4096u) {
                float4 na = sample_bindless_pbr(ti.nrm_arm_slot, suv, sdx, sdy);
                float2 nxy = na.rg * 2.0f - 1.0f;
                float  nz  = sqrt(max(1.0f - dot(nxy, nxy), 0.01f));
                float3 B   = cross(N_geom, T) * bitan_sign;
                N = normalize(T * nxy.x + B * nxy.y + N_geom * nz);
                mat.roughness = clamp(na.b, 0.04f, 0.98f);
                mat.metallic  = saturate(na.a);
            }
        }

        float4 gi_den_sample = float4(0.0f, 0.0f, 0.0f, 0.0f);
        if (has_g && pc.sirius_guiding_enabled != 0u && pc.bda_sirius_globals[0].staging_count < 4096u) {
            gi_den_sample = sample_bindless_pbr(
                pc.bda_sirius_globals[0].staging_count, saturate(vp_uv),
                float2(0.0f, 0.0f), float2(0.0f, 0.0f)
            );
        }

        float3 cam_pos = (pc.bda_camera != nullptr) ? pc.bda_camera->cam_local_m : float3(0.0f, 2.5f, 6.5f);
        float3 V = normalize(cam_pos - P);
        float3 R = reflect(-V, N);
        float3 sun = normalize(pc.sun_dir);

        GpuLightEnvHeader32 lh = (GpuLightEnvHeader32)0;
        uint64_t bda_lights = 0ULL;
        if (pc.bda_camera != nullptr) {
            lh = ((GpuLightEnvHeader32*)(uint64_t(pc.bda_camera) + 96ULL))[0];
            bda_lights = uint64_t(pc.bda_camera) + 128ULL;
        }
        float sun_scale = (lh.sun_intensity > 0.001f) ? lh.sun_intensity : 1.0f;
        float amb_scale = ((lh.flags & ENV_FLAG_AMBIENT) != 0u && lh.ambient_intensity >= 0.0f) ? lh.ambient_intensity : 1.0f;
        float exp_mul   = ((lh.flags & ENV_FLAG_EXPOSURE) != 0u) ? exp2(-lh.exposure_ev100) : 1.0f;

        float sun_vis = eval_soft_sun_shadow(P, N_geom, sun, inst_idx, active_inst, entity_id, small_studio);
        float3 sun_rad = float3(5.85f, 4.45f, 2.75f) * sun_scale;
        float3 hdr = eval_ggx_direct(N, V, sun, mat.albedo, mat.roughness, mat.metallic, sun_rad * sun_vis);
        hdr += eval_multi_lights_bda(
            lh, bda_lights, P, N, N_geom, V, mat.albedo, mat.roughness, mat.metallic,
            inst_idx, active_inst, entity_id, small_studio
        );

        float3 F0 = lerp(float3(0.04f, 0.04f, 0.04f), mat.albedo, mat.metallic);
        float ndv = max(dot(N, V), 0.02f);
        float r_inv = 1.0f - mat.roughness;
        float3 F_env = F0 + (max(float3(r_inv, r_inv, r_inv), F0) - F0) * pow(1.0f - ndv, 5.0f);
        float3 kD_env = (float3(1.0f, 1.0f, 1.0f) - F_env) * (1.0f - mat.metallic);

        float3 base_sky = (outdoor || lh.sky_mode != 0u)
            ? lerp(float3(0.14f, 0.12f, 0.10f), float3(0.24f, 0.38f, 0.66f), N.y * 0.5f + 0.5f)
            : lerp(float3(0.022f, 0.026f, 0.036f), float3(0.055f, 0.072f, 0.105f), N.y * 0.5f + 0.5f) * 0.38f;
        hdr += kD_env * mat.albedo * base_sky * amb_scale;

        float3 env_refl = (outdoor || lh.sky_mode != 0u)
            ? eval_physical_sky(R, sun, lh.sky_mode) * 0.55f
            : lerp(float3(0.015f, 0.020f, 0.030f), float3(0.72f, 0.64f, 0.52f), saturate(R.y * 0.5f + 0.5f));
        hdr += F_env * env_refl * (1.22f - mat.roughness * 0.92f) * amb_scale;

        float guide_heat = 0.0f;
        bool  has_heat   = false;
        if (pc.sirius_guiding_enabled != 0u && pc.bda_light_guides != 0ULL) {
            LightGuideBucketVis* table = (LightGuideBucketVis*)pc.bda_light_guides;
            float3 gi_irrad;
            float  spec_lobe, norm_lobe;
            if (sample_sirius_gi_smooth(
                    table, pc.light_guide_bucket_mask, P, N_geom, R,
                    sirius_origin, base_cell, cascade_cnt,
                    gi_irrad, spec_lobe, norm_lobe)) {
                if (gi_den_sample.a > 0.5f) {
                    gi_irrad = lerp(gi_irrad, gi_den_sample.rgb, 0.30f);
                }
                hdr += kD_env * mat.albedo * gi_irrad * 1.15f;
                float gloss = (1.0f - mat.roughness) * (1.0f - mat.roughness);
                hdr += F_env * gi_irrad * (0.45f + 1.15f * spec_lobe) * gloss;
                if (show_guides_overlay != 0u) {
                    guide_heat = norm_lobe;
                    has_heat   = true;
                }
            }
        }

        hdr += mat.emissive;
        if (lh.fog_density > 1e-5f) {
            float cam_d = length(P - cam_pos);
            float fog_f = 1.0f - exp(-cam_d * lh.fog_density);
            float3 fog_c = eval_physical_sky(normalize(P - cam_pos), sun, lh.sky_mode) * 0.55f;
            hdr = lerp(hdr, fog_c, saturate(fog_f));
        }
        if (hdr_mode) {
            if (has_heat) {
                hdr = lerp(hdr, srgb_to_linear(heatmap_sirius(guide_heat)) * 1.4f, 0.45f);
            }
            final_col = float4(max(hdr, float3(0.0f, 0.0f, 0.0f)), 1.0f);
        } else {
            float3 col = apply_tonemap_srgb(hdr * exp_mul, lh.tonemap_mode);
            if (has_heat) {
                col = lerp(col, heatmap_sirius(guide_heat), 0.45f);
            } else if (selected_id != 0u && entity_id == selected_id) {
                bool edge = is_selection_edge(px, entity_id);
                col = edge ? float3(0.10f, 0.78f, 0.56f) : lerp(col, float3(0.85f, 1.0f, 0.94f), 0.02f);
            }
            final_col = float4(saturate(col), 1.0f);
        }
    }
    return final_col;
}
