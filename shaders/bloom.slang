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
    c = min(c, float3(24.0f, 24.0f, 24.0f));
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

float3 texel(float2 uv) {
    return g_bindless_textures[tpc.src_tex_slot].SampleLevel(g_bindless_samplers[0], uv, 0.0f).rgb;
}

float3 sample_src(float2 uv, float2 uv_min, float2 uv_max) {
    float3 c = texel(clamp(uv, uv_min, uv_max));
    float s = c.r + c.g + c.b;
    if (!(abs(s) <= 3.402823466e38f)) return float3(0.0f, 0.0f, 0.0f);
    return max(c, float3(0.0f, 0.0f, 0.0f));
}

[shader("fragment")]
float4 fs_bloom_down(BloomVSOut input) : SV_Target0 {
    if (tpc.src_tex_slot >= 4096u) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float src_w = max(float(tpc.src_wh_packed & 0xFFFFu), 1.0f);
    float src_h = max(float((tpc.src_wh_packed >> 16u) & 0xFFFFu), 1.0f);
    float2 tx = float2(1.0f / src_w, 1.0f / src_h);

    // Pixels are about two source texels apart, so a 2x2 quad shares the outer taps.
    int2   odd    = int2(input.sv_pos.xy) & 1;
    float2 across = float2(1 - odd * 2);
    float2 away   = -2.0f * across * tx;
    float2 uv = input.uv;

    if (tpc.pass_idx != 0u) {
        // The first pass leaves finite, nonnegative color, and the sampler clamps at the edge.
        float3 e = texel(uv);
        float3 d = texel(uv + float2(away.x, 0.0f));
        float3 b = texel(uv + float2(0.0f, away.y));
        float3 a = texel(uv + away);
        float3 inner = texel(uv + float2(-tx.x, tx.y)) + texel(uv + tx) + texel(uv - tx) + texel(uv + float2(tx.x, -tx.y));
        float3 f = e + ddx_fine(e) * across.x;
        float3 c = b + ddx_fine(b) * across.x;
        float3 h = e + ddy_fine(e) * across.y;
        float3 g = d + ddy_fine(d) * across.y;
        float3 i = f + ddy_fine(f) * across.y;
        return float4(max((e + inner) * 0.125f + (a + c + g + i) * 0.03125f + (b + d + f + h) * 0.0625f, float3(0.0f, 0.0f, 0.0f)), 1.0f);
    }

    float vp_x = float(tpc.vp_xy_packed & 0xFFFFu);
    float vp_y = float((tpc.vp_xy_packed >> 16u) & 0xFFFFu);
    float vp_w = max(float(tpc.vp_wh_packed & 0xFFFFu), 1.0f);
    float vp_h = max(float((tpc.vp_wh_packed >> 16u) & 0xFFFFu), 1.0f);
    float2 px_src = uv * float2(src_w, src_h);
    bool   outside = px_src.x < vp_x || px_src.x >= vp_x + vp_w || px_src.y < vp_y || px_src.y >= vp_y + vp_h;
    float2 uv_min = float2((vp_x + 0.5f) / src_w, (vp_y + 0.5f) / src_h);
    float2 uv_max = float2((vp_x + vp_w - 0.5f) / src_w, (vp_y + vp_h - 0.5f) / src_h);
    float  threshold = max(tpc.param0, 0.1f), knee = max(tpc.param1, 0.05f);

    float3 e = prefilter_bloom(sample_src(uv, uv_min, uv_max), threshold, knee);
    float3 d = prefilter_bloom(sample_src(uv + float2(away.x, 0.0f), uv_min, uv_max), threshold, knee);
    float3 b = prefilter_bloom(sample_src(uv + float2(0.0f, away.y), uv_min, uv_max), threshold, knee);
    float3 a = prefilter_bloom(sample_src(uv + away, uv_min, uv_max), threshold, knee);
    float3 f = e + ddx_fine(e) * across.x;
    float3 c = b + ddx_fine(b) * across.x;
    float3 h = e + ddy_fine(e) * across.y;
    float3 g = d + ddy_fine(d) * across.y;
    float3 i = f + ddy_fine(f) * across.y;
    if (outside) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float3 inner = prefilter_bloom(sample_src(uv + float2(-tx.x,  tx.y), uv_min, uv_max), threshold, knee)
                 + prefilter_bloom(sample_src(uv + float2( tx.x,  tx.y), uv_min, uv_max), threshold, knee)
                 + prefilter_bloom(sample_src(uv + float2(-tx.x, -tx.y), uv_min, uv_max), threshold, knee)
                 + prefilter_bloom(sample_src(uv + float2( tx.x, -tx.y), uv_min, uv_max), threshold, knee);
    // Karis average over 5 overlapping 2x2 sub-quads eliminates specular fireflies
    float3 g0 = (a + b + d + e) * 0.25f;
    float3 g1 = (b + c + e + f) * 0.25f;
    float3 g2 = (d + e + g + h) * 0.25f;
    float3 g3 = (e + f + h + i) * 0.25f;
    float3 g4 = inner * 0.25f;
    float w0 = karis_weight(g0) * 0.125f;
    float w1 = karis_weight(g1) * 0.125f;
    float w2 = karis_weight(g2) * 0.125f;
    float w3 = karis_weight(g3) * 0.125f;
    float w4 = karis_weight(g4) * 0.500f;
    float3 out_c = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / max(w0 + w1 + w2 + w3 + w4, 1e-5f);
    return float4(max(out_c, float3(0.0f, 0.0f, 0.0f)), 1.0f);
}

[shader("fragment")]
float4 fs_bloom_up(BloomVSOut input) : SV_Target0 {
    if (tpc.src_tex_slot >= 4096u) return float4(0.0f, 0.0f, 0.0f, 1.0f);

    float src_w = max(float(tpc.src_wh_packed & 0xFFFFu), 1.0f);
    float src_h = max(float((tpc.src_wh_packed >> 16u) & 0xFFFFu), 1.0f);
    float2 tx = float2(1.0f / src_w, 1.0f / src_h);
    // The 3x3 tent of bilinear taps weighs 4x4 texels, which four taps cover.
    float2 pos = input.uv * float2(src_w, src_h) - 0.5f;
    float2 f   = frac(pos);
    float2 w1  = 0.25f + 0.5f * f;
    float2 w0  = 1.0f - w1;
    float2 p0  = (floor(pos) - 0.5f + (2.0f - f) / (3.0f - 2.0f * f)) * tx;
    float2 p1  = (floor(pos) + 1.5f + f / (1.0f + 2.0f * f)) * tx;
    float3 tent = (texel(p0) * w0.x + texel(float2(p1.x, p0.y)) * w1.x) * w0.y
                + (texel(float2(p0.x, p1.y)) * w0.x + texel(p1) * w1.x) * w1.y;
    return float4(tent, 1.0f);
}
