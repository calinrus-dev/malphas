// SiriusSpecular: Half-Res Area Sun Shadow (1-ray blue-noise Vogel disk, TMax=256m, ALPHA_MASK)
// + 1-Ray 1.75m RTAO (Tier-1 HW RT) / 4-Dir Hi-Z Horizon GTAO (Tier-0) + Motion-Reprojected EMA + 3x3 Bilateral Filter.

#include "scene_common.slang"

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

struct SdfClipmapHeaderSAO {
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

struct SpecularPush128 {
    uint64_t          bda_camera;
    GpuInstanceXform* bda_instances;
    GpuInstanceMeta*  bda_inst_meta;
    uint64_t          bda_light_guides;
    uint64_t          bda_mesh_assets;
    uint64_t          bda_sdf_clipmap;
    SiriusGlobalsGPU* bda_sirius_globals;
    uint64_t          bda_aux0;
    uint64_t          bda_aux1;
    uint              vp_xy_packed;
    uint              vp_wh_packed;
    uint              half_wh_packed;
    uint              frame_index;
    uint              hiz_tex_slot;
    uint              hiz_wh_packed;
    uint              src_img_slot;
    uint              dst_img_slot;
    float             sun_x;
    float             sun_y;
    float             sun_z;
    uint              flags;
    uint              fb_width;
    uint              fb_height;
};

[[vk::push_constant]]
ConstantBuffer<SpecularPush128> spc;

float ign_noise(float2 p, uint frame_idx) {
    float2 q = p + float2(float(frame_idx & 63u) * 5.588238f, float((frame_idx * 7u) & 63u) * 5.588238f);
    return frac(52.9829189f * frac(dot(q, float2(0.06711056f, 0.00583715f))));
}

uint pcg_sao(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

uint pack_sao_u32(float shadow_vis, float ao, float hist_len, float valid) {
    uint s = min(uint(saturate(shadow_vis) * 255.0f + 0.5f), 255u);
    uint a = min(uint(saturate(ao) * 255.0f + 0.5f), 255u);
    uint h = min(uint(clamp(hist_len, 0.0f, 255.0f) + 0.5f), 255u);
    uint v = min(uint(saturate(valid) * 255.0f + 0.5f), 255u);
    return s | (a << 8u) | (h << 16u) | (v << 24u);
}

float4 unpack_sao_u32(uint p) {
    return float4(
        float(p & 0xFFu) * (1.0f / 255.0f),
        float((p >> 8u) & 0xFFu) * (1.0f / 255.0f),
        float((p >> 16u) & 0xFFu),
        float((p >> 24u) & 0xFFu) * (1.0f / 255.0f)
    );
}

float3 xform_normal_sao(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool reconstruct_sao_primary(
    GpuInstanceXform xf, GpuInstanceMeta meta, uint prim, float2 ndc_p,
    out float3 out_p, out float3 out_n
) {
    out_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_n = float3(0.0f, 1.0f, 0.0f);
    if (spc.bda_mesh_assets == 0ULL || spc.bda_camera == 0ULL) return false;
    uint mid = (meta.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? meta.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)spc.bda_mesh_assets)[mid];
    uint tb = prim * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) return false;

    uint* idxs = (uint*)mesh.index_bda;
    float3* verts = (float3*)mesh.vertex_pos_bda;
    uint i0 = idxs[tb + 0u], i1 = idxs[tb + 1u], i2 = idxs[tb + 2u];
    float3 wp0 = mul(xf.world_rel_cam, float4(verts[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(verts[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(verts[i2], 1.0f));

    float4x4 vp = ((CameraData*)spc.bda_camera)[0].view_proj;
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
        out_n = xform_normal_sao(xf, attrs[i0].normal * b.x + attrs[i1].normal * b.y + attrs[i2].normal * b.z);
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float l2 = dot(fn, fn);
        out_n = (l2 > 1e-12f) ? (fn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

#ifdef USE_HW_RAY_QUERY
bool sao_alpha_solid(uint ci, uint pid, float2 b) {
    if (spc.bda_inst_meta == nullptr || spc.bda_mesh_assets == 0ULL ||
        spc.bda_sirius_globals == nullptr || spc.bda_sirius_globals[0].bda_materials == 0ULL) return true;
    GpuInstanceMeta cm = spc.bda_inst_meta[ci];
    uint mcnt = max(spc.bda_sirius_globals[0].pad.x, 1u);
    uint midx = (cm.material_id > 0u) ? ((cm.material_id - 1u) % mcnt) : 0u;
    GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(spc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
    GpuMaterialTexInfo16 ti = tinfos[midx];
    if ((ti.flags & 4u) == 0u || (ti.flags & 1u) == 0u || ti.albedo_slot >= 4096u) return true;
    uint mid = (cm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? cm.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)spc.bda_mesh_assets)[mid];
    uint tb = pid * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_attr_bda == 0ULL || tb + 2u >= mesh.index_count) return true;
    uint* idxs = (uint*)mesh.index_bda;
    GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
    float2 uv = attrs[idxs[tb]].uv * (1.0f - b.x - b.y) + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
    float cutoff = float((ti.flags >> 8u) & 0xFFu) * (1.0f / 255.0f);
    float alpha = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
        .SampleLevel(g_bindless_samplers[1], uv * ti.uv_scale, 0.0f).a;
    return (alpha >= cutoff);
}

float trace_sun_vis_rt(float3 ro, float3 rd) {
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.015f;
    ray.TMax      = 256.0f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {
            if (sao_alpha_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
                q.CommitNonOpaqueTriangleHit();
            }
        }
    }
    return (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) ? 0.0f : 1.0f;
}

float trace_rtao_rt(float3 ro, float3 rd, float max_dist) {
    RayDesc ray;
    ray.Origin    = ro;
    ray.Direction = rd;
    ray.TMin      = 0.02f;
    ray.TMax      = max_dist;
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_NONE, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE) {
            if (sao_alpha_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
                q.CommitNonOpaqueTriangleHit();
            }
        }
    }
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        float t = saturate(q.CommittedRayT() / max_dist);
        return t * t;
    }
    return 1.0f;
}
#else
float sample_sdf_sao(float3 p, out uint out_cas) {
    out_cas = 3u;
    if (spc.bda_sdf_clipmap == 0ULL) return 1e6f;
    SdfClipmapHeaderSAO* hdr = (SdfClipmapHeaderSAO*)spc.bda_sdf_clipmap;
    if (hdr[0].flags == 0u) return 1e6f;
    float3 rel = p - hdr[0].origin;
    float m = max(abs(rel.x), max(abs(rel.y), abs(rel.z)));
    float h0 = hdr[0].base_voxel_size * 61.0f;
    uint cas = (m < h0) ? 0u : ((m < h0 * 2.0f) ? 1u : ((m < h0 * 4.0f) ? 2u : 3u));
    out_cas = cas;
    if (cas >= 3u) return 1e6f;
    float vsize = hdr[0].base_voxel_size * float(1u << cas);
    int3 ic = clamp(int3(round(rel / vsize + float3(63.5f, 63.5f, 63.5f))), int3(0, 0, 0), int3(127, 127, 127));
    uint* words = (uint*)(spc.bda_sdf_clipmap + 64ULL);
    uint widx = (cas * 128u * 128u * 32u) + (uint(ic.z) * 128u * 32u) + (uint(ic.y) * 32u) + (uint(ic.x) >> 2u);
    uint byte_u = (words[widx] >> ((uint(ic.x) & 3u) * 8u)) & 0xFFu;
    int s8 = (byte_u >= 128u) ? (int(byte_u) - 256) : int(byte_u);
    return (float(s8) * (1.0f / 127.0f)) * (vsize * hdr[0].range_voxels);
}

float trace_sun_vis_sdf(float3 ro, float3 rd) {
    if (spc.bda_sdf_clipmap == 0ULL) return 1.0f;
    float t = 0.08f;
    float vis = 1.0f;
    for (uint s = 0u; s < 32u; ++s) {
        uint cas;
        float d = sample_sdf_sao(ro + rd * t, cas);
        if (cas >= 3u) break;
        float eps = 0.025f * float(1u << cas);
        if (d <= eps) return 0.0f;
        vis = min(vis, saturate(8.0f * d / max(t, 0.1f)));
        t += max(d, eps);
        if (t > 40.0f) break;
    }
    return vis;
}

float eval_hiz_gtao(float2 fb_uv, float curr_z, float angle0) {
    if (spc.hiz_tex_slot >= 4096u) return 1.0f;
    float occ = 0.0f;
    float2 inv_fb = float2(1.0f / max(float(spc.fb_width), 1.0f), 1.0f / max(float(spc.fb_height), 1.0f));
    float c_ndc_z = g_bindless_textures[NonUniformResourceIndex(spc.hiz_tex_slot)]
        .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).r;
    [unroll] for (uint d = 0u; d < 4u; ++d) {
        float ang = angle0 + float(d) * 1.5707963f;
        float2 dir = float2(cos(ang), sin(ang));
        float max_h = 0.0f;
        [unroll] for (uint st = 1u; st <= 4u; ++st) {
            float rad_px = float(st * st) * 2.5f;
            float2 suv = saturate(fb_uv + dir * rad_px * inv_fb);
            float sz = g_bindless_textures[NonUniformResourceIndex(spc.hiz_tex_slot)]
                .SampleLevel(g_bindless_samplers[2], suv, 1.0f).r;
            float dz = c_ndc_z - sz;
            if (dz > 0.00015f && dz < 0.015f) {
                max_h = max(max_h, saturate(dz * 280.0f / float(st)));
            }
        }
        occ += max_h;
    }
    return saturate(1.0f - occ * 0.22f);
}
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_shadow_ao_trace(uint3 tid : SV_DispatchThreadID) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || spc.bda_aux0 == 0ULL) return;
    uint idx = tid.y * hw + tid.x;
    uint* dst_buf = (uint*)spc.bda_aux0;

    uint vp_x = spc.vp_xy_packed & 0xFFFFu;
    uint vp_y = spc.vp_xy_packed >> 16u;
    uint vp_w = max(spc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(spc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr || spc.bda_camera == 0ULL) {
        dst_buf[idx] = pack_sao_u32(1.0f, 1.0f, 0.0f, 0.0f);
        return;
    }

    uint raw_id = vis.x & VIS_ENTITY_ID_MASK;
    uint max_inst = (spc.bda_sirius_globals != nullptr && spc.bda_sirius_globals[0].pad.w > 65536u)
        ? spc.bda_sirius_globals[0].pad.w : 65536u;
    uint inst_idx = ((vis.x & VIS_ENTITY_GPU_SWARM_BIT) != 0u) ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (inst_idx >= max_inst) { dst_buf[idx] = pack_sao_u32(1.0f, 1.0f, 0.0f, 0.0f); return; }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 P, N;
    if (!reconstruct_sao_primary(spc.bda_instances[inst_idx], spc.bda_inst_meta[inst_idx],
                                 vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, P, N)) {
        dst_buf[idx] = pack_sao_u32(1.0f, 1.0f, 0.0f, 0.0f);
        return;
    }

    float3 cam_pos = ((CameraData*)spc.bda_camera)[0].cam_local_m;
    float curr_z = max(length(P - cam_pos), 0.01f);
    float3 sun = normalize(float3(spc.sun_x, spc.sun_y, spc.sun_z));
    float3 ro = P + N * (0.020f + 0.0012f * curr_z);

    // Blue-noise spatiotemporal jittered Vogel disk for soft area sun shadows
    float u0 = ign_noise(float2(tid.xy), spc.frame_index);
    uint  h1 = pcg_sao(idx ^ (spc.frame_index * 747796405u + 31u));
    float u1 = float(h1 & 0x00FFFFFFu) * (1.0f / 16777216.0f);
    float u2 = float(pcg_sao(h1) & 0x00FFFFFFu) * (1.0f / 16777216.0f);

    float sun_vis = 1.0f;
    if ((vis.x & VIS_ENTITY_GPU_SWARM_BIT) == 0u) {
        if (dot(N, sun) <= 0.0f) {
            sun_vis = 0.0f;
        } else {
            float3 sup = (abs(sun.y) > 0.9f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 1.0f, 0.0f);
            float3 st = normalize(cross(sup, sun));
            float3 sb = cross(sun, st);
            float rad = 0.018f * sqrt(u0);
            float phi = 6.2831853f * u1;
            float3 sun_jit = normalize(sun + (st * cos(phi) + sb * sin(phi)) * rad);
#ifdef USE_HW_RAY_QUERY
            sun_vis = trace_sun_vis_rt(ro, sun_jit);
#else
            sun_vis = trace_sun_vis_sdf(ro, sun_jit);
#endif
        }
    }

    // 1-ray 1.75m cosine-hemisphere RTAO (Tier-1) or Hi-Z Horizon GTAO (Tier-0)
    float ao = 1.0f;
#ifdef USE_HW_RAY_QUERY
    float r_ao = sqrt(saturate(u2));
    float p_ao = 6.2831853f * u0;
    float3 aup = (abs(N.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 aT = normalize(cross(aup, N));
    float3 aB = cross(N, aT);
    float3 ao_dir = normalize(aT * (r_ao * cos(p_ao)) + aB * (r_ao * sin(p_ao)) + N * sqrt(max(0.0f, 1.0f - u2)));
    ao = trace_rtao_rt(ro, ao_dir, 1.75f);
#else
    float2 fb_uv = (float2(fpx) + 0.5f) / float2(max(float(spc.fb_width), 1.0f), max(float(spc.fb_height), 1.0f));
    ao = eval_hiz_gtao(fb_uv, curr_z, u0 * 6.2831853f);
#endif

    // Motion-reprojected temporal EMA with half_gbuf normal/depth disocclusion guard
    float out_s = sun_vis;
    float out_a = ao;
    float out_h = 1.0f;
    uint64_t ext_bda = (spc.bda_sirius_globals != nullptr) ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    if (spc.bda_aux1 != 0ULL && (spc.flags & 4u) != 0u && ext_bda != 0ULL) {
        int2 prev_hp = int2(int(tid.x), int(tid.y));
        bool valid_prev = true;
        if (ext[0].motion_tex_slot < 4096u) {
            float2 fb_uv = (float2(fpx) + 0.5f) / float2(max(float(spc.fb_width), 1.0f), max(float(spc.fb_height), 1.0f));
            float2 vel = g_bindless_textures[NonUniformResourceIndex(ext[0].motion_tex_slot)]
                .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
            float2 prev_uv = vp_uv - vel;
            if (prev_uv.x < 0.0f || prev_uv.x >= 1.0f || prev_uv.y < 0.0f || prev_uv.y >= 1.0f) valid_prev = false;
            else prev_hp = clamp(int2(int(prev_uv.x * float(vp_w) * 0.5f), int(prev_uv.y * float(vp_h) * 0.5f)),
                                 int2(0, 0), int2(int(hw) - 1, int(hh) - 1));
        }
        if (valid_prev && ext[0].bda_half_gbuf_prev != 0ULL) {
            float3 pn; float pz;
            uint* prev_gb = (uint*)ext[0].bda_half_gbuf_prev;
            if (!unpack_half_gbuf_u32(prev_gb[uint(prev_hp.y) * hw + uint(prev_hp.x)], pn, pz) ||
                dot(pn, N) < 0.88f || abs(pz - curr_z) / max(curr_z, 0.1f) > 0.10f) {
                valid_prev = false;
            }
        }
        if (valid_prev) {
            float4 prev_v = unpack_sao_u32(((uint*)spc.bda_aux1)[uint(prev_hp.y) * hw + uint(prev_hp.x)]);
            if (prev_v.w > 0.5f && prev_v.z >= 1.0f) {
                out_h = min(prev_v.z + 1.0f, 16.0f);
                float alpha = max(1.0f / out_h, 0.08f);
                out_s = lerp(prev_v.x, sun_vis, alpha);
                out_a = lerp(prev_v.y, ao,      alpha);
            }
        }
    }

    dst_buf[idx] = pack_sao_u32(out_s, out_a, out_h, 1.0f);
}

// Single-pass 3x3 edge-stopping bilateral spatial filter (normal^32 + depth)
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_shadow_ao_filter(uint3 tid : SV_DispatchThreadID) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || spc.bda_aux0 == 0ULL || spc.bda_aux1 == 0ULL) return;
    uint idx = tid.y * hw + tid.x;
    uint* src_buf = (uint*)spc.bda_aux0;
    uint* dst_buf = (uint*)spc.bda_aux1;

    float4 cv = unpack_sao_u32(src_buf[idx]);
    if (cv.w < 0.5f) { dst_buf[idx] = pack_sao_u32(1.0f, 1.0f, 0.0f, 0.0f); return; }

    uint64_t ext_bda = (spc.bda_sirius_globals != nullptr) ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    uint64_t gb_bda = (ext_bda != 0ULL) ? ext[0].bda_half_gbuf_curr : 0ULL;
    uint* gb = (uint*)gb_bda;
    float3 cn = float3(0.0f, 1.0f, 0.0f);
    float  cz = 1.0f;
    bool has_gb = (gb_bda != 0ULL) && unpack_half_gbuf_u32(gb[idx], cn, cz);

    static const float K3[3] = { 0.25f, 0.5f, 0.25f };
    float2 sum_sa = cv.xy;
    float  sum_w  = 1.0f;
    [unroll] for (int dy = -1; dy <= 1; ++dy) {
        [unroll] for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(tid.x) + dx, 0, int(hw) - 1);
            int ny = clamp(int(tid.y) + dy, 0, int(hh) - 1);
            uint nidx = uint(ny) * hw + uint(nx);
            float4 tv = unpack_sao_u32(src_buf[nidx]);
            if (tv.w < 0.5f) continue;
            float gw = 1.0f;
            if (has_gb) {
                float3 tn; float tz;
                if (!unpack_half_gbuf_u32(gb[nidx], tn, tz)) continue;
                gw = pow(max(dot(cn, tn), 0.0f), 32.0f) * exp(-min(abs(cz - tz) / (0.08f * cz + 0.04f), 16.0f));
            }
            float w = K3[dx + 1] * K3[dy + 1] * gw;
            sum_sa += tv.xy * w;
            sum_w  += w;
        }
    }
    float inv_w = 1.0f / max(sum_w, 1e-5f);
    dst_buf[idx] = pack_sao_u32(sum_sa.x * inv_w, sum_sa.y * inv_w, cv.z, 1.0f);
}
