// SiriusGI: 4-Pass Spatiotemporal Variance-Guided Bilateral À-Trous SVGF Denoiser.
// - Pass 0 (temporal): reads SiriusReservoir32, motion-reprojects prior gi_img[0] RGB + 8B moments
//   with half_gbuf disocclusion reset and luminance-reactive alpha, computes spatial variance boost for
//   young pixels, and writes temporally-stabilized RGB + variance into gi_img[1] (RGBA16F).
// - Passes 1..3 (step=1, 2, 4): ping-pong variance-guided À-Trous filter (gi[1]->gi[0]->gi[1]->gi[0]).

#include "scene_common.slang"

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

[[vk::binding(4, 0)]]
[[vk::image_format("rgba16f")]]
RWTexture2D<float4> g_storage_images[];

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

struct SiriusDenoisePush64 {
    SiriusReservoir32* bda_res_curr;
    uint2*             bda_moments_curr;
    uint2*             bda_moments_prev;
    SiriusGlobalsGPU*  bda_sirius_globals;
    uint               half_w;
    uint               half_h;
    uint               frame_index;
    uint               src_img_slot;
    uint               dst_img_slot;
    uint               step_size;
    uint               pass_idx;
    uint               flags;
};

[[vk::push_constant]]
ConstantBuffer<SiriusDenoisePush64> dpc;

float3 sanitize_rgb(float3 c) {
    float3 r = float3(
        (isnan(c.x) || isinf(c.x)) ? 0.0f : max(c.x, 0.0f),
        (isnan(c.y) || isinf(c.y)) ? 0.0f : max(c.y, 0.0f),
        (isnan(c.z) || isinf(c.z)) ? 0.0f : max(c.z, 0.0f)
    );
    float lum = dot(r, float3(0.2126f, 0.7152f, 0.0722f));
    if (lum > 64.0f) r *= (64.0f / lum);
    return r;
}

// pow(max(d, 0), 32), the weight of two normals.
float normal_weight(float d) {
    d = max(d, 0.0f);
    d *= d; d *= d; d *= d; d *= d;
    return d * d;
}

uint2 pack_moment8(float4 m) {
    uint x0 = f32tof16(clamp(m.x, 0.0f, 65000.0f)) & 0xFFFFu;
    uint x1 = f32tof16(clamp(m.y, 0.0f, 65000.0f)) & 0xFFFFu;
    uint y0 = f32tof16(clamp(m.z, 0.0f, 65000.0f)) & 0xFFFFu;
    uint y1 = f32tof16(clamp(m.w, 0.0f, 65000.0f)) & 0xFFFFu;
    return uint2(x0 | (x1 << 16u), y0 | (y1 << 16u));
}

float4 unpack_moment8(uint2 p) {
    return float4(
        f16tof32(p.x & 0xFFFFu),
        f16tof32((p.x >> 16u) & 0xFFFFu),
        f16tof32(p.y & 0xFFFFu),
        f16tof32((p.y >> 16u) & 0xFFFFu)
    );
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_denoise(uint3 tid : SV_DispatchThreadID) {
    if (tid.x >= dpc.half_w || tid.y >= dpc.half_h || dpc.dst_img_slot >= 64u) return;
    uint idx = tid.y * dpc.half_w + tid.x;

    bool has_g = (dpc.bda_sirius_globals != nullptr);
    uint64_t ext_bda = has_g ? dpc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);
    uint64_t gb_bda = has_ext ? ext[0].bda_half_gbuf_curr : 0ULL;
    uint* gb_curr = (uint*)gb_bda;

    float3 c_n = float3(0.0f, 1.0f, 0.0f);
    float  c_z = 1.0f;
    bool   has_cgb = false;
    if (gb_bda != 0ULL) {
        has_cgb = unpack_half_gbuf_u32(gb_curr[idx], c_n, c_z);
    }

    static const float K3[3] = { 0.25f, 0.5f, 0.25f };
    int step = int(max(dpc.step_size, 1u));

    if (dpc.pass_idx == 0u) {
        if (dpc.bda_res_curr == nullptr) return;
        SiriusReservoir32 center = dpc.bda_res_curr[idx];
        uint c_m = center.m_and_flags & 0xFFFFu;
        if (c_m == 0u) {
            if (dpc.bda_moments_curr != nullptr) dpc.bda_moments_curr[idx] = uint2(0u, 0u);
            g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
            return;
        }
        if (!has_cgb) {
            c_n = clarberg_decode_vis(float2(float(center.normal_oct_packed & 0xFFFFu), float(center.normal_oct_packed >> 16u)) * (1.0f / 65535.0f));
            c_z = max(center.hit_dist, 0.05f);
        }

        float3 c_rad = sanitize_rgb(unpack_rgb9e5_vis(center.radiance_rgb9e5) * center.weight_W);
        float  c_lum = dot(c_rad, float3(0.2126f, 0.7152f, 0.0722f));

        // Motion-reprojected temporal RGB + moments with half_gbuf normal/depth disocclusion reset
        float4 mom = float4(c_lum, c_lum * c_lum, 1.0f, 0.25f);
        float3 accum_rgb = c_rad;
        if (dpc.bda_moments_prev != nullptr && dpc.frame_index > 0u) {
            int2 prev_hp = int2(int(tid.x), int(tid.y));
            bool valid_prev = true;
            if (has_ext && has_g) {
              if (ext[0].motion_tex_slot < 4096u) {
                uint vp_x = dpc.bda_sirius_globals[0].pad.y & 0xFFFFu;
                uint vp_y = (dpc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu;
                uint vp_w = max(dpc.bda_sirius_globals[0].pad.z & 0xFFFFu, 1u);
                uint vp_h = max((dpc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu, 1u);
                float2 vp_uv = (float2(float(tid.x * 2u) + 0.5f, float(tid.y * 2u) + 0.5f)) / float2(float(vp_w), float(vp_h));
                float2 fb_uv = (float2(float(vp_x + tid.x * 2u) + 0.5f, float(vp_y + tid.y * 2u) + 0.5f))
                             / float2(max(float(dpc.half_w * 2u), 1.0f), max(float(dpc.half_h * 2u), 1.0f));
                float2 vel = g_bindless_textures[NonUniformResourceIndex(ext[0].motion_tex_slot)]
                    .SampleLevel(g_bindless_samplers[2], saturate(fb_uv), 0.0f).rg;
                float2 prev_uv = vp_uv - vel;
                if (!(prev_uv.x >= 0.0f && prev_uv.x < 1.0f && prev_uv.y >= 0.0f && prev_uv.y < 1.0f)) {
                    valid_prev = false;
                } else {
                    prev_hp = clamp(int2(int(prev_uv.x * float(vp_w) * 0.5f), int(prev_uv.y * float(vp_h) * 0.5f)),
                                    int2(0, 0), int2(int(dpc.half_w) - 1, int(dpc.half_h) - 1));
                }
              }
            }
            if (valid_prev && has_ext) {
              if (ext[0].bda_half_gbuf_prev != 0ULL) {
                float3 pn; float pz;
                uint* gb_prev = (uint*)ext[0].bda_half_gbuf_prev;
                if (!unpack_half_gbuf_u32(gb_prev[uint(prev_hp.y) * dpc.half_w + uint(prev_hp.x)], pn, pz) ||
                    dot(pn, c_n) < 0.85f || abs(pz - c_z) / max(c_z, 0.1f) > 0.12f) {
                    valid_prev = false;
                }
              }
            }
            if (valid_prev) {
                float4 pm = unpack_moment8(dpc.bda_moments_prev[uint(prev_hp.y) * dpc.half_w + uint(prev_hp.x)]);
                if (pm.z >= 0.5f) {
                    // Only a change beyond the noise speeds up the history. Relative to the mean, every dark sample
                    // would count as one, and noisy light would lose energy.
                    float sigma = max(sqrt(max(pm.w, 0.0f)), max(0.05f * pm.x + 0.005f, 1e-4f));
                    float adapt = saturate((abs(c_lum - pm.x) / sigma - 3.0f) * 0.5f) * 0.25f;
                    float hlen = min(pm.z + 1.0f, 20.0f);
                    float alpha = clamp(max(1.0f / hlen, 0.08f) + adapt, 0.08f, 0.35f);
                    float m1 = lerp(pm.x, c_lum, alpha);
                    float m2 = lerp(pm.y, c_lum * c_lum, alpha);
                    mom = float4(m1, m2, hlen, max(m2 - m1 * m1, 0.0f));
                    if (dpc.src_img_slot < 64u) {
                        float4 prev_gi = g_storage_images[NonUniformResourceIndex(dpc.src_img_slot)][prev_hp];
                        if (prev_gi.a > 0.5f) {
                            accum_rgb = lerp(sanitize_rgb(prev_gi.rgb), c_rad, alpha);
                        }
                    }
                }
            }
        }

        // Spatial variance estimate for young disoccluded pixels
        float3 sum_rgb = accum_rgb;
        float  sum_l   = c_lum;
        float  sum_l2  = c_lum * c_lum;
        float  sum_w   = 1.0f;
        float  sigma_l = max(sqrt(max(mom.w, 0.0f)), 0.04f);

        if (mom.z < 4.0f) {
            [unroll]
            for (int dy = -1; dy <= 1; ++dy) {
                [unroll]
                for (int dx = -1; dx <= 1; ++dx) {
                    if (dx == 0 && dy == 0) continue;
                    int nx = clamp(int(tid.x) + dx, 0, int(dpc.half_w) - 1);
                    int ny = clamp(int(tid.y) + dy, 0, int(dpc.half_h) - 1);
                    uint nidx = uint(ny) * dpc.half_w + uint(nx);
                    SiriusReservoir32 tap = dpc.bda_res_curr[nidx];
                    if ((tap.m_and_flags & 0xFFFFu) == 0u) continue;
                    float3 tn; float tz;
                    if (gb_bda != 0ULL) {
                        if (!unpack_half_gbuf_u32(gb_curr[nidx], tn, tz)) continue;
                    } else {
                        tn = clarberg_decode_vis(float2(float(tap.normal_oct_packed & 0xFFFFu), float(tap.normal_oct_packed >> 16u)) * (1.0f / 65535.0f));
                        tz = max(tap.hit_dist, 0.05f);
                    }
                    float3 t_rad = sanitize_rgb(unpack_rgb9e5_vis(tap.radiance_rgb9e5) * tap.weight_W);
                    float  t_lum = dot(t_rad, float3(0.2126f, 0.7152f, 0.0722f));
                    float  wn = normal_weight(dot(c_n, tn));
                    float  wz = exp(-min(abs(c_z - tz) / (0.12f * c_z + 0.05f), 16.0f));
                    float  wl = exp(-min(abs(c_lum - t_lum) / (4.0f * sigma_l + 0.02f), 16.0f));
                    float  w  = K3[dx + 1] * K3[dy + 1] * wn * wz * wl;
                    if (w > 1e-5f) {
                        sum_rgb += t_rad * w;
                        sum_l   += t_lum * w;
                        sum_l2  += (t_lum * t_lum) * w;
                        sum_w   += w;
                    }
                }
            }
        }
        float inv_w = 1.0f / max(sum_w, 1e-5f);
        float3 out_gi = sanitize_rgb(sum_rgb * inv_w);
        float spatial_var = max(sum_l2 * inv_w - (sum_l * inv_w) * (sum_l * inv_w), 0.0f);
        float out_var = (mom.z < 4.0f) ? max(mom.w, spatial_var) : mom.w;
        mom.w = out_var;
        if (dpc.bda_moments_curr != nullptr) dpc.bda_moments_curr[idx] = pack_moment8(mom);
        // The filter compares means of up to 12 frames, whose variance is that much lower than that of a sample.
        float mean_var = out_var / clamp(mom.z, 1.0f, 12.0f);
        g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(out_gi, mean_var);
        return;
    }

    // Passes 1..3 (step = 1, 2, 4): Variance-guided À-Trous edge-stopping filter on gi_img ping-pong
    if (dpc.src_img_slot >= 64u) return;
    float4 c_val = g_storage_images[NonUniformResourceIndex(dpc.src_img_slot)][int2(tid.xy)];
    if (!has_cgb && dot(c_val.rgb, float3(1.0f, 1.0f, 1.0f)) <= 0.0f) {
        g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        return;
    }
    float3 c_rgb = c_val.rgb;
    float  c_var = max(c_val.a, 0.0f);
    float  c_lum = dot(c_rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float  sigma_l = max(sqrt(c_var), 0.025f);

    float3 sum_rgb = c_rgb;
    float  sum_var = c_var;
    float  sum_w   = 1.0f;
    float  sum_w2  = 1.0f;
    float  inv_z = 1.0f / (0.12f * c_z + 0.05f), inv_l = 1.0f / (4.0f * sigma_l + 0.015f);

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(tid.x) + dx * step, 0, int(dpc.half_w) - 1);
            int ny = clamp(int(tid.y) + dy * step, 0, int(dpc.half_h) - 1);
            uint nidx = uint(ny) * dpc.half_w + uint(nx);
            float3 tn = c_n;
            float tz = c_z;
            if (gb_bda != 0ULL) {
                if (!unpack_half_gbuf_u32(gb_curr[nidx], tn, tz)) continue;
            }

            float4 t_val = g_storage_images[NonUniformResourceIndex(dpc.src_img_slot)][int2(nx, ny)];
            float3 t_rgb = t_val.rgb;
            float  t_lum = dot(t_rgb, float3(0.2126f, 0.7152f, 0.0722f));
            float  wn = (gb_bda != 0ULL) ? normal_weight(dot(c_n, tn)) : 1.0f;
            float  dz = (gb_bda != 0ULL) ? min(abs(c_z - tz) * inv_z, 16.0f) : 0.0f;
            float  dl = min(abs(c_lum - t_lum) * inv_l, 16.0f);
            float  w  = K3[dx + 1] * K3[dy + 1] * wn * exp(-dz - dl);
            if (w > 1e-5f) {
                sum_rgb += t_rgb * w;
                sum_var += max(t_val.a, 0.0f) * (w * w);
                sum_w   += w;
                sum_w2  += w * w;
            }
        }
    }

    float inv_w = 1.0f / max(sum_w, 1e-5f);
    float3 out_rgb = sum_rgb * inv_w;
    float out_a = (dpc.pass_idx >= 3u) ? 1.0f : (sum_var / max(sum_w * sum_w, 1e-5f));
    g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(out_rgb, out_a);
}
