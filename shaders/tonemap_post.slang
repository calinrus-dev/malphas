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

struct TonemapVSOut {
    float4 sv_pos : SV_Position;
};

[shader("vertex")]
TonemapVSOut vs_tonemap(uint vid : SV_VertexID) {
    float2 uv = float2((vid << 1u) & 2u, vid & 2u);
    TonemapVSOut o;
    o.sv_pos = float4(uv * 2.0f - 1.0f, 0.0f, 1.0f);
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
    bool has_g = (pc.bda_sirius_globals != nullptr);
    uint64_t ext_bda = has_g ? pc.bda_sirius_globals[0].bda_radiance_staging : 0ULL;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    bool has_ext = (ext_bda != 0ULL);

    float2 fb_uv = frag_coord.xy / float2(max(float(pc.fb_width), 1.0f), max(float(pc.fb_height), 1.0f));
    float2 vp_uv = fb_uv;
    if (has_g) {
        float vp_x = float(pc.bda_sirius_globals[0].pad.y & 0xFFFFu);
        float vp_y = float((pc.bda_sirius_globals[0].pad.y >> 16u) & 0xFFFFu);
        float vp_w = max(float(pc.bda_sirius_globals[0].pad.z & 0xFFFFu), 1.0f);
        float vp_h = max(float((pc.bda_sirius_globals[0].pad.z >> 16u) & 0xFFFFu), 1.0f);
        vp_uv = saturate((frag_coord.xy - float2(vp_x, vp_y)) / float2(vp_w, vp_h));
    }

    float3 hdr = float3(0.0f, 0.0f, 0.0f);
    if (has_ext && ext[0].hdr_tex_slot < 4096u) {
        hdr = g_bindless_textures[NonUniformResourceIndex(ext[0].hdr_tex_slot)]
            .SampleLevel(g_bindless_samplers[0], saturate(fb_uv), 0.0f).rgb;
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
            if (has_g && pc.bda_sirius_globals[0].bda_guide_readback != 0ULL) {
                LightGuideCellVis* rb = (LightGuideCellVis*)pc.bda_sirius_globals[0].bda_guide_readback;
                LightGuideCellVis icell = rb[0];
                if ((icell.key & 1ULL) != 0ULL) {
                    w_norm = float(guide_bin_u8(icell, cell_row, cell_col)) * (1.0f / 255.0f);
                }
            }
            float3 hc = heatmap_sirius(w_norm);
            if (((rel_x * 4u) % uint(gsize)) < 4u || ((rel_y * 4u) % uint(gsize)) < 4u) hc = float3(0.08f, 0.10f, 0.14f);
            if (rel_x < 2u || rel_y < 2u || rel_x >= uint(gsize - 2) || rel_y >= uint(gsize - 2)) hc = float3(0.23f, 0.51f, 0.96f);
            return float4((has_ext && ext[0].swap_is_srgb != 0u) ? srgb_to_linear(hc) : hc, 1.0f);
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
        return float4((has_ext && ext[0].swap_is_srgb != 0u) ? srgb_to_linear(gcol) : gcol, 1.0f);
    }

    GpuLightEnvHeader32 lh = (GpuLightEnvHeader32)0;
    if (pc.bda_camera != nullptr) {
        lh = ((GpuLightEnvHeader32*)(uint64_t(pc.bda_camera) + 96ULL))[0];
    }

    float exp_mul = 1.0f;
    uint64_t ae_bda = has_ext ? ext[0].bda_auto_exposure : 0ULL;
    uint64_t ae_safe = (ae_bda != 0ULL) ? (ae_bda + 1024ULL) : ext_bda;
    if (ae_safe != 0ULL) {
        AutoExposureTail16 ae_val = ((AutoExposureTail16*)ae_safe)[0];
        if (ae_bda != 0ULL && ae_val.initialized > 0.5f && !isnan(ae_val.exp_mul) && !isinf(ae_val.exp_mul)) {
            exp_mul = clamp(ae_val.exp_mul, 0.55f, 2.20f);
        }
    }
    if ((lh.flags & ENV_FLAG_EXPOSURE) != 0u) {
        exp_mul *= exp2(-lh.exposure_ev100);
    }

    // Studio grid background bypasses filmic curve for exact Workbench obsidian chrome match
    bool want_sky = (has_g && ((pc.bda_sirius_globals[0].flags & SIRIUS_FLAG_OUTDOOR_SKY) != 0u)) || (lh.sky_mode != 0u);
    float3 col;
    if (entity_id == 0u && !want_sky) {
        col = saturate(hdr);
    } else {
        float3 lit = max(hdr, float3(0.0f, 0.0f, 0.0f));
        if (has_ext && ext[0].vol_tex_slot < 4096u) {
            float4 vol = g_bindless_textures[NonUniformResourceIndex(ext[0].vol_tex_slot)]
                .SampleLevel(g_bindless_samplers[0], vp_uv, 0.0f);
            if (!any(isnan(vol)) && !any(isinf(vol))) {
                lit = lit * saturate(vol.a) + max(vol.rgb, float3(0.0f, 0.0f, 0.0f));
            }
        }
        if (has_ext && ext[0].bloom_tex_slot < 4096u) {
            float3 bloom = g_bindless_textures[NonUniformResourceIndex(ext[0].bloom_tex_slot)]
                .SampleLevel(g_bindless_samplers[0], saturate(fb_uv), 0.0f).rgb;
            if (!any(isnan(bloom)) && !any(isinf(bloom))) {
                lit += max(bloom, float3(0.0f, 0.0f, 0.0f)) * 0.048f;
            }
        }
        col = apply_tonemap_srgb(lit * exp_mul, lh.tonemap_mode);
        // R2 quasi-random dither eliminates 8-bit banding in skies & soft shafts
        float2 r2p = float2(px) + float2(float(pc.frame_index & 63u) * 1.6180339f, float((pc.frame_index * 3u) & 63u) * 1.3247179f);
        float dither = (frac(dot(r2p, float2(0.7548776662f, 0.5698402909f))) - 0.5f) * (1.0f / 255.0f);
        col = saturate(col + float3(dither, dither, dither));
    }

    if (pc.ui_primitive_count > 0u && selected_id != 0u && entity_id == selected_id) {
        bool edge = is_sel_edge_post(px, entity_id);
        col = edge ? float3(0.10f, 0.78f, 0.56f) : lerp(col, float3(0.85f, 1.0f, 0.94f), 0.02f);
    }

    if (has_ext && ext[0].swap_is_srgb != 0u) {
        col = srgb_to_linear(col);
    }
    return float4(saturate(col), 1.0f);
}
