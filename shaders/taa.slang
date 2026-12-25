// SiriusPost: Full-Res Temporal Anti-Aliasing (3x3 Closest-Depth Velocity Dilation,
// 5-Tap Catmull-Rom History Reprojection, Karis-Weighted YCoCg 3x3 Variance Clipping).

#include "scene_common.slang"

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
    uint4    pad;
};

[[vk::push_constant]]
ConstantBuffer<TaaPostPush128> tpc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

struct TaaVSOut {
    float4 sv_pos : SV_Position;
};

[shader("vertex")]
TaaVSOut vs_taa(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    TaaVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    return o;
}

float3 rgb_to_ycocg(float3 c) {
    float y  = dot(c, float3( 0.25f, 0.50f,  0.25f));
    float co = dot(c, float3( 0.50f, 0.00f, -0.50f));
    float cg = dot(c, float3(-0.25f, 0.50f, -0.25f));
    return float3(y, co, cg);
}

float3 ycocg_to_rgb(float3 ycc) {
    float tmp = ycc.x - ycc.z;
    return float3(tmp + ycc.y, ycc.x + ycc.z, tmp - ycc.y);
}

float3 karis_fwd(float3 c) {
    return c / (1.0f + dot(c, float3(0.2126f, 0.7152f, 0.0722f)));
}

float3 karis_inv(float3 c) {
    float l = dot(max(c, float3(0.0f, 0.0f, 0.0f)), float3(0.2126f, 0.7152f, 0.0722f));
    return max(c, float3(0.0f, 0.0f, 0.0f)) / max(1.0f - l, 0.005f);
}

float3 sanitize_hdr(float3 c) {
    float s = c.r + c.g + c.b;
    if (isnan(s) || isinf(s)) return float3(0.0f, 0.0f, 0.0f);
    return clamp(c, float3(0.0f, 0.0f, 0.0f), float3(65000.0f, 65000.0f, 65000.0f));
}

float3 clip_aabb(float3 aabb_min, float3 aabb_max, float3 center, float3 history) {
    float3 p_clip = 0.5f * (aabb_max + aabb_min);
    float3 e_clip = 0.5f * (aabb_max - aabb_min) + float3(1e-5f, 1e-5f, 1e-5f);
    float3 v_clip = history - p_clip;
    float3 v_unit = v_clip / e_clip;
    float3 a_unit = abs(v_unit);
    float  ma     = max(a_unit.x, max(a_unit.y, a_unit.z));
    if (ma > 1.0f) return p_clip + v_clip / ma;
    return history;
}

float3 sample_catmull_rom_5tap(uint slot, float2 uv, float2 tex_size, float2 inv_tex_size, float2 uv_min, float2 uv_max) {
    float2 sample_pos = uv * tex_size;
    float2 tc1 = floor(sample_pos - 0.5f) + 0.5f;
    float2 f   = sample_pos - tc1;
    float2 f2  = f * f;
    float2 f3  = f2 * f;

    float2 w0 = f2 - 0.5f * (f3 + f);
    float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
    float2 w3 = 0.5f * (f3 - f2);
    float2 w2 = 1.0f - w0 - w1 - w3;

    float2 w12      = w1 + w2;
    float2 offset12 = w2 / max(w12, float2(1e-5f, 1e-5f));

    float2 tc0  = clamp((tc1 - 1.0f) * inv_tex_size, uv_min, uv_max);
    float2 tc3  = clamp((tc1 + 2.0f) * inv_tex_size, uv_min, uv_max);
    float2 tc12 = clamp((tc1 + offset12) * inv_tex_size, uv_min, uv_max);

    // This pass wrote the history, so it is finite and not negative.
    float3 s0 = g_bindless_textures[NonUniformResourceIndex(slot)].SampleLevel(g_bindless_samplers[0], float2(tc12.x, tc0.y),  0.0f).rgb;
    float3 s1 = g_bindless_textures[NonUniformResourceIndex(slot)].SampleLevel(g_bindless_samplers[0], float2(tc0.x,  tc12.y), 0.0f).rgb;
    float3 s2 = g_bindless_textures[NonUniformResourceIndex(slot)].SampleLevel(g_bindless_samplers[0], float2(tc12.x, tc12.y), 0.0f).rgb;
    float3 s3 = g_bindless_textures[NonUniformResourceIndex(slot)].SampleLevel(g_bindless_samplers[0], float2(tc3.x,  tc12.y), 0.0f).rgb;
    float3 s4 = g_bindless_textures[NonUniformResourceIndex(slot)].SampleLevel(g_bindless_samplers[0], float2(tc12.x, tc3.y),  0.0f).rgb;

    float wt0 = w12.x * w0.y;
    float wt1 = w0.x  * w12.y;
    float wt2 = w12.x * w12.y;
    float wt3 = w3.x  * w12.y;
    float wt4 = w12.x * w3.y;
    float wsum = max(wt0 + wt1 + wt2 + wt3 + wt4, 1e-5f);
    return max((s0 * wt0 + s1 * wt1 + s2 * wt2 + s3 * wt3 + s4 * wt4) / wsum, float3(0.0f, 0.0f, 0.0f));
}

float3 load_hdr(int2 px) {
    return sanitize_hdr(g_bindless_textures[NonUniformResourceIndex(tpc.src_tex_slot)].Load(int3(px, 0)).rgb);
}

// YCoCg color and weight of one sample of the clipping box.
float4 clip_sample(float3 s) {
    return float4(rgb_to_ycocg(karis_fwd(s)), 1.0f / (1.0f + max(s.r, max(s.g, s.b))));
}

[shader("fragment")]
float4 fs_taa(TaaVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    if (tpc.src_tex_slot >= 4096u) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    int vp_x = int(tpc.vp_xy_packed & 0xFFFFu);
    int vp_y = int((tpc.vp_xy_packed >> 16u) & 0xFFFFu);
    int vp_w = max(int(tpc.vp_wh_packed & 0xFFFFu), 1);
    int vp_h = max(int((tpc.vp_wh_packed >> 16u) & 0xFFFFu), 1);
    int2 vp_min = int2(vp_x, vp_y);
    int2 vp_max = int2(vp_x + vp_w - 1, vp_y + vp_h - 1);

    // Each pixel loads itself and the three texels that point out of its 2x2 quad. The fine derivatives fetch the
    // other five from the quad, so every lane has to get here before the first pixel returns.
    int2 odd = px & 1;
    int2 away = odd * 2 - 1;
    float2 across = float2(1 - odd * 2);
    float3 curr_hdr = load_hdr(clamp(px, vp_min, vp_max));
    float4 sc = clip_sample(curr_hdr);
    float4 sx = clip_sample(load_hdr(clamp(px + int2(away.x, 0), vp_min, vp_max)));
    float4 sy = clip_sample(load_hdr(clamp(px + int2(0, away.y), vp_min, vp_max)));
    float4 sd = clip_sample(load_hdr(clamp(px + away, vp_min, vp_max)));
    float4 qx = sc + ddx_fine(sc) * across.x;
    float4 box[9] = {
        sc, sx, sy, sd, qx,
        sy + ddx_fine(sy) * across.x, sc + ddy_fine(sc) * across.y,
        sx + ddy_fine(sx) * across.y, qx + ddy_fine(qx) * across.y
    };

    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    bool want_sky = (tpc.flags & 2u) != 0u;
    if (tpc.bda_camera != 0ULL) {
        GpuLightEnvHeader32 lh = ((GpuLightEnvHeader32*)(tpc.bda_camera + 96ULL))[0];
        if (lh.sky_mode != 0u) want_sky = true;
    }

    // Studio background & editor gizmos pass through untouched for razor-sharp UI & grid lines
    if ((vis.x == 0u && !want_sky) || ((vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u)) {
        return float4(curr_hdr, 1.0f);
    }
    if ((tpc.flags & 4u) == 0u || tpc.aux_tex_slot >= 4096u || tpc.motion_tex_slot >= 4096u) {
        return float4(curr_hdr, 1.0f);
    }

    // 3x3 Closest-Depth Velocity Dilation (Vulkan Z in [0, 1], smaller Z = closer to camera)
    int2 best_px = px;
    if (tpc.depth_tex_slot < 4096u) {
        float best_d = 1.1f;
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                int2 sp = clamp(px + int2(dx, dy), vp_min, vp_max);
                float d = g_bindless_textures[NonUniformResourceIndex(tpc.depth_tex_slot)].Load(int3(sp, 0)).x;
                if (d < best_d) { best_d = d; best_px = sp; }
            }
        }
    }

    float2 vel = g_bindless_textures[NonUniformResourceIndex(tpc.motion_tex_slot)].Load(int3(best_px, 0)).xy;
    if (any(isnan(vel)) || any(isinf(vel))) vel = float2(0.0f, 0.0f);

    float2 curr_vp_uv = (frag_coord.xy - float2(float(vp_x), float(vp_y))) / float2(float(vp_w), float(vp_h));
    float2 prev_vp_uv = curr_vp_uv - vel;
    if (prev_vp_uv.x <= 0.001f || prev_vp_uv.x >= 0.999f || prev_vp_uv.y <= 0.001f || prev_vp_uv.y >= 0.999f) {
        return float4(curr_hdr, 1.0f);
    }

    float2 fb_sz     = float2(max(float(tpc.fb_width), 1.0f), max(float(tpc.fb_height), 1.0f));
    float2 inv_fb_sz = 1.0f / fb_sz;
    float2 uv_min    = (float2(float(vp_x), float(vp_y)) + 0.5f) * inv_fb_sz;
    float2 uv_max    = (float2(float(vp_x + vp_w), float(vp_y + vp_h)) - 0.5f) * inv_fb_sz;
    float2 prev_fb_uv = (float2(float(vp_x), float(vp_y)) + prev_vp_uv * float2(float(vp_w), float(vp_h))) * inv_fb_sz;

    float3 hist_hdr = sample_catmull_rom_5tap(tpc.aux_tex_slot, prev_fb_uv, fb_sz, inv_fb_sz, uv_min, uv_max);

    // Karis-Weighted YCoCg 3x3 Variance Clipping
    float3 m1 = float3(0.0f, 0.0f, 0.0f);
    float3 m2 = float3(0.0f, 0.0f, 0.0f);
    float3 c_min = float3(1e6f, 1e6f, 1e6f);
    float3 c_max = float3(-1e6f, -1e6f, -1e6f);
    float  wsum = 0.0f;
    for (uint i = 0u; i < 9u; ++i) {
        float3 s = box[i].xyz;
        float  w = box[i].w;
        m1 += s * w;
        m2 += s * s * w;
        wsum += w;
        c_min = min(c_min, s);
        c_max = max(c_max, s);
    }

    float  inv_w = 1.0f / max(wsum, 1e-5f);
    float3 mu    = m1 * inv_w;
    float3 sigma = sqrt(max(m2 * inv_w - mu * mu, float3(0.0f, 0.0f, 0.0f)));
    float  gamma = 1.15f;
    float3 box_min = max(c_min, mu - sigma * gamma);
    float3 box_max = min(c_max, mu + sigma * gamma);

    float3 hist_ycc = rgb_to_ycocg(karis_fwd(hist_hdr));
    float3 clipped_ycc = clip_aabb(box_min, box_max, mu, hist_ycc);

    float vel_px = length(vel * float2(float(vp_w), float(vp_h)));
    float alpha  = clamp(0.08f + vel_px * 0.035f, 0.08f, 0.24f);
    float3 out_ycc = lerp(clipped_ycc, sc.xyz, alpha);
    float3 out_hdr = sanitize_hdr(karis_inv(max(ycocg_to_rgb(out_ycc), float3(0.0f, 0.0f, 0.0f))));
    return float4(out_hdr, 1.0f);
}
