// SiriusGI: Exact ReSTIR GI Reconnection Jacobian |J|, Generalized Pairwise MIS,
// and RT Spatial Visibility Validation.
// Decoupled from initial ray tracing to preserve L1D/BVH residency and I-cache locality.

#include "scene_common.slang"
#include "alpha_mask.slang"
#include "emission.slang"
#include "sirius_common.slang"
#include "voxel_grid.slang"

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

[[vk::push_constant]]
ConstantBuffer<SiriusRestirPush128> rpc;

static const float SIRIUS_SKY_DIST_THRESH = 90.0f;

// Reconstructs exact 3D world-space primary position from half_gbuf Euclidean depth + unjittered inverse VP.
float3 sirius_reconstruct_half_pos(
    float3 cam_pos, float4x4 inv_vp, int2 hp, uint vp_w, uint vp_h, float linear_depth
) {
    float2 uv = (float2(float(hp.x * 2) + 0.5f, float(hp.y * 2) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 ray_d = unproject_camera_ray(inv_vp, uv);
    return cam_pos + ray_d * linear_depth;
}

// ReSTIR GI solid-angle reconnection shift from source pixel (x_src, n_src) to destination pixel (x_dst, n_dst).
// Evaluates exact Jacobian |J| = (cos_phi_dst / cos_phi_src) * (d_src^2 / d_dst^2) for finite hits,
// and exact directional shift (|J| = 1) for distant sky misses (dist >= 90m).
bool sirius_reconnection_shift(
    float3 x_src, float3 n_src,
    float3 dir_src, float dist_src, float3 hit_n_src, float3 rad_cos_src,
    float3 x_dst, float3 n_dst,
    out float3 out_dir_dst, out float out_dist_dst, out float3 out_rad_cos_dst, out float out_jacobian
) {
    out_dir_dst     = dir_src;
    out_dist_dst    = dist_src;
    out_rad_cos_dst = float3(0.0f, 0.0f, 0.0f);
    out_jacobian    = 0.0f;

    float cos_src = max(dot(n_src, dir_src), 0.05f);
    if (dist_src >= SIRIUS_SKY_DIST_THRESH) {
        float cos_dst = max(dot(n_dst, dir_src), 0.0f);
        if (cos_dst <= 0.01f) return false;
        out_dir_dst     = dir_src;
        out_dist_dst    = dist_src;
        out_rad_cos_dst = rad_cos_src * (cos_dst / cos_src);
        out_jacobian    = 1.0f;
        return true;
    }

    // A shift must exist both ways: a sample that takes MIS weight for a neighbor that cannot return it loses energy.
    if (dist_src * dist_src < 0.0025f || dot(n_src, dir_src) <= 0.01f) return false;
    float3 xs = x_src + dir_src * dist_src;
    float3 v_dst = xs - x_dst;
    float d2_dst = dot(v_dst, v_dst);
    if (d2_dst < 0.0025f) return false;
    float d_dst = sqrt(d2_dst);
    float3 dir_dst = v_dst / d_dst;

    float cos_dst = max(dot(n_dst, dir_dst), 0.0f);
    if (cos_dst <= 0.01f) return false;

    float cos_phi_src = abs(dot(hit_n_src, -dir_src));
    float cos_phi_dst = abs(dot(hit_n_src, -dir_dst));
    if (cos_phi_src <= 0.02f || cos_phi_dst <= 0.02f) return false;

    float jac = (cos_phi_dst / cos_phi_src) * ((dist_src * dist_src) / d2_dst);
    if (!(jac >= 0.1f && jac <= 10.0f)) return false;

    out_dir_dst     = dir_dst;
    out_dist_dst    = d_dst;
    out_rad_cos_dst = rad_cos_src * (cos_dst / cos_src);
    out_jacobian    = jac;
    return true;
}

#ifdef USE_HW_RAY_QUERY
// Reused samples are known to about 4 cm: bounce distances start at the 3 cm lifted origin, and both shading points
// are rebuilt from half-float depth. The ray stops that far short of the sample.
bool sirius_spatial_vis_unoccluded(float3 x, float3 n, float3 dir, float dist) {
    RayDesc ray;
    ray.Origin    = x + n * 0.035f;
    ray.Direction = dir;
    ray.TMin      = 0.02f;
    ray.TMax      = 64.0f;
    if (dist < SIRIUS_SKY_DIST_THRESH) {
        float3 to_s = x + dir * dist - ray.Origin;
        float len = max(length(to_s), 1e-4f);
        ray.Direction = to_s / len;
        ray.TMax      = max(len - 0.04f, 0.025f);
    }
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) return false;
    return !voxels_occlude(rpc.bda_sirius_globals, ray.Origin, ray.Direction, ray.TMax);
}
#endif

// Motion-reprojected Temporal Reuse with exact Pairwise MIS (updates bda_res_curr[idx] in-place).
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_temporal(uint3 tid : SV_DispatchThreadID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr || rpc.bda_res_prev == nullptr) return;
    if (rpc.frame_index == 0u) return;
    uint idx = tid.y * hw + tid.x;

    SiriusReservoir32 curr = sirius_load_reservoir(rpc.bda_res_curr + idx);
    uint curr_m = curr.m_and_flags & 0xFFFFu;
    if (curr_m == 0u) return;

    bool has_g = (rpc.bda_sirius_globals != nullptr);
    uint64_t ext_bda = has_g ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);

    float3 N = sirius_unpack_oct_u16x2(curr.normal_oct_packed);
    float curr_z = max(curr.hit_dist, 0.05f);
    bool has_cz = false;
    if (has_ext) {
        if (ext[0].bda_half_gbuf_curr != 0ULL) {
        uint* curr_gb = (uint*)ext[0].bda_half_gbuf_curr;
            has_cz = unpack_half_gbuf_u32(curr_gb[idx], N, curr_z);
        }
    }

    uint vp_x = rpc.vp_xy_packed & 0xFFFFu;
    uint vp_y = rpc.vp_xy_packed >> 16u;
    uint vp_w = max(rpc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(rpc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));

    int2 prev_hp = int2(int(tid.x), int(tid.y));
    bool valid_reproj = true;
    if (has_ext) {
      if (ext[0].motion_tex_slot < 4096u) {
        float2 fb_uv = (float2(fpx) + 0.5f) / float2(max(float(rpc.fb_width), 1.0f), max(float(rpc.fb_height), 1.0f));
        float2 vel = g_bindless_textures[NonUniformResourceIndex(ext[0].motion_tex_slot)]
            .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
        float2 prev_vp_uv = vp_uv - vel;
        if (!(prev_vp_uv.x >= 0.0f && prev_vp_uv.x < 1.0f && prev_vp_uv.y >= 0.0f && prev_vp_uv.y < 1.0f)) {
            valid_reproj = false;
        } else {
            prev_hp = int2(int(prev_vp_uv.x * float(vp_w) * 0.5f), int(prev_vp_uv.y * float(vp_h) * 0.5f));
            prev_hp = clamp(prev_hp, int2(0, 0), int2(int(hw) - 1, int(hh) - 1));
        }
      }
    }
    float3 prev_n = N;
    if (valid_reproj && has_ext) {
      if (ext[0].bda_half_gbuf_prev != 0ULL) {
        uint* prev_gb = (uint*)ext[0].bda_half_gbuf_prev;
        float prev_z;
        if (!unpack_half_gbuf_u32(prev_gb[uint(prev_hp.y) * hw + uint(prev_hp.x)], prev_n, prev_z) ||
            dot(prev_n, N) < 0.85f || (has_cz && abs(prev_z - curr_z) / max(curr_z, 0.1f) > 0.12f)) {
            valid_reproj = false;
        }
      }
    }
    if (!valid_reproj) return;

    SiriusReservoir32 prev = sirius_load_reservoir(rpc.bda_res_prev + (uint(prev_hp.y) * hw + uint(prev_hp.x)));
    uint pm = min(prev.m_and_flags & 0xFFFFu, 16u);
    if (pm == 0u) return; // zero weight still counts: the history looked and found no light

    float3 pn = sirius_unpack_oct_u16x2(prev.normal_oct_packed);
    if (dot(pn, N) <= 0.85f) return;

    uint rng_seed = idx ^ (rpc.frame_index * 1597334677u + 37u);
    uint rng = sirius_pcg_u32(rng_seed);

    float mc_f = float(curr_m);
    float mp_f = float(pm);

    // Pairwise MIS weight for canonical sample y_c (evaluating support at prev_n)
    float3 c_dir = sirius_unpack_oct_u16x2(curr.dir_oct_packed);
    float c_cos_c = max(dot(N, c_dir), 0.05f);
    float c_cos_p = max(dot(pn, c_dir), 0.0f);
    float tp_c = max(curr.target_p, 0.0f);
    float tp_p_of_yc = (c_cos_p > 0.01f) ? (tp_c * (c_cos_p / c_cos_c)) : 0.0f;
    float mis_c = (mc_f * tp_c) / max(mc_f * tp_c + mp_f * tp_p_of_yc, 1e-12f);
    float w_c = mis_c * tp_c * curr.weight_W;
    if (!(w_c >= 0.0f && w_c < 1e12f)) w_c = 0.0f;

    // Pairwise MIS weight for temporal history sample y_p (re-weighted to current normal N)
    float3 p_dir = sirius_unpack_oct_u16x2(prev.dir_oct_packed);
    float p_cos_p = max(dot(pn, p_dir), 0.05f);
    float p_cos_c = max(dot(N, p_dir), 0.0f);
    float3 p_rad_shifted = float3(0.0f, 0.0f, 0.0f);
    float tp_c_of_yp = 0.0f;
    float w_p = 0.0f;
    if (p_cos_c > 0.01f) {
        float cos_ratio = clamp(p_cos_c / p_cos_p, 0.1f, 4.0f);
        p_rad_shifted = unpack_rgb9e5_vis(prev.radiance_rgb9e5) * cos_ratio;
        tp_c_of_yp = max(dot(p_rad_shifted, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
        if (tp_c_of_yp > 1e-6f) {
            float tp_p = max(prev.target_p, 1e-6f);
            float mis_p = (mp_f * tp_p) / max(mp_f * tp_p + mc_f * tp_c_of_yp, 1e-12f);
            w_p = mis_p * tp_c_of_yp * prev.weight_W;
            if (!(w_p >= 0.0f && w_p < 1e12f)) w_p = 0.0f;
        }
    }

    float w_sum = w_c + w_p;
    uint out_m = min(curr_m + pm, 20u);
    curr.w_sum = w_sum;
    if (w_sum > 1e-12f && sirius_rand01(rng) * w_sum <= w_p) {
        curr.dir_oct_packed    = prev.dir_oct_packed;
        curr.radiance_rgb9e5   = sirius_pack_rgb9e5(p_rad_shifted);
        curr.target_p          = tp_c_of_yp;
        curr.hit_dist          = prev.hit_dist;
        curr.normal_oct_packed = sirius_pack_oct_u16x2(N);
        curr.m_and_flags       = out_m | (prev.m_and_flags & 0xFFFF0000u);
    } else {
        curr.normal_oct_packed = sirius_pack_oct_u16x2(N);
        curr.m_and_flags       = out_m | (curr.m_and_flags & 0xFFFF0000u);
    }

    curr.weight_W = (curr.target_p > 1e-12f) ? clamp(w_sum / curr.target_p, 0.0f, 32.0f) : 0.0f;
    if (!(curr.weight_W >= 0.0f && curr.weight_W < 1e20f)) curr.weight_W = 0.0f;
    sirius_store_reservoir(rpc.bda_res_curr + idx, curr);
}

#ifdef USE_HW_RAY_QUERY
// 4-Tap R2 Spatial Reuse with Exact Solid-Angle Jacobian |J|, Generalized Pairwise MIS,
// Stochastic Zero-Culling, and RT Visibility for the winner and one neighbor's MIS share (reads prev, writes curr).
// Tier 0 has no such pass: without a ray to check them, samples from neighbors spread light over the edges of shadows.
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_spatial(uint3 tid : SV_DispatchThreadID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr || rpc.bda_res_prev == nullptr) return;
    uint idx = tid.y * hw + tid.x;

    SiriusReservoir32 center = sirius_load_reservoir(rpc.bda_res_prev + idx);
    uint cm = min(center.m_and_flags & 0xFFFFu, 20u);
    if (cm == 0u) { sirius_store_reservoir(rpc.bda_res_curr + idx, center); return; }

    bool has_g = (rpc.bda_sirius_globals != nullptr);
    uint64_t ext_bda = has_g ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);
    uint64_t gb_bda = has_ext ? ext[0].bda_half_gbuf_curr : 0ULL;
    uint* half_gb = (uint*)gb_bda;

    uint vp_w = max(rpc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(rpc.vp_wh_packed >> 16u, 1u);
    float3 cam_pos = (rpc.bda_camera != 0ULL) ? ((CameraData*)rpc.bda_camera)[0].cam_local_m : float3(0.0f, 0.0f, 0.0f);
    bool has_world_recon = (has_ext && rpc.bda_camera != 0ULL && gb_bda != 0ULL);

    float3 cn = sirius_unpack_oct_u16x2(center.normal_oct_packed);
    float cz = 1.0f;
    bool has_cz = false;
    if (gb_bda != 0ULL) {
        has_cz = unpack_half_gbuf_u32(half_gb[idx], cn, cz);
    }
    float3 xc = float3(0.0f, 0.0f, 0.0f);
    if (has_world_recon) {
        xc = sirius_reconstruct_half_pos(cam_pos, ext[0].inv_unjit_view_proj, int2(tid.xy), vp_w, vp_h, cz);
    }

    float3 c_dir   = sirius_unpack_oct_u16x2(center.dir_oct_packed);
    float3 c_hit_n = sirius_unpack_oct_u8x2(center.m_and_flags >> 16u);
    float3 c_rad   = unpack_rgb9e5_vis(center.radiance_rgb9e5);
    float  c_tp    = max(center.target_p, 0.0f);

    uint rng_seed = idx ^ (rpc.frame_index * 2246822519u + 97u);
    uint rng = sirius_pcg_u32(rng_seed);
    static const float2 R2_OFF[4] = {
        float2(-1.0f, -0.6f), float2(0.8f, -1.0f), float2(1.0f, 0.7f), float2(-0.7f, 1.0f)
    };
    float ang = lut_stbn_scalar(ext_bda, tid.xy, rpc.frame_index, 1u, sirius_rand01(rng)) * 6.2831853f;
    float ca = cos(ang), sa = sin(ang);
    float radius = 8.0f;

    // Generalized Pairwise MIS across K=4 slots (partition of unity: m_c + sum(m_i) == 1.0 identically)
    const float inv_K = 0.25f;
    float mc_share = float(cm) * inv_K;
    float m_c_total = 0.0f;
    float w_sum = 0.0f;
    uint total_m = cm;

    // MIS share that the neighbors take from the center sample. A neighbor that cannot see the sample takes none.
    // One neighbor, drawn in proportion to its share, answers for all: the estimate stays unbiased with one ray.
    float shared = 0.0f;
    float3 share_x = xc, share_n = cn, share_dir = c_dir;
    float  share_dist = 0.0f;

    SiriusReservoir32 acc = center;
    bool selected_neighbor = false;
    float3 win_dir = c_dir;
    float  win_dist = center.hit_dist;

    [unroll]
    for (uint k = 0u; k < 4u; ++k) {
        float2 o = R2_OFF[k];
        float2 rot = float2(o.x * ca - o.y * sa, o.x * sa + o.y * ca) * radius;
        int nx = clamp(int(tid.x) + int(round(rot.x)), 0, int(hw) - 1);
        int ny = clamp(int(tid.y) + int(round(rot.y)), 0, int(hh) - 1);
        uint nidx = uint(ny) * hw + uint(nx);
        if (nidx == idx) { m_c_total += inv_K; continue; }

        SiriusReservoir32 nb = sirius_load_reservoir(rpc.bda_res_prev + nidx);
        uint nm = min(nb.m_and_flags & 0xFFFFu, 12u);
        if (nm == 0u) { m_c_total += inv_K; continue; }

        float3 nn = sirius_unpack_oct_u16x2(nb.normal_oct_packed);
        float nz = cz;
        if (gb_bda != 0ULL) {
            if (!unpack_half_gbuf_u32(half_gb[nidx], nn, nz)) { m_c_total += inv_K; continue; }
            if (has_cz && abs(nz - cz) / max(cz, 0.1f) > 0.10f) { m_c_total += inv_K; continue; }
        }
        if (dot(cn, nn) < 0.90f) { m_c_total += inv_K; continue; }

        float3 xn = float3(0.0f, 0.0f, 0.0f);
        if (has_world_recon) {
            xn = sirius_reconstruct_half_pos(cam_pos, ext[0].inv_unjit_view_proj, int2(nx, ny), vp_w, vp_h, nz);
        }

        float nm_f = float(nm);
        total_m   += nm;
        m_c_total += inv_K;

        // 1. Reverse shift (center -> neighbor) for canonical Pairwise MIS term
        if (c_tp > 1e-6f) {
            float3 rev_dir, rev_rad;
            float rev_dist, rev_jac;
            if (sirius_reconnection_shift(xc, cn, c_dir, center.hit_dist, c_hit_n, c_rad,
                                          xn, nn, rev_dir, rev_dist, rev_rad, rev_jac)) {
                float tp_n_of_yc_J = max(dot(rev_rad, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f) * rev_jac;
                float share = inv_K * ((nm_f * tp_n_of_yc_J) / (nm_f * tp_n_of_yc_J + mc_share * c_tp));
                shared += share;
                if (sirius_rand01(rng) * shared < share) {
                    share_x = xn; share_n = nn; share_dir = rev_dir; share_dist = rev_dist;
                }
            }
        }

        // 2. Forward shift (neighbor -> center) with solid-angle Jacobian + zero-contribution culling
        float3 n_dir   = sirius_unpack_oct_u16x2(nb.dir_oct_packed);
        float3 n_hit_n = sirius_unpack_oct_u8x2(nb.m_and_flags >> 16u);
        float3 n_rad   = unpack_rgb9e5_vis(nb.radiance_rgb9e5);
        float3 s_dir, s_rad;
        float s_dist, s_jac;
        if (sirius_reconnection_shift(xn, nn, n_dir, nb.hit_dist, n_hit_n, n_rad,
                                      xc, cn, s_dir, s_dist, s_rad, s_jac)) {
            float tp_c_of_yn = max(dot(s_rad, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
            if (tp_c_of_yn > 1e-6f) {
                float tp_nb = max(nb.target_p, 1e-6f);
                float tp_shifted = tp_c_of_yn * s_jac;
                float m_i = inv_K * ((nm_f * tp_nb) / max(nm_f * tp_nb + mc_share * tp_shifted, 1e-12f));
                float w_i = m_i * tp_shifted * nb.weight_W;
                if (w_i > 0.0f && w_i < 1e12f) {
                    w_sum += w_i;
                    if (sirius_rand01(rng) * w_sum <= w_i) {
                        selected_neighbor     = true;
                        win_dir               = s_dir;
                        win_dist              = s_dist;
                        acc.dir_oct_packed    = sirius_pack_oct_u16x2(s_dir);
                        acc.radiance_rgb9e5   = sirius_pack_rgb9e5(s_rad);
                        acc.target_p          = tp_c_of_yn;
                        acc.hit_dist          = s_dist;
                        acc.normal_oct_packed = center.normal_oct_packed;
                        acc.m_and_flags       = nb.m_and_flags; // preserve winning secondary hit normal in high16
                    }
                }
            }
        }
    }

    if (shared > 0.0f && has_world_recon && !sirius_spatial_vis_unoccluded(share_x, share_n, share_dir, share_dist)) {
        shared = 0.0f;
    }
    m_c_total -= shared;

    // 3. Stream canonical center sample with accumulated Pairwise MIS weight m_c_total
    float w_c = m_c_total * c_tp * center.weight_W;
    if (w_c > 0.0f && w_c < 1e12f) {
        w_sum += w_c;
        if (sirius_rand01(rng) * w_sum <= w_c) {
            selected_neighbor = false;
            acc = center;
        }
    }

    acc.w_sum = w_sum;
    acc.weight_W = (acc.target_p > 1e-12f) ? clamp(w_sum / acc.target_p, 0.0f, 64.0f) : 0.0f;
    if (!(acc.weight_W >= 0.0f && acc.weight_W < 1e20f)) acc.weight_W = 0.0f;
    acc.m_and_flags = min(total_m, 20u) | (acc.m_and_flags & 0xFFFF0000u);

    // Winner-only RT visibility validation: eliminates light/shadow leaking across corners with <= 1 ray/px.
    if (selected_neighbor && acc.weight_W > 0.0f && has_world_recon) {
        if (!sirius_spatial_vis_unoccluded(xc, cn, win_dir, win_dist)) {
            acc.weight_W = 0.0f;
        }
    }

    sirius_store_reservoir(rpc.bda_res_curr + idx, acc);
}
#endif
