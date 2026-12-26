// SiriusPost: 256-Bin Log-Luminance Histogram & Trimmed Eye-Adaptation Auto-Exposure.
// Operates on quarter-resolution stride over the resolved HDR image via shared-memory atomics.

#include "scene_common.slang"

struct AutoExposureState {
    uint  hist[256];
    float avg_lum;
    float adapted_ev;
    float exp_mul;
    float initialized;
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
    uint4    pad;
};

[[vk::push_constant]]
ConstantBuffer<TaaPostPush128> tpc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

static const float LOG_LUM_MIN = -12.0f; // about 5 of 255 on screen at EXPOSURE_MAX
static const float LOG_LUM_MAX =  4.0f;
static const float INV_LOG_RANGE = 1.0f / (LOG_LUM_MAX - LOG_LUM_MIN);

static const float EXPOSURE_MIN = 0.25f;
static const float EXPOSURE_MAX = 16.0f;

groupshared uint s_hist[256];

[shader("compute")]
[numthreads(16, 16, 1)]
void cs_exposure_hist(uint3 tid : SV_DispatchThreadID, uint gidx : SV_GroupIndex) {
    s_hist[gidx] = 0u;
    GroupMemoryBarrierWithGroupSync();

    if (tpc.bda_auto_exposure != 0ULL && tpc.src_tex_slot < 4096u) {
        uint vp_x = tpc.vp_xy_packed & 0xFFFFu;
        uint vp_y = (tpc.vp_xy_packed >> 16u) & 0xFFFFu;
        uint vp_w = max(tpc.vp_wh_packed & 0xFFFFu, 1u);
        uint vp_h = max((tpc.vp_wh_packed >> 16u) & 0xFFFFu, 1u);

        uint sx = vp_x + tid.x * 4u + 2u;
        uint sy = vp_y + tid.y * 4u + 2u;
        if (sx < vp_x + vp_w && sy < vp_y + vp_h && sx < tpc.fb_width && sy < tpc.fb_height) {
            bool want_sky = (tpc.flags & 2u) != 0u;
            if (tpc.bda_camera != 0ULL) {
                GpuLightEnvHeader32 lh = ((GpuLightEnvHeader32*)(tpc.bda_camera + 96ULL))[0];
                if (lh.sky_mode != 0u) want_sky = true;
            }
            bool include_px = true;
            if (!want_sky) {
                uint2 vis = g_vis_buffer.Load(int3(int(sx), int(sy), 0));
                if (vis.x == 0u || (vis.x & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) include_px = false;
            }
            if (include_px) {
                float3 hdr = g_bindless_textures[NonUniformResourceIndex(tpc.src_tex_slot)]
                    .Load(int3(int(sx), int(sy), 0)).rgb;
                if (!any(isnan(hdr)) && !any(isinf(hdr))) {
                    float lum = dot(max(hdr, float3(0.0f, 0.0f, 0.0f)), float3(0.2126f, 0.7152f, 0.0722f));
                    uint bin = 0u;
                    if (lum > exp2(LOG_LUM_MIN)) {
                        float t = saturate((log2(lum) - LOG_LUM_MIN) * INV_LOG_RANGE);
                        bin = min(1u + uint(t * 254.0f + 0.5f), 255u);
                    }
                    InterlockedAdd(s_hist[bin], 1u);
                }
            }
        }
    }

    GroupMemoryBarrierWithGroupSync();

    if (tpc.bda_auto_exposure != 0ULL) {
        uint count = s_hist[gidx];
        if (count > 0u) {
            AutoExposureState* ae = (AutoExposureState*)tpc.bda_auto_exposure;
            InterlockedAdd(ae[0].hist[gidx], count);
        }
    }
}

[shader("compute")]
[numthreads(256, 1, 1)]
void cs_exposure_adapt(uint gidx : SV_GroupIndex) {
    if (tpc.bda_auto_exposure == 0ULL) return;
    AutoExposureState* ae = (AutoExposureState*)tpc.bda_auto_exposure;
    uint c = ae[0].hist[gidx];
    ae[0].hist[gidx] = 0u;
    s_hist[gidx] = c;
    GroupMemoryBarrierWithGroupSync();

    if (gidx != 0u) return;

    uint total_nonzero = 0u;
    for (uint b = 1u; b < 256u; ++b) total_nonzero += s_hist[b];

    float target_mul = 1.0f;
    float avg_lum    = 0.25f;
    if (total_nonzero > 16u) {
        bool outdoor = (tpc.flags & 2u) != 0u;
        // Indoor scenes trim top 16% so emissive panels or a sunlit accent wall never crush dark architecture
        uint low_cut  = (total_nonzero * (outdoor ? 10u : 15u)) / 100u;
        uint high_cut = (total_nonzero * (outdoor ? 92u : 84u)) / 100u;
        uint accum = 0u;
        float weighted_log = 0.0f;
        float weight_sum   = 0.0f;
        for (uint b = 1u; b < 256u; ++b) {
            uint n = s_hist[b];
            if (n == 0u) continue;
            uint seg_lo = max(accum, low_cut);
            uint seg_hi = min(accum + n, high_cut);
            accum += n;
            if (seg_hi > seg_lo) {
                float w = float(seg_hi - seg_lo);
                float bin_log = LOG_LUM_MIN + (float(b - 1u) / 254.0f) * (LOG_LUM_MAX - LOG_LUM_MIN);
                weighted_log += bin_log * w;
                weight_sum   += w;
            }
        }
        if (weight_sum > 0.5f) {
            avg_lum = exp2(weighted_log / weight_sum);
            float key = outdoor ? 0.30f : 0.36f;
            // Cover 70 % of the stops up to the key: a dim place stays dimmer than a bright one, but can be seen.
            target_mul = clamp(pow(key / avg_lum, 0.7f), EXPOSURE_MIN, EXPOSURE_MAX);
        }
    }

    float prev_mul = (ae[0].initialized > 0.5f) ? clamp(ae[0].exp_mul, EXPOSURE_MIN, EXPOSURE_MAX) : target_mul;
    float dt       = clamp(tpc.dt_seconds, 0.004f, 0.1f);
    float speed    = (target_mul < prev_mul) ? 3.2f : 1.5f;
    float alpha    = (ae[0].initialized > 0.5f) ? (1.0f - exp(-dt * speed)) : 1.0f;
    float next_mul = lerp(prev_mul, target_mul, alpha);

    ae[0].avg_lum     = avg_lum;
    ae[0].adapted_ev  = -log2(max(next_mul, 1e-4f));
    ae[0].exp_mul     = next_mul;
    ae[0].initialized = 1.0f;
}
