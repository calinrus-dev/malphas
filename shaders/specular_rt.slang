// SiriusSpecular: Half-Res Heitz (2018) GGX VNDF RT Reflections (Tier-1) / 24-Step Hi-Z SSR (Tier-0)
// + Roughness <= 0.65 Gate + Motion-Reprojected Temporal EMA + Roughness-Adaptive 5x5 Bilateral Filter.

#include "scene_common.slang"

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

[[vk::binding(4, 0)]]
[[vk::image_format("rgba16f")]]
RWTexture2D<float4> g_storage_images[];

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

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

uint pcg_spec(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float3 sanitize_spec(float3 c) {
    float3 r = float3(
        (isnan(c.x) || isinf(c.x)) ? 0.0f : max(c.x, 0.0f),
        (isnan(c.y) || isinf(c.y)) ? 0.0f : max(c.y, 0.0f),
        (isnan(c.z) || isinf(c.z)) ? 0.0f : max(c.z, 0.0f)
    );
    return min(r, float3(24.0f, 24.0f, 24.0f));
}

// Heitz (2018) "Sampling the GGX Distribution of Visible Normals"
float3 sample_ggx_vndf(float3 V_w, float3 N_w, float alpha, float u1, float u2) {
    float3 up = (abs(N_w.y) < 0.92f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
    float3 T = normalize(cross(up, N_w));
    float3 B = cross(N_w, T);
    float3 Ve = float3(dot(V_w, T), dot(V_w, B), max(dot(V_w, N_w), 0.05f));

    float3 Vh = normalize(float3(alpha * Ve.x, alpha * Ve.y, Ve.z));
    float lensq = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = (lensq > 1e-7f) ? (float3(-Vh.y, Vh.x, 0.0f) * rsqrt(lensq)) : float3(1.0f, 0.0f, 0.0f);
    float3 T2 = cross(Vh, T1);

    float r = sqrt(saturate(u1));
    float phi = 6.2831853f * u2;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s = 0.5f * (1.0f + Vh.z);
    t2 = (1.0f - s) * sqrt(max(0.0f, 1.0f - t1 * t1)) + s * t2;

    float3 Nh = t1 * T1 + t2 * T2 + sqrt(max(0.0f, 1.0f - t1 * t1 - t2 * t2)) * Vh;
    float3 Ne = normalize(float3(alpha * Nh.x, alpha * Nh.y, max(0.0f, Nh.z)));
    return normalize(T * Ne.x + B * Ne.y + N_w * Ne.z);
}

float3 xform_normal_spec(GpuInstanceXform xf, float3 ln) {
    float3 c0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
    float3 c1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
    float3 c2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
    float3 n0 = cross(c1, c2), n1 = cross(c2, c0), n2 = cross(c0, c1);
    float sgn = (dot(c0, n0) < 0.0f) ? -1.0f : 1.0f;
    float3 wn = (n0 * ln.x + n1 * ln.y + n2 * ln.z) * sgn;
    float l2 = dot(wn, wn);
    return (l2 > 1e-12f) ? (wn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}

bool reconstruct_spec_primary(
    GpuInstanceXform xf, GpuInstanceMeta meta, uint prim, float2 ndc_p,
    out float3 out_p, out float3 out_n, out float3 out_t, out float out_bsign, out float2 out_uv
) {
    out_p = float3(xf.world_rel_cam[0][3], xf.world_rel_cam[1][3], xf.world_rel_cam[2][3]);
    out_n = float3(0.0f, 1.0f, 0.0f); out_t = float3(1.0f, 0.0f, 0.0f); out_bsign = 1.0f; out_uv = float2(0.0f, 0.0f);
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
        GpuVertexAttr32 a0 = attrs[i0], a1 = attrs[i1], a2 = attrs[i2];
        out_n = xform_normal_spec(xf, a0.normal * b.x + a1.normal * b.y + a2.normal * b.z);
        float3 lt = a0.tangent * b.x + a1.tangent * b.y + a2.tangent * b.z;
        float3 xc0 = float3(xf.world_rel_cam[0][0], xf.world_rel_cam[1][0], xf.world_rel_cam[2][0]);
        float3 xc1 = float3(xf.world_rel_cam[0][1], xf.world_rel_cam[1][1], xf.world_rel_cam[2][1]);
        float3 xc2 = float3(xf.world_rel_cam[0][2], xf.world_rel_cam[1][2], xf.world_rel_cam[2][2]);
        out_bsign = ((dot(lt, lt) < 0.56f) ? -1.0f : 1.0f) * ((dot(xc0, cross(xc1, xc2)) < 0.0f) ? -1.0f : 1.0f);
        float3 wt = float3(dot(xf.world_rel_cam[0].xyz, lt), dot(xf.world_rel_cam[1].xyz, lt), dot(xf.world_rel_cam[2].xyz, lt));
        wt = wt - out_n * dot(wt, out_n);
        float tl2 = dot(wt, wt);
        if (tl2 > 1e-10f) out_t = wt * rsqrt(tl2);
        else {
            float3 up = (abs(out_n.y) < 0.9f) ? float3(0.0f, 1.0f, 0.0f) : float3(1.0f, 0.0f, 0.0f);
            out_t = normalize(cross(up, out_n));
        }
        out_uv = a0.uv * b.x + a1.uv * b.y + a2.uv * b.z;
    } else {
        float3 fn = cross(wp1 - wp0, wp2 - wp0);
        float l2 = dot(fn, fn);
        out_n = (l2 > 1e-12f) ? (fn * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
    }
    return true;
}

#ifdef USE_HW_RAY_QUERY
bool spec_alpha_solid(uint ci, uint pid, float2 b) {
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
        .SampleLevel(g_bindless_samplers[1], uv * ti.uv_scale, 1.0f).a;
    return (alpha >= cutoff);
}

bool spec_sun_visible(float3 ro, float3 sun) {
    RayDesc ray;
    ray.Origin = ro; ray.Direction = sun; ray.TMin = 0.02f; ray.TMax = 128.0f;
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE &&
            spec_alpha_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
            q.CommitNonOpaqueTriangleHit();
        }
    }
    return (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT);
}

float3 trace_specular_ray_rt(float3 ro, float3 rd, float3 sun, float3 sun_rad, bool outdoor, uint sky_mode, bool small_studio) {
    RayDesc ray;
    ray.Origin = ro; ray.Direction = rd; ray.TMin = 0.02f; ray.TMax = 64.0f;
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(g_tlas, RAY_FLAG_NONE, 0x01u, ray);
    while (q.Proceed()) {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE &&
            spec_alpha_solid(q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics())) {
            q.CommitNonOpaqueTriangleHit();
        }
    }
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        float3 hp = ro + rd * q.CommittedRayT();
        uint hi = q.CommittedInstanceID();
        uint pid = q.CommittedPrimitiveIndex();
        float2 b = q.CommittedTriangleBarycentrics();
        GpuInstanceMeta hm = spc.bda_inst_meta[hi];
        GpuInstanceXform hxf = spc.bda_instances[hi];
        uint mat_id = (hm.material_id != 0u) ? hm.material_id : (hi + 1u);

        float3 hn = -rd;
        float2 huv = float2(0.0f, 0.0f);
        if (spc.bda_mesh_assets != 0ULL) {
            uint mid = (hm.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? hm.mesh_asset_id : 0u;
            GpuMeshAsset mesh = ((GpuMeshAsset*)spc.bda_mesh_assets)[mid];
            uint tb = pid * 3u;
            if (mesh.index_bda != 0ULL && mesh.vertex_attr_bda != 0ULL && tb + 2u < mesh.index_count) {
                uint* idxs = (uint*)mesh.index_bda;
                GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
                float b0 = 1.0f - b.x - b.y;
                hn = xform_normal_spec(hxf, attrs[idxs[tb]].normal * b0 + attrs[idxs[tb + 1u]].normal * b.x + attrs[idxs[tb + 2u]].normal * b.y);
                if (dot(hn, -rd) < 0.0f) hn = -hn;
                huv = attrs[idxs[tb]].uv * b0 + attrs[idxs[tb + 1u]].uv * b.x + attrs[idxs[tb + 2u]].uv * b.y;
            }
        }
        float3 alb = float3(0.68f, 0.70f, 0.74f);
        float3 em  = float3(0.0f, 0.0f, 0.0f);
        if (spc.bda_sirius_globals != nullptr && spc.bda_sirius_globals[0].bda_materials != 0ULL) {
            uint mcnt = max(spc.bda_sirius_globals[0].pad.x, 1u);
            uint midx = (mat_id > 0u) ? ((mat_id - 1u) % mcnt) : 0u;
            GpuMaterial32 mat = ((GpuMaterial32*)spc.bda_sirius_globals[0].bda_materials)[midx];
            alb = mat.albedo; em = mat.emissive;
            GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(spc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
            GpuMaterialTexInfo16 ti = tinfos[midx];
            if ((ti.flags & 1u) != 0u && ti.albedo_slot < 4096u) {
                float3 tex_alb = g_bindless_textures[NonUniformResourceIndex(ti.albedo_slot)]
                    .SampleLevel(g_bindless_samplers[1], huv * ti.uv_scale, 1.0f).rgb;
                alb = small_studio ? tex_alb : (alb * tex_alb);
            }
        }
        float nds = max(dot(hn, sun), 0.0f);
        float svis = (nds > 0.02f) ? (spec_sun_visible(hp + hn * 0.03f, sun) ? 1.0f : 0.0f) : 0.0f;
        float3 cache_rad = float3(0.0f, 0.0f, 0.0f);
        if (spc.bda_light_guides != 0ULL && spc.bda_sirius_globals != nullptr) {
            float bcell = max(spc.bda_sirius_globals[0].base_cell_size, 0.1f);
            uint cas = select_sirius_cascade_vis(hp, spc.bda_sirius_globals[0].origin, bcell, max(spc.bda_sirius_globals[0].cascade_count, 1u));
            uint64_t hkey = make_spatial_guide_key_vis(hp, hn, bcell * float(1u << cas), cas);
            LightGuideCellVis hcell;
            if (probe_bucket_pair_vis((LightGuideBucketVis*)spc.bda_light_guides, spc.bda_sirius_globals[0].bucket_mask, hkey, hcell)) {
                cache_rad = unpack_rgb9e5_vis(hcell.radiance_rgb9e5);
            }
        }
        float3 amb = outdoor ? float3(0.09f, 0.12f, 0.18f) : float3(0.025f, 0.032f, 0.045f);
        return em + alb * (sun_rad * (nds * svis * (1.0f / PI)) + cache_rad * 0.85f + amb);
    }
    return (outdoor || sky_mode != 0u)
        ? (eval_physical_sky(rd, sun, sky_mode) * 0.62f)
        : lerp(float3(0.015f, 0.020f, 0.028f), float3(0.28f, 0.25f, 0.22f), saturate(rd.y * 0.5f + 0.5f));
}
#else
float3 trace_specular_ssr(
    float3 P, float3 rd, float3 sun, bool outdoor, uint sky_mode, FrameExt320* ext, float vp_x, float vp_y, float vp_w, float vp_h
) {
    if (spc.hiz_tex_slot < 4096u && ext != nullptr && ext[0].hdr_tex_slot < 4096u && spc.bda_camera != 0ULL) {
        float4x4 vp = ((CameraData*)spc.bda_camera)[0].view_proj;
        float t = 0.08f;
        for (uint st = 0u; st < 24u; ++st) {
            float3 q = P + rd * t;
            float4 clip = mul(vp, float4(q, 1.0f));
            if (clip.w <= 1e-4f) break;
            float3 ndc = clip.xyz / clip.w;
            if (ndc.x < -1.0f || ndc.x > 1.0f || ndc.y < -1.0f || ndc.y > 1.0f || ndc.z < 0.0f || ndc.z > 1.0f) break;
            float2 suv = (float2(vp_x, vp_y) + (ndc.xy * 0.5f + 0.5f) * float2(vp_w, vp_h))
                       / float2(max(float(spc.fb_width), 1.0f), max(float(spc.fb_height), 1.0f));
            float sz = g_bindless_textures[NonUniformResourceIndex(spc.hiz_tex_slot)]
                .SampleLevel(g_bindless_samplers[2], saturate(suv), 0.0f).r;
            if (ndc.z > sz && (ndc.z - sz) < 0.012f) {
                return g_bindless_textures[NonUniformResourceIndex(ext[0].hdr_tex_slot)]
                    .SampleLevel(g_bindless_samplers[0], saturate(suv), 0.0f).rgb;
            }
            t += 0.12f * (1.0f + float(st) * 0.18f);
        }
    }
    return (outdoor || sky_mode != 0u)
        ? (eval_physical_sky(rd, sun, sky_mode) * 0.55f)
        : lerp(float3(0.015f, 0.020f, 0.028f), float3(0.28f, 0.25f, 0.22f), saturate(rd.y * 0.5f + 0.5f));
}
#endif

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_specular_trace(uint3 tid : SV_DispatchThreadID) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || spc.dst_img_slot >= 64u) return;

    uint vp_x = spc.vp_xy_packed & 0xFFFFu;
    uint vp_y = spc.vp_xy_packed >> 16u;
    uint vp_w = max(spc.vp_wh_packed & 0xFFFFu, 1u);
    uint vp_h = max(spc.vp_wh_packed >> 16u, 1u);
    int2 fpx = int2(int(vp_x + min(tid.x * 2u, vp_w - 1u)), int(vp_y + min(tid.y * 2u, vp_h - 1u)));
    uint2 vis = g_vis_buffer.Load(int3(fpx, 0));

    if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u ||
        spc.bda_instances == nullptr || spc.bda_inst_meta == nullptr || spc.bda_camera == 0ULL) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    uint raw_id = vis.x & VIS_ENTITY_ID_MASK;
    uint max_inst = (spc.bda_sirius_globals != nullptr && spc.bda_sirius_globals[0].pad.w > 65536u)
        ? spc.bda_sirius_globals[0].pad.w : 65536u;
    uint inst_idx = ((vis.x & VIS_ENTITY_GPU_SWARM_BIT) != 0u) ? raw_id : ((raw_id > 0u) ? (raw_id - 1u) : 0u);
    if (inst_idx >= max_inst) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
    float3 P, N, T; float bsign; float2 suv;
    if (!reconstruct_spec_primary(spc.bda_instances[inst_idx], spc.bda_inst_meta[inst_idx],
                                  vis.y & 0x003FFFFFu, vp_uv * 2.0f - 1.0f, P, N, T, bsign, suv)) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    // Load material roughness & normal map to enforce roughness <= 0.65 gate
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = raw_id;
    float roughness = 0.5f;
    float3 N_geom = N;
    bool has_g = (spc.bda_sirius_globals != nullptr);
    if (has_g && spc.bda_sirius_globals[0].bda_materials != 0ULL) {
        uint mcnt = max(spc.bda_sirius_globals[0].pad.x, 1u);
        uint midx = (material_id > 0u) ? ((material_id - 1u) % mcnt) : 0u;
        GpuMaterial32 mat = ((GpuMaterial32*)spc.bda_sirius_globals[0].bda_materials)[midx];
        roughness = clamp(mat.roughness, 0.04f, 0.98f);
        GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(spc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
        GpuMaterialTexInfo16 ti = tinfos[midx];
        if ((ti.flags & 2u) != 0u && ti.nrm_arm_slot < 4096u) {
            float4 na = g_bindless_textures[NonUniformResourceIndex(ti.nrm_arm_slot)]
                .SampleLevel(g_bindless_samplers[1], suv * ti.uv_scale, 0.5f);
            float2 nxy = na.rg * 2.0f - 1.0f;
            float  nz  = sqrt(max(1.0f - dot(nxy, nxy), 0.01f));
            float3 B   = cross(N_geom, T) * bsign;
            N = normalize(T * nxy.x + B * nxy.y + N_geom * nz);
            roughness = clamp(na.b, 0.04f, 0.98f);
        }
    }

    if (roughness > 0.65f) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float3 cam_pos = ((CameraData*)spc.bda_camera)[0].cam_local_m;
    float  curr_z  = max(length(P - cam_pos), 0.01f);
    float3 V = normalize(cam_pos - P);
    uint h = pcg_spec((tid.y * hw + tid.x) ^ (spc.frame_index * 747796405u + 53u));
    float u1 = float(h & 0x00FFFFFFu) * (1.0f / 16777216.0f);
    float u2 = float(pcg_spec(h) & 0x00FFFFFFu) * (1.0f / 16777216.0f);

    float alpha = clamp(roughness * roughness, 0.002f, 0.36f);
    float3 H = sample_ggx_vndf(V, N, alpha, u1 * 0.85f, u2);
    float3 R = reflect(-V, H);
    if (dot(R, N_geom) <= 0.01f) R = reflect(-V, N_geom);

    uint sflags = has_g ? spc.bda_sirius_globals[0].flags : 0u;
    bool outdoor = (sflags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u;
    bool small_studio = (sflags & SIRIUS_FLAG_SMALL_STUDIO) != 0u;
    GpuLightEnvHeader32 lh = ((GpuLightEnvHeader32*)(spc.bda_camera + 96ULL))[0];
    float3 sun = normalize(float3(spc.sun_x, spc.sun_y, spc.sun_z));
    float3 sun_rad = float3(5.85f, 4.45f, 2.75f) * ((lh.sun_intensity > 0.001f) ? lh.sun_intensity : 1.0f);

    uint64_t ext_bda = has_g ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    float3 ro = P + N_geom * (0.025f + 0.001f * curr_z);

#ifdef USE_HW_RAY_QUERY
    float3 refl = sanitize_spec(trace_specular_ray_rt(ro, R, sun, sun_rad, outdoor, lh.sky_mode, small_studio));
#else
    float3 refl = sanitize_spec(trace_specular_ssr(ro, R, sun, outdoor, lh.sky_mode, ext, float(vp_x), float(vp_y), float(vp_w), float(vp_h)));
#endif

    // Temporal EMA reprojection against spec_img[0] (prior frame denoised output)
    if ((spc.flags & 4u) != 0u && spc.src_img_slot < 64u && ext_bda != 0ULL) {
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
                dot(pn, N_geom) < 0.88f || abs(pz - curr_z) / max(curr_z, 0.1f) > 0.10f) {
                valid_prev = false;
            }
        }
        if (valid_prev) {
            float4 prev_s = g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][prev_hp];
            if (prev_s.a > 0.01f) {
                float blend = lerp(0.24f, 0.09f, saturate(roughness / 0.65f));
                refl = lerp(sanitize_spec(prev_s.rgb), refl, blend);
            }
        }
    }

    // Store (1.0 - roughness) in alpha > 0 so bilateral denoiser adapts kernel width to roughness!
    g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(refl, max(1.0f - roughness, 0.05f));
}

// Roughness-adaptive 5x5 bilateral reflection denoiser (sharp mirrors, smooth glossy lobes)
[shader("compute")]
[numthreads(8, 8, 1)]
void cs_specular_denoise(uint3 tid : SV_DispatchThreadID) {
    uint hw = spc.half_wh_packed & 0xFFFFu;
    uint hh = spc.half_wh_packed >> 16u;
    if (tid.x >= hw || tid.y >= hh || spc.src_img_slot >= 64u || spc.dst_img_slot >= 64u) return;

    float4 cv = g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][int2(tid.xy)];
    if (cv.a <= 0.01f) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }

    float rough = saturate(1.0f - cv.a);
    // Pure mirrors (roughness < 0.07) bypass spatial blur to preserve razor-sharp mirror reflections
    if (rough < 0.07f) {
        g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(sanitize_spec(cv.rgb), cv.a);
        return;
    }

    uint idx = tid.y * hw + tid.x;
    uint64_t ext_bda = (spc.bda_sirius_globals != nullptr) ? spc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    uint64_t gb_bda = (ext_bda != 0ULL) ? ext[0].bda_half_gbuf_curr : 0ULL;
    uint* gb = (uint*)gb_bda;
    float3 cn = float3(0.0f, 1.0f, 0.0f); float cz = 1.0f;
    bool has_gb = (gb_bda != 0ULL) && unpack_half_gbuf_u32(gb[idx], cn, cz);

    int rad = (rough > 0.28f) ? 2 : 1;
    float3 c_rgb = sanitize_spec(cv.rgb);
    float  c_lum = dot(c_rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float3 sum_rgb = c_rgb;
    float  sum_w   = 1.0f;

    for (int dy = -rad; dy <= rad; ++dy) {
        for (int dx = -rad; dx <= rad; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(tid.x) + dx, 0, int(hw) - 1);
            int ny = clamp(int(tid.y) + dy, 0, int(hh) - 1);
            float4 tv = g_storage_images[NonUniformResourceIndex(spc.src_img_slot)][int2(nx, ny)];
            if (tv.a <= 0.01f) continue;
            float gw = 1.0f;
            if (has_gb) {
                float3 tn; float tz;
                if (!unpack_half_gbuf_u32(gb[uint(ny) * hw + uint(nx)], tn, tz)) continue;
                gw = pow(max(dot(cn, tn), 0.0f), 48.0f) * exp(-min(abs(cz - tz) / (0.08f * cz + 0.04f), 16.0f));
            }
            float3 t_rgb = sanitize_spec(tv.rgb);
            float t_lum = dot(t_rgb, float3(0.2126f, 0.7152f, 0.0722f));
            float wl = exp(-min(abs(c_lum - t_lum) / (max(c_lum * 0.8f, 0.15f) + rough * 1.5f), 16.0f));
            float wr = exp(-abs(cv.a - tv.a) * 8.0f);
            float ks = exp(-float(dx * dx + dy * dy) / max(0.8f + rough * 6.0f, 0.8f));
            float w  = ks * gw * wl * wr;
            sum_rgb += t_rgb * w;
            sum_w   += w;
        }
    }

    g_storage_images[NonUniformResourceIndex(spc.dst_img_slot)][int2(tid.xy)] = float4(sanitize_spec(sum_rgb / max(sum_w, 1e-5f)), cv.a);
}
