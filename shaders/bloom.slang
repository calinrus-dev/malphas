// SiriusPost: 5-Mip Dual-Filter Kawase / Jimenez 13-Tap Physical Bloom
// Pass 0 downsample applies Karis firefly suppression + soft quadratic knee threshold.
// Upsample passes accumulate additively via 9-tap tent filter (ONE + ONE blend).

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

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

struct BloomVSOut {
    float4 sv_pos : SV_Position;
    float2 uv     : TEXCOORD0;
};

[shader("vertex")]
BloomVSOut vs_bloom(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    BloomVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    o.uv     = uv;
    return o;
}

float3 prefilter_bloom(float3 c, float threshold, float knee) {
    if (any(isnan(c)) || any(isinf(c))) return float3(0.0f, 0.0f, 0.0f);
    c = clamp(c, float3(0.0f, 0.0f, 0.0f), float3(24.0f, 24.0f, 24.0f));
    float br   = max(c.r, max(c.g, c.b));
    float soft = clamp(br - threshold + knee, 0.0f, 2.0f * knee);
    soft = (soft * soft) / max(4.0f * knee + 1e-5f, 1e-5f);
    float contrib = max(soft, br - threshold) / max(br, 1e-5f);
    return c * max(contrib, 0.0f);
}

float karis_weight(float3 c) {
    float l = dot(max(c, float3(0.0f, 0.0f, 0.0f)), float3(0.2126f, 0.7152f, 0.0722f));
    return 1.0f / (1.0f + l);
}

float3 sample_src(float2 uv, float2 uv_min, float2 uv_max) {
    float2 suv = clamp(uv, uv_min, uv_max);
    float3 c = g_bindless_textures[NonUniformResourceIndex(tpc.src_tex_slot)]
        .SampleLevel(g_bindless_samplers[0], suv, 0.0f).rgb;
    if (any(isnan(c)) || any(isinf(c))) return float3(0.0f, 0.0f, 0.0f);
    return max(c, float3(0.0f, 0.0f, 0.0f));
}

[shader("fragment")]
float4 fs_bloom_down(BloomVSOut input) : SV_Target0 {
    if (tpc.src_tex_slot >= 4096u) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float src_w = max(float(tpc.src_wh_packed & 0xFFFFu), 1.0f);
    float src_h = max(float((tpc.src_wh_packed >> 16u) & 0xFFFFu), 1.0f);
    float2 tx = float2(1.0f / src_w, 1.0f / src_h);

    float2 uv_min = tx * 0.5f;
    float2 uv_max = float2(1.0f, 1.0f) - tx * 0.5f;
    if (tpc.pass_idx == 0u) {
        float vp_x = float(tpc.vp_xy_packed & 0xFFFFu);
        float vp_y = float((tpc.vp_xy_packed >> 16u) & 0xFFFFu);
        float vp_w = max(float(tpc.vp_wh_packed & 0xFFFFu), 1.0f);
        float vp_h = max(float((tpc.vp_wh_packed >> 16u) & 0xFFFFu), 1.0f);
        float2 px_src = input.uv * float2(src_w, src_h);
        if (px_src.x < vp_x || px_src.x >= vp_x + vp_w || px_src.y < vp_y || px_src.y >= vp_y + vp_h) {
            return float4(0.0f, 0.0f, 0.0f, 1.0f);
        }
        uv_min = float2((vp_x + 0.5f) / src_w, (vp_y + 0.5f) / src_h);
        uv_max = float2((vp_x + vp_w - 0.5f) / src_w, (vp_y + vp_h - 0.5f) / src_h);
    }

    float2 uv = input.uv;
    float3 a = sample_src(uv + float2(-2.0f * tx.x,  2.0f * tx.y), uv_min, uv_max);
    float3 b = sample_src(uv + float2( 0.0f,         2.0f * tx.y), uv_min, uv_max);
    float3 c = sample_src(uv + float2( 2.0f * tx.x,  2.0f * tx.y), uv_min, uv_max);

    float3 d = sample_src(uv + float2(-2.0f * tx.x,  0.0f),        uv_min, uv_max);
    float3 e = sample_src(uv,                                      uv_min, uv_max);
    float3 f = sample_src(uv + float2( 2.0f * tx.x,  0.0f),        uv_min, uv_max);

    float3 g = sample_src(uv + float2(-2.0f * tx.x, -2.0f * tx.y), uv_min, uv_max);
    float3 h = sample_src(uv + float2( 0.0f,        -2.0f * tx.y), uv_min, uv_max);
    float3 i = sample_src(uv + float2( 2.0f * tx.x, -2.0f * tx.y), uv_min, uv_max);

    float3 j = sample_src(uv + float2(-tx.x,  tx.y), uv_min, uv_max);
    float3 k = sample_src(uv + float2( tx.x,  tx.y), uv_min, uv_max);
    float3 l = sample_src(uv + float2(-tx.x, -tx.y), uv_min, uv_max);
    float3 m = sample_src(uv + float2( tx.x, -tx.y), uv_min, uv_max);

    float3 out_c;
    if (tpc.pass_idx == 0u) {
        float thr  = max(tpc.param0, 0.1f);
        float knee = max(tpc.param1, 0.05f);
        a = prefilter_bloom(a, thr, knee); b = prefilter_bloom(b, thr, knee); c = prefilter_bloom(c, thr, knee);
        d = prefilter_bloom(d, thr, knee); e = prefilter_bloom(e, thr, knee); f = prefilter_bloom(f, thr, knee);
        g = prefilter_bloom(g, thr, knee); h = prefilter_bloom(h, thr, knee); i = prefilter_bloom(i, thr, knee);
        j = prefilter_bloom(j, thr, knee); k = prefilter_bloom(k, thr, knee);
        l = prefilter_bloom(l, thr, knee); m = prefilter_bloom(m, thr, knee);

        // Karis average over 5 overlapping 2x2 sub-quads eliminates specular fireflies
        float3 g0 = (a + b + d + e) * 0.25f;
        float3 g1 = (b + c + e + f) * 0.25f;
        float3 g2 = (d + e + g + h) * 0.25f;
        float3 g3 = (e + f + h + i) * 0.25f;
        float3 g4 = (j + k + l + m) * 0.25f;

        float w0 = karis_weight(g0) * 0.125f;
        float w1 = karis_weight(g1) * 0.125f;
        float w2 = karis_weight(g2) * 0.125f;
        float w3 = karis_weight(g3) * 0.125f;
        float w4 = karis_weight(g4) * 0.500f;
        out_c = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / max(w0 + w1 + w2 + w3 + w4, 1e-5f);
    } else {
        out_c  = e * 0.125f;
        out_c += (a + c + g + i) * 0.03125f;
        out_c += (b + d + f + h) * 0.0625f;
        out_c += (j + k + l + m) * 0.125f;
    }
    return float4(max(out_c, float3(0.0f, 0.0f, 0.0f)), 1.0f);
}

[shader("fragment")]
float4 fs_bloom_up(BloomVSOut input) : SV_Target0 {
    if (tpc.src_tex_slot >= 4096u) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float src_w = max(float(tpc.src_wh_packed & 0xFFFFu), 1.0f);
    float src_h = max(float((tpc.src_wh_packed >> 16u) & 0xFFFFu), 1.0f);
    float2 tx = float2(1.0f / src_w, 1.0f / src_h);
    float2 uv_min = tx * 0.5f;
    float2 uv_max = float2(1.0f, 1.0f) - tx * 0.5f;
    float2 uv = input.uv;

    float3 a = sample_src(uv + float2(-tx.x,  tx.y), uv_min, uv_max);
    float3 b = sample_src(uv + float2( 0.0f,  tx.y), uv_min, uv_max);
    float3 c = sample_src(uv + float2( tx.x,  tx.y), uv_min, uv_max);
    float3 d = sample_src(uv + float2(-tx.x,  0.0f), uv_min, uv_max);
    float3 e = sample_src(uv,                        uv_min, uv_max);
    float3 f = sample_src(uv + float2( tx.x,  0.0f), uv_min, uv_max);
    float3 g = sample_src(uv + float2(-tx.x, -tx.y), uv_min, uv_max);
    float3 h = sample_src(uv + float2( 0.0f, -tx.y), uv_min, uv_max);
    float3 i = sample_src(uv + float2( tx.x, -tx.y), uv_min, uv_max);

    float3 tent = (e * 4.0f + (b + d + f + h) * 2.0f + (a + c + g + i)) * (1.0f / 16.0f);
    return float4(max(tent, float3(0.0f, 0.0f, 0.0f)), 1.0f);
}
