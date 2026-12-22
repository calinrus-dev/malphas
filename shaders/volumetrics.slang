// SiriusPost: Quarter-Res (270p @ 1080p) Volumetric Sun Shafts.
// 8-step blue-noise jittered ray-march + Henyey-Greenstein phase (g = 0.72) +
// Tier-1 HW RayQuery / Tier-0 SDF Clipmap visibility + motion-reprojected temporal EMA.

#include "scene_common.slang"
#include "sdf_distance.slang"
#include "lut_bank.slang"

struct SdfClipmapHeaderVol {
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

struct TaaPostPush128 {
    uint64_t bda_camera;
    uint64_t bda_sirius_globals;
    uint64_t bda_auto_exposure;
    uint64_t bda_sdf_clipmap;
    uint     vp_xy_packed;
    uint     vp_wh_packed;
    uint     dst_wh_packed;
    uint     src_wh_packed;
    uint     src_tex_slot;
    uint     aux_tex_slot;
    uint     motion_tex_slot;
    uint     depth_tex_slot;
    uint     dst_img_slot;
    uint     frame_index;
    uint     fb_width;
    uint     fb_height;
    uint     flags;
    uint     pass_idx;
    float    sun_x;
    float    sun_y;
    float    sun_z;
    float    dt_seconds;
    float    param0;
    float    param1;
    GpuInstanceMeta* bda_inst_meta;
    uint64_t bda_mesh_assets;
};

[[vk::push_constant]]
ConstantBuffer<TaaPostPush128> tpc;

#include "alpha_mask.slang"

[[vk::binding(4, 0)]]
[[vk::image_format("rgba16f")]]
RWTexture2D<float4> g_storage_images[];

#ifdef USE_HW_RAY_QUERY
[[vk::binding(5, 0)]]
RaytracingAccelerationStructure g_tlas;
#endif

float ign_vol(float2 p, uint frame_idx) {
    float2 q = p + float2(float(frame_idx & 63u) * 5.588238f, float((frame_idx * 11u) & 63u) * 5.588238f);
    return frac(52.9829189f * frac(dot(q, float2(0.06711056f, 0.00583715f))));
}

float henyey_greenstein(float cos_theta, float g) {
    float g2 = g * g;
    float denom = max(1.0f + g2 - 2.0f * g * cos_theta, 0.04f);
    return min((1.0f - g2) / (4.0f * PI * denom * sqrt(denom)), 1.6f);
}

#ifndef USE_HW_RAY_QUERY
float sample_sdf_vol(uint64_t bda_sdf, float3 p) {
    if (bda_sdf == 0ULL) return 100.0f;
    SdfClipmapHeaderVol* hdr = (SdfClipmapHeaderVol*)bda_sdf;
    uint dim = hdr[0].dim;
    uint cc  = hdr[0].cascade_count;
    if (hdr[0].flags == 0u || dim == 0u || cc == 0u) return 100.0f;
    float half_n = float(dim) * 0.5f;
    uint* words = (uint*)(bda_sdf + 64ULL);
    uint c_stride = dim * dim * dim;
    for (uint c = 0u; c < cc; ++c) {
        float vsz = hdr[0].base_voxel_size * exp2(float(c));
        float3 g = (p - hdr[0].origin) / vsz + float3(half_n, half_n, half_n);
        if (all(g >= float3(0.5f, 0.5f, 0.5f)) && all(g < float3(float(dim) - 0.5f, float(dim) - 0.5f, float(dim) - 0.5f))) {
            uint3 ci = uint3(g);
            uint idx = c * c_stride + (ci.z * dim + ci.y) * dim + ci.x;
            float sn = sdf_decode_snorm8(words[idx >> 2u], idx & 3u);
            return sn * (hdr[0].range_voxels * vsz);
        }
    }
    return 100.0f;
}
#endif

float trace_vol_sun_vis(float3 p, float3 sun_dir) {
#ifdef USE_HW_RAY_QUERY
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> rq;
    RayDesc ray;
    ray.Origin    = p;
    ray.Direction = sun_dir;
    ray.TMin      = 0.08f;
    ray.TMax      = 96.0f;
    rq.TraceRayInline(g_tlas, 0u, 0xFFu, ray);
    commit_masked_hits(rq, tpc.bda_inst_meta, tpc.bda_mesh_assets, (SiriusGlobalsGPU*)tpc.bda_sirius_globals);
    return (rq.CommittedStatus() == COMMITTED_NOTHING) ? 1.0f : 0.0f;
#else
    if (tpc.bda_sdf_clipmap == 0ULL) return 1.0f;
    float t = 0.25f;
    for (uint s = 0u; s < 12u; ++s) {
        float d = sample_sdf_vol(tpc.bda_sdf_clipmap, p + sun_dir * t);
        if (d < 0.08f) return 0.0f;
        t += max(d, 0.35f);
        if (t > 48.0f) break;
    }
    return 1.0f;
#endif
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_volumetrics(uint3 tid : SV_DispatchThreadID) {
    uint vol_w = max(tpc.dst_wh_packed & 0xFFFFu, 1u);
    uint vol_h = max((tpc.dst_wh_packed >> 16u) & 0xFFFFu, 1u);
    if (tid.x >= vol_w || tid.y >= vol_h || tpc.dst_img_slot >= 64u) return;

    GpuLightEnvHeader32 lh = load_light_environment(tpc.bda_camera);
    float3 cam_pos = float3(0.0f, 0.0f, 0.0f);
    if (tpc.bda_camera != 0ULL) {
        CameraData* cam = (CameraData*)tpc.bda_camera;
        cam_pos = cam[0].cam_local_m;
    }

    bool outdoor = (tpc.flags & 2u) != 0u;
    bool active  = outdoor || (lh.sky_mode != 0u) || (lh.fog_density > 1e-5f);
    if (!active || tpc.bda_sirius_globals == 0ULL) {
        g_storage_images[NonUniformResourceIndex(tpc.dst_img_slot)][tid.xy] = float4(0.0f, 0.0f, 0.0f, 1.0f);
        return;
    }

    SiriusGlobalsGPU* sg = (SiriusGlobalsGPU*)tpc.bda_sirius_globals;
    uint64_t ext_bda = sg[0].bda_radiance_staging;
    if (ext_bda == 0ULL) {
        g_storage_images[NonUniformResourceIndex(tpc.dst_img_slot)][tid.xy] = float4(0.0f, 0.0f, 0.0f, 1.0f);
        return;
    }
    FrameExt320* ext = (FrameExt320*)ext_bda;

    float2 vp_uv = (float2(float(tid.x), float(tid.y)) + 0.5f) / float2(float(vol_w), float(vol_h));
    float3 rd    = unproject_camera_ray(ext[0].inv_unjit_view_proj, vp_uv);

    // Conservative 2x2 max depth from HalfGBuf (sky rays march up to 38 m)
    float max_dist = 38.0f;
    if (ext[0].bda_half_gbuf_curr != 0ULL && ext[0].half_w > 0u && ext[0].half_h > 0u) {
        uint* hg = (uint*)ext[0].bda_half_gbuf_curr;
        uint hx0 = min(tid.x * 2u, ext[0].half_w - 1u);
        uint hy0 = min(tid.y * 2u, ext[0].half_h - 1u);
        float d_max = 0.0f;
        bool any_sky = false;
        for (uint oy = 0u; oy < 2u; ++oy) {
            for (uint ox = 0u; ox < 2u; ++ox) {
                uint hx = min(hx0 + ox, ext[0].half_w - 1u);
                uint hy = min(hy0 + oy, ext[0].half_h - 1u);
                float3 n_tmp; float d_tmp;
                if (unpack_half_gbuf_u32(hg[hy * ext[0].half_w + hx], n_tmp, d_tmp)) {
                    d_max = max(d_max, d_tmp);
                } else {
                    any_sky = true;
                }
            }
        }
        if (!any_sky && d_max > 0.01f) {
            max_dist = min(d_max, 38.0f);
        }
    }

    float3 sun_dir   = normalize(float3(tpc.sun_x, tpc.sun_y, tpc.sun_z));
    float3 sun_col   = float3(1.15f, 0.90f, 0.62f) * lh.sun_intensity;
    float  base_den  = (lh.fog_density > 1e-5f) ? clamp(lh.fog_density, 0.001f, 0.08f) : max(tpc.param0, 0.0038f);
    float  phase     = henyey_greenstein(dot(rd, sun_dir), clamp(tpc.param1, 0.2f, 0.88f));

    const uint STEPS = 8u;
    float t_start  = 0.65f;
    float march_len = max(max_dist - t_start, 0.0f);
    float step_len  = march_len / float(STEPS);
    float jitter    = lut_stbn_scalar(ext_bda, tid.xy, tpc.frame_index, 2u, ign_vol(float2(tid.xy), tpc.frame_index));
    float vol_time  = float(tpc.frame_index) * max(tpc.dt_seconds, 0.004f);

    float3 inscatter = float3(0.0f, 0.0f, 0.0f);
    float  trans     = 1.0f;
    if (step_len > 0.02f && sun_dir.y > 0.02f) {
        for (uint i = 0u; i < STEPS; ++i) {
            float t = t_start + (float(i) + jitter) * step_len;
            float3 ps = cam_pos + rd * t;
            float h_atten = exp(-max(ps.y + 2.0f, 0.0f) * 0.035f);
            float cw_mod  = lut_curl_worley_density(ext_bda, ps, vol_time);
            float sigma_t = base_den * h_atten * cw_mod;
            float vis = trace_vol_sun_vis(ps, sun_dir);
            float3 scatter = sun_col * (vis * phase * sigma_t * step_len);
            inscatter += trans * scatter;
            trans *= exp(-sigma_t * step_len);
        }
    }
    // Cap volumetric inscatter so sunlit haze stays delicate and photographic
    inscatter = min(inscatter, float3(0.45f, 0.40f, 0.35f));

    float4 curr_vol = float4(inscatter, saturate(trans));
    if ((tpc.flags & 4u) != 0u && tpc.src_tex_slot < 4096u && tpc.motion_tex_slot < 4096u) {
        uint vp_x = tpc.vp_xy_packed & 0xFFFFu;
        uint vp_y = (tpc.vp_xy_packed >> 16u) & 0xFFFFu;
        uint vp_w = max(tpc.vp_wh_packed & 0xFFFFu, 1u);
        uint vp_h = max((tpc.vp_wh_packed >> 16u) & 0xFFFFu, 1u);
        int2 fpx = int2(
            int(min(vp_x + uint(vp_uv.x * float(vp_w)), tpc.fb_width - 1u)),
            int(min(vp_y + uint(vp_uv.y * float(vp_h)), tpc.fb_height - 1u))
        );
        float2 vel = g_bindless_textures[NonUniformResourceIndex(tpc.motion_tex_slot)].Load(int3(fpx, 0)).xy;
        if (!any(isnan(vel)) && !any(isinf(vel))) {
            float2 prev_uv = vp_uv - vel;
            if (prev_uv.x > 0.002f && prev_uv.x < 0.998f && prev_uv.y > 0.002f && prev_uv.y < 0.998f) {
                float4 prev_vol = g_bindless_textures[NonUniformResourceIndex(tpc.src_tex_slot)]
                    .SampleLevel(g_bindless_samplers[0], prev_uv, 0.0f);
                if (!any(isnan(prev_vol)) && !any(isinf(prev_vol))) {
                    curr_vol = lerp(prev_vol, curr_vol, 0.14f);
                }
            }
        }
    }

    g_storage_images[NonUniformResourceIndex(tpc.dst_img_slot)][tid.xy] = curr_vol;
}
