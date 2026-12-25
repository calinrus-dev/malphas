// SiriusPost: HDR -> Display Filmic Tonemap Composite
// Consumes TAA-resolved HDR, 270p Volumetric Sun Shafts, 5-Mip Kawase Physical Bloom,
// and 256-Bin Log-Luminance Auto-Exposure with AgX Punchy / ACES / Neutral, R2 Dither, and sRGB guard.

#include "scene_common.slang"

struct AutoExposureTail16 {
    float avg_lum;
    float adapted_ev;
    float exp_mul;
    float initialized;
};

[[vk::push_constant]]
ConstantBuffer<FramePushConstants128> pc;

[[vk::binding(0, 0)]]
Texture2D<uint2> g_vis_buffer;

[[vk::binding(2, 0)]]
Texture2D g_bindless_textures[];

[[vk::binding(3, 0)]]
SamplerState g_bindless_samplers[16];

static const uint TONEMAP_SKY = 1u, TONEMAP_SRGB = 2u;

// Constant over the frame, so the vertex shader reads the host-written tables once instead of once per pixel.
// The exposure history stays in the fragment shader: its barrier covers no earlier stage.
struct TonemapVSOut {
    float4 sv_pos : SV_Position;
    nointerpolation uint4  slots : SLOTS; // hdr, volumetrics, bloom, tonemap mode
    nointerpolation float4 to_uv : TO_UV; // viewport uv = xy * to_uv.xy + to_uv.zw
    nointerpolation uint3  flags_exposure : FLAGS; // flags, address of the exposure history
    nointerpolation float  exposure : EXPOSURE;
};

[shader("vertex")]
TonemapVSOut vs_tonemap(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    TonemapVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
    o.slots = uint4(0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0u);
    o.to_uv = float4(1.0f / float2(max(float(pc.fb_width), 1.0f), max(float(pc.fb_height), 1.0f)), 0.0f, 0.0f);
    o.flags_exposure = uint3(0u, 0u, 0u);
    o.exposure = 1.0f;
    if (pc.bda_sirius_globals != nullptr) {
        uint4 pad = pc.bda_sirius_globals[0].pad;
        float2 vp_wh = max(float2(float(pad.z & 0xFFFFu), float(pad.z >> 16u)), 1.0f);
        o.to_uv = float4(1.0f / vp_wh, -float2(float(pad.y & 0xFFFFu), float(pad.y >> 16u)) / vp_wh);
        if ((pc.bda_sirius_globals[0].flags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u) o.flags_exposure.x |= TONEMAP_SKY;
        FrameExt320* ext = (FrameExt320*)pc.bda_sirius_globals[0].bda_radiance_staging;
        if (ext != nullptr) {
            o.slots.xyz = uint3(ext[0].hdr_tex_slot, ext[0].vol_tex_slot, ext[0].bloom_tex_slot);
            if (ext[0].swap_is_srgb != 0u) o.flags_exposure.x |= TONEMAP_SRGB;
            uint64_t history = ext[0].bda_auto_exposure;
            o.flags_exposure.yz = uint2(uint(history), uint(history >> 32u));
        }
    }
    if (pc.bda_camera != nullptr) {
        GpuLightEnvHeader32 lh = ((GpuLightEnvHeader32*)(uint64_t(pc.bda_camera) + 96ULL))[0];
        if (lh.sky_mode != 0u) o.flags_exposure.x |= TONEMAP_SKY;
        if ((lh.flags & ENV_FLAG_EXPOSURE) != 0u) o.exposure = exp2(-lh.exposure_ev100);
        o.slots.w = lh.tonemap_mode;
    }
    return o;
}

bool is_sel_edge_post(int2 px, uint entity_id) {
    uint n_l = g_vis_buffer.Load(int3(max(px.x - 2, 0), px.y, 0)).x;
    uint n_r = g_vis_buffer.Load(int3(min(px.x + 2, int(pc.fb_width) - 1), px.y, 0)).x;
    uint n_u = g_vis_buffer.Load(int3(px.x, max(px.y - 2, 0), 0)).x;
    uint n_d = g_vis_buffer.Load(int3(px.x, min(px.y + 2, int(pc.fb_height) - 1), 0)).x;
    return (n_l != entity_id) || (n_r != entity_id) || (n_u != entity_id) || (n_d != entity_id);
}

[shader("fragment")]
float4 fs_tonemap(TonemapVSOut input, float4 frag_coord : SV_Position) : SV_Target0 {
    int2 px = int2(frag_coord.xy);
    bool swap_is_srgb = (input.flags_exposure.x & TONEMAP_SRGB) != 0u;
    float2 fb_uv = frag_coord.xy / float2(max(float(pc.fb_width), 1.0f), max(float(pc.fb_height), 1.0f));

    float3 hdr = float3(0.0f, 0.0f, 0.0f);
    if (input.slots.x < 4096u) {
        hdr = g_bindless_textures[input.slots.x].SampleLevel(g_bindless_samplers[0], saturate(fb_uv), 0.0f).rgb;
    }

    uint2 vis = g_vis_buffer.Load(int3(px, 0));
    uint entity_id = vis.x;
    uint material_id = (vis.y >> 22u) & 0x3FFu;
    if (material_id == 0u) material_id = entity_id & VIS_ENTITY_ID_MASK;

    uint selected_id         = pc.pad.x;
    uint show_guides_overlay = pc.pad.y;
    uint vp_origin_x         = pc.pad.z & 0xFFFFu;
    uint vp_bottom_y         = (pc.pad.z >> 16u) & 0xFFFFu;

    // Sirius 4x4 Clarberg guide cell inspection widget (bottom-left of viewport)
    if (show_guides_overlay != 0u && pc.bda_light_guides != 0ULL && vp_bottom_y > 120u) {
        int gx0 = int(vp_origin_x) + 14;
        int gy0 = int(vp_bottom_y) - 110;
        int gsize = 96;
        if (px.x >= gx0 && px.x < gx0 + gsize && px.y >= gy0 && px.y < gy0 + gsize) {
            uint rel_x = uint(px.x - gx0), rel_y = uint(px.y - gy0);
            uint cell_col = min((rel_x * 4u) / uint(gsize), 3u);
            uint cell_row = min((rel_y * 4u) / uint(gsize), 3u);
            float w_norm = 0.05f;
            if (pc.bda_sirius_globals != nullptr) {
                LightGuideCellVis* rb = (LightGuideCellVis*)pc.bda_sirius_globals[0].bda_guide_readback;
                if (rb != nullptr) {
                    LightGuideCellVis icell = rb[0];
                    if ((icell.key & 1ULL) != 0ULL) {
                        w_norm = float(guide_bin_u8(icell, cell_row, cell_col)) * (1.0f / 255.0f);
                    }
                }
            }
            float3 hc = heatmap_sirius(w_norm);
            if (((rel_x * 4u) % uint(gsize)) < 4u || ((rel_y * 4u) % uint(gsize)) < 4u) hc = float3(0.08f, 0.10f, 0.14f);
            if (rel_x < 2u || rel_y < 2u || rel_x >= uint(gsize - 2) || rel_y >= uint(gsize - 2)) hc = float3(0.23f, 0.51f, 0.96f);
            return float4(swap_is_srgb ? srgb_to_linear(hc) : hc, 1.0f);
        }
    }

    // Editor 3D gizmos bypass filmic tonemapping to keep crisp UI axis colors
    if ((entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        uint handle = entity_id & VIS_ENTITY_ID_MASK;
        uint axis = (material_id > 0u) ? (material_id & 3u) : (handle & 3u);
        float3 gcol = (axis == 1u) ? float3(0.95f, 0.26f, 0.26f)
            : (axis == 2u) ? float3(0.22f, 0.86f, 0.42f)
            : (axis == 3u) ? float3(0.26f, 0.56f, 0.98f)
            : float3(0.98f, 0.82f, 0.22f);
        bool active_gizmo = (selected_id != 0u && entity_id == selected_id) || ((entity_id & 0x100u) != 0u);
        if (active_gizmo) {
            bool edge = is_sel_edge_post(px, entity_id);
            gcol = edge ? float3(1.0f, 0.96f, 0.72f) : lerp(gcol, float3(1.0f, 0.96f, 0.85f), 0.30f);
        }
        return float4(swap_is_srgb ? srgb_to_linear(gcol) : gcol, 1.0f);
    }

    float exp_mul = input.exposure;
    uint64_t history = uint64_t(input.flags_exposure.y) | (uint64_t(input.flags_exposure.z) << 32u);
    if (history != 0ULL) {
        AutoExposureTail16 ae_val = ((AutoExposureTail16*)(history + 1024ULL))[0];
        if (ae_val.initialized > 0.5f && !isnan(ae_val.exp_mul) && !isinf(ae_val.exp_mul)) {
            exp_mul *= ae_val.exp_mul;
        }
    }

    // Studio grid background bypasses filmic curve for exact Workbench obsidian chrome match
    float3 col;
    if (entity_id == 0u && (input.flags_exposure.x & TONEMAP_SKY) == 0u) {
        col = saturate(hdr);
    } else {
        float3 lit = max(hdr, float3(0.0f, 0.0f, 0.0f));
        if (input.slots.y < 4096u) {
            float2 vp_uv = saturate(frag_coord.xy * input.to_uv.xy + input.to_uv.zw);
            float4 vol = g_bindless_textures[input.slots.y].SampleLevel(g_bindless_samplers[0], vp_uv, 0.0f);
            if (all(abs(vol) <= 3.402823466e38f)) {
                lit = lit * saturate(vol.a) + max(vol.rgb, float3(0.0f, 0.0f, 0.0f));
            }
        }
        if (input.slots.z < 4096u) {
            float3 bloom = g_bindless_textures[input.slots.z].SampleLevel(g_bindless_samplers[0], saturate(fb_uv), 0.0f).rgb;
            if (all(abs(bloom) <= 3.402823466e38f)) {
                lit += max(bloom, float3(0.0f, 0.0f, 0.0f)) * 0.048f;
            }
        }
        col = apply_tonemap_srgb(lit * exp_mul, input.slots.w);
        // R2 quasi-random dither eliminates 8-bit banding in skies & soft shafts
        float2 r2p = float2(px) + float2(float(pc.frame_index & 63u) * 1.6180339f, float((pc.frame_index * 3u) & 63u) * 1.3247179f);
        float dither = (frac(dot(r2p, float2(0.7548776662f, 0.5698402909f))) - 0.5f) * (1.0f / 255.0f);
        col = saturate(col + float3(dither, dither, dither));
    }

    if (pc.ui_primitive_count > 0u && selected_id != 0u && entity_id == selected_id) {
        bool edge = is_sel_edge_post(px, entity_id);
        col = edge ? float3(0.10f, 0.78f, 0.56f) : lerp(col, float3(0.85f, 1.0f, 0.94f), 0.02f);
    }

    if (swap_is_srgb) {
        col = srgb_to_linear(col);
    }
    return float4(saturate(col), 1.0f);
}
