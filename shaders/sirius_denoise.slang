// Sirius Phase 3: Spatiotemporal Variance-Guided Bilateral À-Trous GI Denoiser (Vulkan 1.3 Compute).
// Reads half-res SiriusReservoir32 buffer, updates persistent temporal luminance moments (mean, mean^2,
// variance), applies 3x3 edge-stopping bilateral spatial filtering (normal^16 + hit-dist + variance),
// and outputs NaN-free linear HDR indirect GI irradiance to a global bindless RWTexture2D slot.

static const float QUARTER_PI = 0.78539816339744830962f;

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

struct DenoiseMoment16 {
    float mean_lum;
    float mean_lum2;
    float history_len;
    float variance;
};

struct SiriusDenoisePush64 {
    SiriusReservoir32* bda_res_curr;
    DenoiseMoment16*   bda_moments;
    uint               half_w;
    uint               half_h;
    uint               frame_index;
    uint               dst_img_slot;
    uint               step_size;
    uint               flags;
    uint               pad0;
    uint               pad1;
    uint               pad2;
    uint               pad3;
    uint               pad4;
    uint               pad5;
};

[[vk::push_constant]]
ConstantBuffer<SiriusDenoisePush64> dpc;

float3 unpack_rgb9e5_d(uint p) {
    if (p == 0u) return float3(0.0f, 0.0f, 0.0f);
    float scale = exp2(float(int((p >> 27u) & 0x1Fu) - 15 - 9));
    return float3(float(p & 0x1FFu), float((p >> 9u) & 0x1FFu), float((p >> 18u) & 0x1FFu)) * scale;
}

float3 unpack_oct_d(uint p) {
    float2 s = float2(float(p & 0xFFFFu), float(p >> 16u)) * (2.0f / 65535.0f) - 1.0f;
    float u = abs(s.x), v = abs(s.y);
    float sd = 1.0f - (u + v), r = 1.0f - abs(sd);
    float phi = (r > 1e-12f) ? (((v - u) / r + 1.0f) * QUARTER_PI) : 0.0f;
    float z = (sd >= 0.0f) ? (1.0f - r * r) : -(1.0f - r * r);
    float2 xy = float2(cos(phi), sin(phi)) * (r * sqrt(max(0.0f, 2.0f - r * r)));
    return normalize(float3((s.x < 0.0f) ? -xy.x : xy.x, (s.y < 0.0f) ? -xy.y : xy.y, z));
}

float3 sanitize_rgb(float3 c) {
    float3 r = float3(
        (isnan(c.x) || isinf(c.x)) ? 0.0f : max(c.x, 0.0f),
        (isnan(c.y) || isinf(c.y)) ? 0.0f : max(c.y, 0.0f),
        (isnan(c.z) || isinf(c.z)) ? 0.0f : max(c.z, 0.0f)
    );
    return min(r, float3(16.0f, 16.0f, 16.0f));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_sirius_denoise(uint3 tid : SV_DispatchThreadID) {
    if (tid.x >= dpc.half_w || tid.y >= dpc.half_h || dpc.bda_res_curr == nullptr) return;
    uint idx = tid.y * dpc.half_w + tid.x;
    SiriusReservoir32 center = dpc.bda_res_curr[idx];

    float3 c_rad = sanitize_rgb(unpack_rgb9e5_d(center.radiance_rgb9e5) * center.weight_W);
    float  c_lum = dot(c_rad, float3(0.2126f, 0.7152f, 0.0722f));
    uint   c_m   = center.m_and_flags & 0xFFFFu;

    if (c_m == 0u) {
        if (dpc.dst_img_slot < 64u) {
            g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        }
        return;
    }

    float variance = 0.25f;
    if (dpc.bda_moments != nullptr) {
        DenoiseMoment16 mom = (dpc.frame_index == 0u) ? (DenoiseMoment16)0 : dpc.bda_moments[idx];
        mom.history_len = min(mom.history_len + 1.0f, 32.0f);
        float alpha = max(1.0f / mom.history_len, 0.06f);
        mom.mean_lum  = lerp(mom.mean_lum,  c_lum,         alpha);
        mom.mean_lum2 = lerp(mom.mean_lum2, c_lum * c_lum, alpha);
        mom.variance  = max(mom.mean_lum2 - mom.mean_lum * mom.mean_lum, 0.0f);
        dpc.bda_moments[idx] = mom;
        variance = mom.variance;
    }

    float3 c_n = unpack_oct_d(center.normal_oct_packed);
    float  c_z = max(center.hit_dist, 0.05f);
    float  sigma_l = max(sqrt(max(variance, 0.0f)), 0.02f);
    int    step = int(max(dpc.step_size, 1u));

    static const float K3[3] = { 0.25f, 0.5f, 0.25f };
    float3 sum_rgb = c_rad;
    float  sum_w   = 1.0f;

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            int nx = clamp(int(tid.x) + dx * step, 0, int(dpc.half_w) - 1);
            int ny = clamp(int(tid.y) + dy * step, 0, int(dpc.half_h) - 1);
            SiriusReservoir32 tap = dpc.bda_res_curr[uint(ny) * dpc.half_w + uint(nx)];
            if ((tap.m_and_flags & 0xFFFFu) == 0u) continue;

            float3 t_rad = sanitize_rgb(unpack_rgb9e5_d(tap.radiance_rgb9e5) * tap.weight_W);
            float3 t_n   = unpack_oct_d(tap.normal_oct_packed);
            float  nd    = max(dot(c_n, t_n), 0.0f);
            float  wn    = pow(nd, 16.0f);
            float  dz    = abs(c_z - max(tap.hit_dist, 0.05f)) / max(c_z * 0.20f, 0.05f);
            float  wz    = exp(-min(dz, 16.0f));
            float  t_lum = dot(t_rad, float3(0.2126f, 0.7152f, 0.0722f));
            float  dl    = abs(c_lum - t_lum) / (4.0f * sigma_l + 0.01f);
            float  wl    = exp(-min(dl, 16.0f));
            float  kw    = K3[dx + 1] * K3[dy + 1];
            float  w     = kw * wn * wz * wl;
            if (!isnan(w) && !isinf(w) && w > 1e-5f) {
                sum_rgb += t_rad * w;
                sum_w   += w;
            }
        }
    }

    float3 out_gi = sanitize_rgb(sum_rgb / max(sum_w, 1e-5f));
    if (dpc.dst_img_slot < 64u) {
        g_storage_images[NonUniformResourceIndex(dpc.dst_img_slot)][int2(tid.xy)] = float4(out_gi, 1.0f);
    }
}
