// SiriusGI: Half-Res Guided ReSTIR GI + Vose Alias Emissive DI + Motion Temporal & 4-Tap Spatial Reuse.
// - Primary hit: perspective-correct Visibility Buffer barycentric P + cofactor smooth normal N.
// - Emissive DI: O(1) Vose Alias Table RIS (M=8 candidates + 1 ALPHA_MASK visibility ray) for 10K+ emissives.
// - Secondary bounce: Guided 4x4 Clarberg Defensive MIS (or unguided uniform sphere), ALPHA_MASK cutout,
//   real secondary albedo texture + sun NEE shadow + Sirius World Cache multi-bounce + unbiased (1/PI)/pdf weight.
// - Temporal reuse: motion-reprojected via motion_vel + half_gbuf normal/depth disocclusion guard.
// - Spatial reuse (cs_sirius_spatial): 4-tap R2 neighborhood with ReSTIR GI Jacobian |J| and pairwise MIS.

#include "scene_common.slang"

[[vk::constant_id(0)]] const uint SPEC_HW_RAY_QUERY   = 1u;
[[vk::constant_id(1)]] const uint SPEC_SIRIUS_GUIDING = 1u;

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

// 32-byte binary-compatible SiriusReservoir (matches src/sirius/restir.mojo & shaders/sirius_denoise.slang)
struct SiriusReservoir32 {
    uint  dir_oct_packed;
    uint  radiance_rgb9e5;
    float w_sum;
    float weight_W;
    float target_p;
    uint  m_and_flags;
    float hit_dist;
    uint  normal_oct_packed;
};

struct SdfClipmapHeader64 {
    float3   origin;
    float    base_voxel_size;
    uint     dim;
    uint     cascade_count;
    float    range_voxels;
    uint     frame_index;
    uint     dirty_slice_idx;
    uint     active_instances;
    uint     flags;
    uint     reserved0;
    uint64_t reserved1;
    uint64_t reserved2;
};

struct SiriusRestirPush128 {
    uint64_t           bda_camera;
    GpuInstanceXform*  bda_instances;
    GpuInstanceMeta*   bda_inst_meta;
    uint64_t           bda_light_guides;
    uint64_t           bda_mesh_assets;
    uint64_t           bda_sdf_clipmap;
    SiriusGlobalsGPU*  bda_sirius_globals;
    SiriusReservoir32* bda_res_curr;
    SiriusReservoir32* bda_res_prev;
    uint               vp_xy_packed;
    uint               vp_wh_packed;
    uint               half_wh_packed;
    uint               frame_index;
    uint               bucket_mask;
    float              sun_x;
    float              sun_y;
    float              sun_z;
    uint               flags;
    uint               fb_width;
    uint               fb_height;
    uint               pad0;
    uint               pad1;
    uint               pad2;
};

[[vk::push_constant]]
ConstantBuffer<SiriusRestirPush128> rpc;

uint pcg_u32(inout uint state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float rand01(inout uint state) {
    return float(pcg_u32(state) & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

uint pack_oct_u16x2(float3 dir) {
    float2 uv = clarberg_encode_vis(dir);
    return min(uint(uv.x * 65535.0f + 0.5f), 65535u) | (min(uint(uv.y * 65535.0f + 0.5f), 65535u) << 16u);
}

float3 unpack_oct_u16x2(uint p) {
    return clarberg_decode_vis(float2(float(p & 0xFFFFu), float(p >> 16u)) * (1.0f / 65535.0f));
}

uint pack_rgb9e5(float3 rgb_in) {
    float3 c = clamp(rgb_in, float3(0.0f, 0.0f, 0.0f), float3(65408.0f, 65408.0f, 65408.0f));
    float max_c = max(c.x, max(c.y, c.z));
    if (max_c < 1.52587890625e-5f) return 0u;
    int exp_s = clamp(int(floor(log2(max_c))) + 1, -15, 16);
    float scale = 512.0f / exp2(float(exp_s));
    return min(uint(c.x * scale + 0.5f), 511u)
         | (min(uint(c.y * scale + 0.5f), 511u) << 9u)
         | (min(uint(c.z * scale + 0.5f), 511u) << 18u)
         | (uint(exp_s + 15) << 27u);
}

uint row_sum4(uint r) {
    uint p = (r & 0x00FF00FFu) + ((r >> 8u) & 0x00FF00FFu);
    return (p & 0xFFFFu) + (p >> 16u);
}

float3 sample_cosine_hemisphere(float3 N, float u1, float u2) {
    float r = sqrt(saturate(u1));
    float phi = 6.2831853f * u2;
    float x = r * cos(phi), y = r * sin(phi), z = sqrt(max(0.0f, 1.0f - u1));
    float3 up = (abs(N.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    return normalize(T * x + B * y + N * z);
}

float3 eval_sky_indirect(float3 rd, float3 sun, uint sky_mode) {
    float3 d = normalize(rd);
    float h = saturate(d.y);
    float3 zenith  = (sky_mode == 2u) ? float3(0.025f, 0.045f, 0.11f) : float3(0.14f, 0.34f, 0.72f);
    float3 horizon = (sky_mode == 2u) ? float3(0.32f, 0.17f, 0.11f)   : float3(0.56f, 0.66f, 0.78f);
    float3 ground  = (sky_mode == 2u) ? float3(0.02f, 0.02f, 0.03f)   : float3(0.11f, 0.10f, 0.09f);
    float3 sky = (d.y >= 0.0f) ? lerp(horizon, zenith, pow(h, 0.52f)) : lerp(horizon * 0.45f, ground, saturate(-d.y * 3.0f));
    float cos_t = max(dot(d, normalize(sun)), 0.0f);
    float mie = pow(cos_t, 6.0f) * 0.12f;
    float3 tint = (sky_mode == 2u) ? float3(0.85f, 0.40f, 0.18f) : float3(0.95f, 0.88f, 0.75f);
    return sky * ((sky_mode == 2u) ? 0.65f : 0.82f) + tint * mie;
}

float3 sample_guided_defensive_mis(LightGuideCellVis cell, float u_sel, float u1, float u2, out float out_pdf) {
    uint4 rs = uint4(row_sum4(cell.bins_packed_rows.x), row_sum4(cell.bins_packed_rows.y),
                     row_sum4(cell.bins_packed_rows.z), row_sum4(cell.bins_packed_rows.w));
    uint total = max(rs.x + rs.y + rs.z + rs.w, 16u);
    float3 d;
    uint row = 0u, col = 0u;
    if (u_sel < 0.25f) {
        d = clarberg_decode_vis(float2(u1, u2));
        float2 uv = clarberg_encode_vis(d);
        col = min(uint(uv.x * 4.0f), 3u);
        row = min(uint(uv.y * 4.0f), 3u);
    } else {
        float target_r = u1 * float(total);
        float acc_r = 0.0f;
        [unroll] for (uint r = 0u; r < 4u; ++r) {
            float nr = acc_r + float(rs[r]);
            if (target_r <= nr || r == 3u) { row = r; break; }
            acc_r = nr;
        }
        float v_loc = saturate((target_r - acc_r) / max(float(rs[row]), 1.0f));
        float target_c = u2 * float(rs[row]);
        float acc_c = 0.0f;
        uint cw = 1u;
        [unroll] for (uint c = 0u; c < 4u; ++c) {
            cw = (cell.bins_packed_rows[row] >> (c * 8u)) & 0xFFu;
            float nc = acc_c + float(cw);
            if (target_c <= nc || c == 3u) { col = c; break; }
            acc_c = nc;
        }
        float u_loc = saturate((target_c - acc_c) / max(float(cw), 1.0f));
        d = clarberg_decode_vis(float2((float(col) + u_loc) * 0.25f, (float(row) + v_loc) * 0.25f));
    }
    uint bw = max((cell.bins_packed_rows[row] >> (col * 8u)) & 0xFFu, 1u);
    float p_guide = (float(bw) / float(total)) * (16.0f * INV_FOUR_PI);
    out_pdf = 0.75f * p_guide + 0.25f * INV_FOUR_PI;
    return d;
}

float3 xform_normal_restir(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool reconstruct_primary_bary(
    GpuInstanceXform xf, GpuInstanceMeta meta, uint prim, float2 ndc_p,
    out float3 out_p, out float3 out_n
) {
    out_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_n = float3(0.0f, 1.0f, 0.0f);
    if (rpc.bda_mesh_assets == 0ULL || rpc.bda_camera == 0ULL) return false;
    uint mid = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)rpc.bda_mesh_assets)[mid];
    uint tb = prim * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) return false;

    uint* idxs = (uint*)mesh.index_bda;
    float3* verts = (float3*)mesh.vertex_pos_bda;
    uint i0 = idxs[tb + 0u], i1 = idxs[tb + 1u], i2 = idxs[tb + 2u];
    float3 wp0 = mul(xf.world_rel_cam, float4(verts[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(verts[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(verts[i2], 1.0f));

    float4x4 vp = ((CameraData*)rpc.bda_camera)[0].view_proj;
    float4 c0 = mul(vp, float4(wp0, 1.0f));
    float4 c1 = mul(vp, float4(wp1, 1.0f));
    float4 c2 = mul(vp, float4(wp2, 1.0f));
    float iw0 = 1.0f / max(abs(c0.w), 1e-5f);
    float iw1 = 1.0f / max(abs(c1.w), 1e-5f);
    float iw2 = 1.0f / max(abs(c2.w), 1e-5f);
    float2 s0 = c0.xy * iw0, s1 = c1.xy * iw1, s2 = c2.xy * iw2;
    float2 e1 = s1 - s0, e2 = s2 - s0, ep = ndc_p - s0;
    float det = e1.x * e2.y - e1.y * e2.x;
    float3 b = float3(1.0f / 3.0f, 1.0f / 3.0f, 1.0f / 3.0f);
    if (abs(det) > 1e-12f) {
        float inv_det = 1.0f / det;
        float l1 = clamp((ep.x * e2.y - ep.y * e2.x) * inv_det, -0.25f, 1.25f);
        float l2 = clamp((e1.x * ep.y - e1.y * ep.x) * inv_det, -0.25f, 1.25f);
        float l0 = clamp(1.0f - l1 - l2, -0.25f, 1.25f);
        float pw0 = l0 * iw0, pw1 = l1 * iw1, pw2 = l2 * iw2;
        float psum = pw0 + pw1 + pw2;
        if (abs(psum) > 1e-8f) b = float3(pw0, pw1, pw2) * (1.0f / psum);
    }

    out_p = wp0 * b.x + wp1 * b.y + wp2 * b.z;
    if (mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        float3 ln = attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z;
        out_n = xform_normal_restir(xf, ln);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float l2 = dot(fn, fn);
        out_n = (l2 > 1e-12f) ? (fn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

float sample_sdf_clipmap(float3 p, out uint out_cas) {
    out_cas = 3u;
    if (rpc.bda_sdf_clipmap == 0ULL) return 1e6f;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)rpc.bda_sdf_clipmap;
    if (hdr[0].flags == 0u) return 1e6f;
    float3 rel = p - hdr[0].origin;
    float m = max(abs(rel.x), max(abs(rel.y), abs(rel.z)));
    float h0 = hdr[0].base_voxel_size * 61.0f;
    uint cas = (m < h0) ? 0u : ((m < h0 * 2.0f) ? 1u : ((m < h0 * 4.0f) ? 2u : 3u));
    out_cas = cas;
    if (cas >= 3u) return 1e6f;
    float vsize = hdr[0].base_voxel_size * float(1u << cas);
    int3 ic = clamp(int3(round(rel / vsize + float3(63.5f, 63.5f, 63.5f))), int3(0, 0, 0), int3(127, 127, 127));
    uint* words = (uint*)(rpc.bda_sdf_clipmap + 64ULL);
    uint widx = (cas * 128u * 128u * 32u) + (uint(ic.z) * 128u * 32u) + (uint(ic.y) * 32u) + (uint(ic.x) >> 2u);
    uint byte_u = (words[widx] >> ((uint(ic.x) & 3u) * 8u)) & 0xFFu;
    int s8 = (byte_u >= 128u) ? (int(byte_u) - 256) : int(byte_u);
    return (float(s8) * (1.0f / 127.0f)) * (vsize * hdr[0].range_voxels);
}

bool alpha_mask_candidate_solid(uint ci, uint pid, float2 b) {
    if (rpc.bda_inst_meta == nullptr || rpc.bda_mesh_assets == 0ULL ||
        rpc.bda_sirius_globals == nullptr || rpc.bda_sirius_globals[0].bda_materials == 0ULL) return true;
    GpuInstanceMeta cm = rpc.bda_inst_meta[ci];
    uint mcnt = max(rpc.bda_sirius_globals[0].pad.x, 1u);
    uint midx = (cm.material_id > 0u) ? ((cm.material_id - 1u) % mcnt) : 0u;
    GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(rpc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
    GpuMaterialTexInfo16 ti = tinfos[midx];
    if ((ti.flags & 4u) == 0u || (ti.flags & 1u) == 0u || ti.albedo_slot >= 4096u) return true;
    uint mid = (cm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? cm.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)rpc.bda_mesh_assets)[mid];
    uint tb = pid * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_attr_bda == 0ULL || tb + 2u >= mesh.index_count) return true;
    uint* idxs = (uint*)mesh.index_bda;
    GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
    float2 uv = attrs[idxs[tb]].uv * (1.0f - b.x - b.y) + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
    float cutoff = float((ti.flags >> 8u) & 0xFFu) * (1.0f / 255.0f);
    float alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
        .SampleLevel(g_bindless_samplers[1], uv * ti.uv_scale, 1.0f).a;
    return (alpha >= cutoff);
}

bool trace_visibility_ray(float3 ro, float3 rd, float t_max_ray) {
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = t_max_ray;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {
            if (alpha_mask_candidate_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
                q.CommitNonOpaqueTriangleHit();
            }
        }
    }
    return (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT);
#else
    if (rpc.bda_sdf_clipmap != 0ULL) {
        float t = 0.05f;
        for (uint st = 0u; st < 20u; ++st) {
            uint cas;
            float d = sample_sdf_clipmap(ro + rd * t, cas);
            if (cas >= 3u) break;
            float eps = 0.025f * float(1u << cas);
            if (d <= eps) return false;
            t += max(d, eps);
            if (t >= t_max_ray) break;
        }
    }
    return true;
#endif
}

// O(1) Vose Alias Table Emissive Triangle RIS (M=8 candidates + 1 visibility ray -> E/PI units)
float3 eval_vose_emissive_di(
    FrameExt320* ext, float3 P, float3 N, float3 ro, inout uint rng,
    out float3 out_dir, out float out_dist
) {
    out_dir = N;
    out_dist = 32.0f;
    uint n_em = ext[0].emissive_tri_count;
    if (n_em == 0u || ext[0].bda_emissive_tris == 0ULL || rpc.bda_mesh_assets == 0ULL ||
        rpc.bda_sirius_globals == nullptr || rpc.bda_sirius_globals[0].bda_materials == 0ULL) {
        return float3(0.0f, 0.0f, 0.0f);
    }
    EmissiveTri32* etris = (EmissiveTri32*)ext[0].bda_emissive_tris;
    GpuMaterial32* mats  = (GpuMaterial32*)rpc.bda_sirius_globals[0].bda_materials;
    GpuMeshAsset*  mtbl  = (GpuMeshAsset*)rpc.bda_mesh_assets;
    uint mcnt = max(rpc.bda_sirius_globals[0].pad.x, 1u);

    float w_sum = 0.0f;
    float win_tp = 0.0f;
    float3 win_rad = float3(0.0f, 0.0f, 0.0f);
    float3 win_L = N;
    float win_dist = 32.0f;
    uint valid_m = 0u;

    for (uint s = 0u; s < 8u; ++s) {
        float u_pick = rand01(rng) * float(n_em);
        uint k = min(uint(u_pick), n_em - 1u);
        EmissiveTri32 et = etris[k];
        if ((u_pick - float(k)) >= et.prob && et.alias_idx < n_em) {
            et = etris[et.alias_idx];
        }
        GpuInstanceXform xf = rpc.bda_instances[et.inst_idx];
        GpuInstanceMeta  mt = rpc.bda_inst_meta[et.inst_idx];
        uint mid = (mt.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? mt.mesh_asset_id : 0u;
        GpuMeshAsset mesh = mtbl[mid];
        uint tb = et.prim_id * 3u;
        if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) continue;

        uint* idxs = (uint*)mesh.index_bda;
        float3* verts = (float3*)mesh.vertex_pos_bda;
        float3 wp0 = mul(xf.world_rel_cam, float4(verts[idxs[tb + 0u]], 1.0f));
        float3 wp1 = mul(xf.world_rel_cam, float4(verts[idxs[tb + 1u]], 1.0f));
        float3 wp2 = mul(xf.world_rel_cam, float4(verts[idxs[tb + 2u]], 1.0f));

        float r1 = sqrt(rand01(rng)), r2 = rand01(rng);
        float3 ep = wp0 * (1.0f - r1) + wp1 * (r1 * (1.0f - r2)) + wp2 * (r1 * r2);
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float fl2 = dot(fn, fn);
        float3 ne = (fl2 > 1e-12f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);

        float3 to_e = ep - P;
        float d2 = dot(to_e, to_e);
        if (d2 < 1e-4f) continue;
        float dist = sqrt(d2);
        float3 L = to_e / dist;
        float cos_s = max(dot(N, L), 0.0f);
        if (cos_s <= 0.005f) continue;
        float cos_e = max(abs(dot(ne, -L)), 0.05f);
        float G = (cos_s * cos_e) / max(d2, 0.04f);

        float3 em = mats[et.mat_idx % mcnt].emissive;
        float3 contrib = em * (G * (1.0f / PI));
        float tp = dot(contrib, float3(0.2126f, 0.7152f, 0.0722f));
        float pdf_area = max(et.power * et.inv_total_power / max(et.area, 1e-6f), 1e-6f);
        float w = tp / pdf_area;
        valid_m++;
        if (w > 0.0f && w < 1e12f) {
            w_sum += w;
            if (rand01(rng) * w_sum <= w) {
                win_tp = tp; win_rad = contrib; win_L = L; win_dist = dist;
            }
        }
    }

    if (valid_m == 0u || w_sum <= 0.0f || win_tp <= 1e-6f) return float3(0.0f, 0.0f, 0.0f);
    if (!trace_visibility_ray(ro, win_L, max(win_dist - 0.03f, 0.02f))) return float3(0.0f, 0.0f, 0.0f);
    float W = min(w_sum / (float(valid_m) * win_tp), 24.0f);
    out_dir = win_L;
    out_dist = win_dist;
    return min(win_rad * W, float3(16.0f, 16.0f, 16.0f));
}

bool trace_secondary_bounce(
    float3 ro, float3 rd, float3 sun, float3 sun_rad, bool outdoor, uint sky_mode, bool small_studio,
    out float3 out_rad, out float out_dist
) {
    out_rad = float3(0.0f, 0.0f, 0.0f);
    out_dist = 48.0f;
#ifdef USE_HW_RAY_QUERY
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = 64.0f;
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_NONE, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {
            if (alpha_mask_candidate_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
                q.CommitNonOpaqueTriangleHit();
            }
        }
    }
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        out_dist = q.CommittedRayT();
        float3 hp = ro + rd * out_dist;
        uint hi = q.CommittedInstanceID();
        uint pid = q.CommittedPrimitiveIndex();
        float2 b = q.CommittedTriangleBarycentrics();
        GpuInstanceMeta hm = rpc.bda_inst_meta[hi];
        GpuInstanceXform hxf = rpc.bda_instances[hi];
        uint mat_id = (hm.material_id != 0u) ? hm.material_id : (hi + 1u);

        float3 hn = -rd;
        float2 huv = float2(0.0f, 0.0f);
        if (rpc.bda_mesh_assets != 0ULL) {
            uint mid = (hm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? hm.mesh_asset_id : 0u;
            GpuMeshAsset mesh = ((GpuMeshAsset*)rpc.bda_mesh_assets)[mid];
            uint tb = pid * 3u;
            if (mesh.index_bda != 0ULL && mesh.vertex_attr_bda != 0ULL && tb + 2u < mesh.index_count) {
                uint* idxs = (uint*)mesh.index_bda;
                GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
                float b0 = 1.0f - b.x - b.y;
                float3 ln = attrs[idxs[tb]].normal * b0 + attrs[idxs[tb + 1u]].normal * b.x + attrs[idxs[tb + 2u]].normal * b.y;
                hn = xform_normal_restir(hxf, ln);
                if (dot(hn, -rd) < 0.0f) hn = -hn;
                huv = attrs[idxs[tb]].uv * b0 + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
            }
        }

        float3 alb = float3(0.68f, 0.70f, 0.74f);
        float3 em  = float3(0.0f, 0.0f, 0.0f);
        if (rpc.bda_sirius_globals != nullptr && rpc.bda_sirius_globals[0].bda_materials != 0ULL) {
            uint mcnt = max(rpc.bda_sirius_globals[0].pad.x, 1u);
            uint midx = (mat_id > 0u) ? ((mat_id - 1u) % mcnt) : 0u;
            GpuMaterial32 mat = ((GpuMaterial32*)rpc.bda_sirius_globals[0].bda_materials)[midx];
            alb = mat.albedo; em = mat.emissive;
            GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(rpc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
            GpuMaterialTexInfo16 ti = tinfos[midx];
            if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
                float3 tex_alb = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                    .SampleLevel(g_bindless_samplers[1], huv * ti.uv_scale, 2.0f).rgb;
                alb = small_studio ? tex_alb : (alb * tex_alb);
            }
        }

        float nds = max(dot(hn, sun), 0.0f);
        float sun_vis = (nds > 0.02f) ? (trace_visibility_ray(hp + hn * 0.03f, sun, 96.0f) ? 1.0f : 0.0f) : 0.0f;
        float3 direct_irrad = sun_rad * (nds * sun_vis * (1.0f / PI));

        // Infinite multi-bounce via Sirius World Cache lookup at secondary hit
        float3 cache_rad = float3(0.0f, 0.0f, 0.0f);
        if (rpc.bda_light_guides != 0ULL && rpc.bda_sirius_globals != nullptr) {
            float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
            uint cas = select_sirius_cascade_vis(hp, rpc.bda_sirius_globals[0].origin, bcell, max(rpc.bda_sirius_globals[0].cascade_count, 1u));
            uint64_t hkey = make_spatial_guide_key_vis(hp, hn, bcell * float(1u << cas), cas);
            LightGuideCellVis hcell;
            if (probe_bucket_pair_vis((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, hkey, hcell)) {
                cache_rad = unpack_rgb9e5_vis(hcell.radiance_rgb9e5);
            }
        }
        float3 sky_fill = outdoor ? float3(0.06f, 0.08f, 0.12f) : float3(0.02f, 0.025f, 0.035f);
        out_rad = em + alb * (direct_irrad + cache_rad * 0.72f + sky_fill);
        return true;
    }
#else
    if (rpc.bda_sdf_clipmap != 0ULL) {
        float t = 0.06f;
        for (uint step = 0u; step < 36u; ++step) {
            float3 p = ro + rd * t;
            uint cas;
            float d = sample_sdf_clipmap(p, cas);
            if (cas >= 3u) break;
            float eps = 0.025f * float(1u << cas);
            if (d <= eps) {
                out_dist = t;
                float3 hit_irrad = float3(0.32f, 0.31f, 0.30f) * (0.25f + 0.55f * saturate(rd.y * 0.5f + 0.5f));
                if (rpc.bda_light_guides != 0ULL && rpc.bda_sirius_globals != nullptr) {
                    float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
                    uint64_t hkey = make_spatial_guide_key_vis(p, -rd, bcell, 0u);
                    LightGuideCellVis hcell;
                    if (probe_bucket_pair_vis((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, hkey, hcell)) {
                        hit_irrad += unpack_rgb9e5_vis(hcell.radiance_rgb9e5) * 0.75f;
                    }
                }
                out_rad = hit_irrad;
                return true;
            }
            t += max(d, eps);
            if (t > 32.0f) break;
        }
    }
#endif
    if (outdoor || sky_mode != 0u) {
        out_rad = eval_sky_indirect(rd, sun, sky_mode);
    } else {
        float up_t = saturate(rd.y * 0.5f + 0.5f);
        out_rad = lerp(float3(0.015f, 0.018f, 0.025f), float3(0.048f, 0.062f, 0.088f), up_t);
    }
    return false;
}

void reservoir_stream(
    inout SiriusReservoir32 res,
    float3 dir, float3 rad, float tp, float inv_pdf, float dist, float3 n, float u, uint flg
) {
    uint m = (res.m_and_flags & 0xFFFFu) + 1u;
    float w = max(tp, 0.0f) * max(inv_pdf, 0.0f);
    if (!(w >= 0.0f && w < 1e20f)) w = 0.0f;
    res.w_sum += w;
    res.m_and_flags = min(m, 65535u) | (((res.m_and_flags >> 16u) | flg) << 16u);
    if (res.w_sum > 0.0f && u * res.w_sum <= w) {
        res.dir_oct_packed    = pack_oct_u16x2(dir);
        res.radiance_rgb9e5   = pack_rgb9e5(rad);
        res.target_p          = max(tp, 0.0f);
        res.hit_dist          = dist;
        res.normal_oct_packed = pack_oct_u16x2(n);
    }
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_restir(uint3 tid : SV_DispatchThreadID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr) return;
    uint idx = tid.y * hw + tid.x;

    uint vp_x = rpc.vp_xy_packed & 0xFFFFu;
    uint vp_y = rpc.vp_xy_packed >> 16u;
    uint vp_w = max(rpc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(rpc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    SiriusReservoir32 res = (SiriusReservoir32)0;
    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        rpc.bda_instances == nullptr || rpc.bda_inst_meta == nullptr || rpc.bda_camera == 0ULL) {
        rpc.bda_res_curr[idx] = res;
        return;
    }

    uint raw_id = vis.x & VIS_ENTITY_ID_MASK;
    uint max_inst = (rpc.bda_sirius_globals != nullptr && rpc.bda_sirius_globals[0].pad.w > 65536u)
        ? rpc.bda_sirius_globals[0].pad.w : 65536u;
    uint inst_idx = ((vis.x & VIS_ENTITY_GPU_SWARM_BIT) != 0u) ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (inst_idx >= max_inst) { rpc.bda_res_curr[idx] = res; return; }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 P, N;
    if (!reconstruct_primary_bary(rpc.bda_instances[inst_idx], rpc.bda_inst_meta[inst_idx],
                                  vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, P, N)) {
        rpc.bda_res_curr[idx] = res;
        return;
    }

    bool has_g = (rpc.bda_sirius_globals != nullptr);
    uint sflags = has_g ? rpc.bda_sirius_globals[0].flags : 0u;
    bool outdoor = (sflags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    bool small_studio = (sflags & SIRIUS_FLAG_SMALL_STUDIO) != 0u;
    GpuLightEnvHeader32 lh = ((GpuLightEnvHeader32*)(rpc.bda_camera + 96ULL))[0];
    float sun_scale = (lh.sun_intensity > 0.001f) ? lh.sun_intensity : 1.0f;
    float3 sun_rad = float3(5.85f, 4.45f, 2.75f) * sun_scale;

    uint rng_seed = idx ^ (rpc.frame_index * 747796405u + 17u);
    uint rng = pcg_u32(rng_seed);
    float3 sun = normalize(float3(rpc.sun_x, rpc.sun_y, rpc.sun_z));
    float3 ro = P + N * 0.03f;

    uint64_t ext_bda = has_g ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);

    // Optional Vose Alias Emissive Triangle DI (10K+ emissives in 1 visibility ray)
    float3 em_di = float3(0.0f, 0.0f, 0.0f);
    float3 em_dir = N;
    float em_dist = 32.0f;
    if (has_ext && ext[0].emissive_tri_count > 0u) {
        em_di = eval_vose_emissive_di(ext, P, N, ro, rng, em_dir, em_dist);
    }

    bool has_cell = false;
    LightGuideCellVis cell = (LightGuideCellVis)0;
    if (SPEC_SIRIUS_GUIDING != 0u && rpc.bda_light_guides != 0ULL && has_g) {
        float bcell = max(rpc.bda_sirius_globals[0].base_cell_size, 0.1f);
        uint cas = select_sirius_cascade_vis(P, rpc.bda_sirius_globals[0].origin, bcell, max(rpc.bda_sirius_globals[0].cascade_count, 1u));
        uint64_t gkey = make_spatial_guide_key_vis(P, N, bcell * float(1u << cas), cas);
        has_cell = probe_bucket_pair_vis((LightGuideBucketVis*)rpc.bda_light_guides, rpc.bucket_mask, gkey, cell)
                   && ((cell.count_and_age & 0xFFFFu) >= 16u);
    }

    // 2 guided/cosine-hemisphere indirect bounce candidates with exact energy-conserving E/PI normalization
    [unroll]
    for (uint s = 0u; s < 2u; ++s) {
        float u1 = rand01(rng), u2 = rand01(rng), us = rand01(rng);
        float pdf = INV_FOUR_PI;
        float3 rd;
        bool guided = (SPEC_SIRIUS_GUIDING != 0u && has_cell);
        if (guided) {
            rd = sample_guided_defensive_mis(cell, us, u1, u2, pdf);
        } else {
            rd = sample_cosine_hemisphere(N, u1, u2);
            pdf = max(dot(rd, N), 1e-4f) * (1.0f / PI);
        }
        float cos_w = max(dot(rd, N), 0.0f);
        float3 rad = float3(0.0f, 0.0f, 0.0f);
        float dist = 48.0f;
        if (cos_w > 0.01f) {
            trace_secondary_bounce(ro, rd, sun, sun_rad, outdoor, lh.sky_mode, small_studio, rad, dist);
            rad *= cos_w;
        }
        float inv_pdf = (1.0f / PI) / max(pdf, 1e-4f);
        float3 cand_rad = rad + em_di / max(inv_pdf, 1e-3f);
        float tp = max(dot(cand_rad, float3(0.2126f, 0.7152f, 0.0722f)), 1e-4f);
        reservoir_stream(res, rd, cand_rad, tp, inv_pdf, dist, N, rand01(rng), guided ? 1u : 0u);
    }

    // Motion-reprojected temporal reservoir reuse with half_gbuf normal/depth disocclusion guard
    uint unclamp_m = res.m_and_flags & 0xFFFFu;
    if (rpc.bda_res_prev != nullptr && rpc.frame_index > 0u) {
        float3 cam_pos = ((CameraData*)rpc.bda_camera)[0].cam_local_m;
        float curr_z = max(length(P - cam_pos), 0.01f);
        int2 prev_hp = int2(int(tid.x), int(tid.y));
        bool valid_reproj = true;

        if (has_ext && ext[0].motion_tex_slot < 4096u) {
            float2 fb_uv = (float2(fpx) + 0.5f) / float2(max(float(rpc.fb_width), 1.0f), max(float(rpc.fb_height), 1.0f));
            float2 vel = g_bindless_textures[NonUniformResourceIndex(ext[0].motion_tex_slot)]
                .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
            float2 prev_vp_uv = vp_uv - vel;
            if (prev_vp_uv.x < 0.0f || prev_vp_uv.x >= 1.0f || prev_vp_uv.y < 0.0f || prev_vp_uv.y >= 1.0f) {
                valid_reproj = false;
            } else {
                prev_hp = int2(int(prev_vp_uv.x * float(vp_w) * 0.5f), int(prev_vp_uv.y * float(vp_h) * 0.5f));
                prev_hp = clamp(prev_hp, int2(0, 0), int2(int(hw) - 1, int(hh) - 1));
            }
        }
        if (valid_reproj && has_ext && ext[0].bda_half_gbuf_prev != 0ULL) {
            uint* prev_gb = (uint*)ext[0].bda_half_gbuf_prev;
            float3 prev_n;
            float prev_z;
            if (!unpack_half_gbuf_u32(prev_gb[uint(prev_hp.y) * hw + uint(prev_hp.x)], prev_n, prev_z) ||
                dot(prev_n, N) < 0.85f || abs(prev_z - curr_z) / max(curr_z, 0.1f) > 0.12f) {
                valid_reproj = false;
            }
        }

        if (valid_reproj) {
            SiriusReservoir32 prev = rpc.bda_res_prev[uint(prev_hp.y) * hw + uint(prev_hp.x)];
            uint pm = min(prev.m_and_flags & 0xFFFFu, 16u);
            if (pm > 0u && prev.weight_W > 0.0f && prev.weight_W < 1e20f) {
                float3 pn = unpack_oct_u16x2(prev.normal_oct_packed);
                if (dot(pn, N) > 0.85f) {
                    float3 prad = unpack_rgb9e5_vis(prev.radiance_rgb9e5);
                    float3 pdir = unpack_oct_u16x2(prev.dir_oct_packed);
                    float ptp = max(dot(prad, float3(0.2126f, 0.7152f, 0.0722f)), 1e-4f);
                    float w = ptp * prev.weight_W * float(pm);
                    res.w_sum += w;
                    unclamp_m += pm;
                    if (res.w_sum > 0.0f && rand01(rng) * res.w_sum <= w) {
                        res.dir_oct_packed    = pack_oct_u16x2(pdir);
                        res.radiance_rgb9e5   = prev.radiance_rgb9e5;
                        res.target_p          = ptp;
                        res.hit_dist          = prev.hit_dist;
                        res.normal_oct_packed = pack_oct_u16x2(N);
                    }
                }
            }
        }
    }

    float denom = float(unclamp_m) * res.target_p;
    res.weight_W = (unclamp_m > 0u && denom > 1e-8f) ? clamp(res.w_sum / denom, 0.0f, 8.0f) : 0.0f;
    if (!(res.weight_W >= 0.0f && res.weight_W < 1e20f)) res.weight_W = 0.0f;
    res.m_and_flags = min(unclamp_m, 20u) | (res.m_and_flags & 0xFFFF0000u);
    rpc.bda_res_curr[idx] = res;
}

// 4-Tap R2 Spatial Reservoir Reuse Pass (exact un-clamped M denominator -> zero energy drift)
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_spatial(uint3 tid : SV_DispatchThreadID) {
    uint hw = rpc.half_wh_packed & 0xFFFFu;
    uint hh = rpc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || rpc.bda_res_curr == nullptr || rpc.bda_res_prev == nullptr) return;
    uint idx = tid.y * hw + tid.x;

    SiriusReservoir32 center = rpc.bda_res_prev[idx];
    uint cm = min(center.m_and_flags & 0xFFFFu, 20u);
    if (cm == 0u) { rpc.bda_res_curr[idx] = center; return; }

    bool has_g = (rpc.bda_sirius_globals != nullptr);
    uint64_t ext_bda = has_g ? rpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    uint64_t gb_bda = (ext_bda != 0ULL) ? ext[0].bda_half_gbuf_curr : 0ULL;
    uint* half_gb = (uint*)gb_bda;

    float3 cn = unpack_oct_u16x2(center.normal_oct_packed);
    float cz = 1.0f;
    bool has_cz = (gb_bda != 0ULL) && unpack_half_gbuf_u32(half_gb[idx], cn, cz);

    SiriusReservoir32 acc = center;
    float c_w = max(center.target_p * center.weight_W * float(cm), 0.0f);
    acc.w_sum = c_w;
    uint total_m = cm;

    uint rng_seed = idx ^ (rpc.frame_index * 2246822519u + 97u);
    uint rng = pcg_u32(rng_seed);
    static const float2 R2_OFF[4] = {
        float2(-1.0f, -0.6f), float2(0.8f, -1.0f), float2(1.0f, 0.7f), float2(-0.7f, 1.0f)
    };
    float ang = rand01(rng) * 6.2831853f;
    float ca = cos(ang), sa = sin(ang);
    float radius = 8.0f;

    [unroll]
    for (uint k = 0u; k < 4u; ++k) {
        float2 o = R2_OFF[k];
        float2 rot = float2(o.x * ca - o.y * sa, o.x * sa + o.y * ca) * radius;
        int nx = clamp(int(tid.x) + int(round(rot.x)), 0, int(hw) - 1);
        int ny = clamp(int(tid.y) + int(round(rot.y)), 0, int(hh) - 1);
        uint nidx = uint(ny) * hw + uint(nx);
        if (nidx == idx) continue;

        SiriusReservoir32 nb = rpc.bda_res_prev[nidx];
        uint nm = min(nb.m_and_flags & 0xFFFFu, 12u);
        if (nm == 0u || nb.weight_W <= 0.0f || nb.weight_W >= 1e20f) continue;

        float3 nn = unpack_oct_u16x2(nb.normal_oct_packed);
        float nz = cz;
        if (gb_bda != 0ULL) {
            if (!unpack_half_gbuf_u32(half_gb[nidx], nn, nz)) continue;
            if (has_cz && abs(nz - cz) / max(cz, 0.1f) > 0.10f) continue;
        }
        if (dot(cn, nn) < 0.90f) continue;

        float3 ndir = unpack_oct_u16x2(nb.dir_oct_packed);
        float cos_c = max(dot(cn, ndir), 0.0f);
        float cos_n = max(dot(nn, ndir), 0.08f);
        if (cos_c <= 0.02f) continue;

        float cos_ratio = clamp(cos_c / cos_n, 0.25f, 1.5f);
        float3 nrad = unpack_rgb9e5_vis(nb.radiance_rgb9e5);
        float ntp = max(dot(nrad, float3(0.2126f, 0.7152f, 0.0722f)) * cos_ratio, 1e-4f);
        float w = ntp * nb.weight_W * float(nm);
        if (w > 0.0f && w < 1e12f) {
            acc.w_sum += w;
            total_m += nm;
            if (rand01(rng) * acc.w_sum <= w) {
                acc.dir_oct_packed    = nb.dir_oct_packed;
                acc.radiance_rgb9e5   = nb.radiance_rgb9e5;
                acc.target_p          = ntp;
                acc.hit_dist          = nb.hit_dist;
                acc.normal_oct_packed = center.normal_oct_packed;
            }
        }
    }

    float denom = float(total_m) * acc.target_p;
    acc.weight_W = (total_m > 0u && denom > 1e-8f) ? clamp(acc.w_sum / denom, 0.0f, 8.0f) : 0.0f;
    if (!(acc.weight_W >= 0.0f && acc.weight_W < 1e20f)) acc.weight_W = 0.0f;
    acc.m_and_flags = min(total_m, 20u) | (acc.m_and_flags & 0xFFFF0000u);
    rpc.bda_res_curr[idx] = acc;
}
