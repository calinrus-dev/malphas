// Bounced light, sun visibility, occlusion and traced reflections of the half-resolution passes at a full-resolution
// point. The includer declares g_bindless_textures.
void sample_bilateral_half_bundle(
    uint gi_slot, uint spec_slot, FrameExt320* ext, float2 vp_local_xy, float3 N_geom, float cam_z,
    out float4 out_gi, out float2 out_sao, out float out_sao_valid, out float4 out_spec
) {
    out_gi = float4(0.0f, 0.0f, 0.0f, 0.0f);
    out_sao = float2(1.0f, 1.0f);
    out_sao_valid = 0.0f;
    out_spec = float4(0.0f, 0.0f, 0.0f, 0.0f);
    // Separate guards prevent llvmpipe SIMD from speculating on nullable BDA pointers.
    if (ext == nullptr) return;
    uint half_w = ext[0].half_w;
    uint half_h = ext[0].half_h;
    if (half_w == 0u) return;
    if (half_h == 0u) return;

    float2 hf = vp_local_xy * 0.5f - 0.5f;
    int2 h0 = int2(floor(hf));
    float2 fr = saturate(hf - float2(h0));
    uint64_t gb_bda = ext[0].bda_half_gbuf_curr;
    uint64_t sao_bda = ext[0].bda_shadow_ao_scratch;
    int2 h_max = int2(int(half_w), int(half_h)) - 1;
    int pair_x = clamp(h0.x, 0, max(h_max.x - 1, 0));

    float3 gi_sum = float3(0.0f, 0.0f, 0.0f); float gi_w = 0.0f;
    float2 sa_sum = float2(0.0f, 0.0f);       float sa_w = 0.0f;
    float3 sp_sum = float3(0.0f, 0.0f, 0.0f); float sp_w = 0.0f;

    [unroll] for (int dy = 0; dy <= 1; ++dy) {
        // One load reads both taps of a row. Past the sides both are the edge texel.
        uint64_t row = uint64_t(uint(clamp(h0.y + dy, 0, h_max.y)) * half_w + uint(pair_x)) * 4ULL;
        uint2 gb = uint2(0u, 0u), sao = uint2(0u, 0u);
        if (gb_bda != 0ULL) {
            if (half_w >= 2u) {
                gb = *(uint2*)(gb_bda + row);
            } else {
                uint g0 = *(uint*)(gb_bda + row);
                gb = uint2(g0, g0);
            }
        }
        if (sao_bda != 0ULL) {
            if (half_w >= 2u) {
                sao = *(uint2*)(sao_bda + row);
            } else {
                uint s0 = *(uint*)(sao_bda + row);
                sao = uint2(s0, s0);
            }
        }
        if (h0.x < pair_x) { gb = gb.xx; sao = sao.xx; }
        if (h0.x > pair_x) { gb = gb.yy; sao = sao.yy; }
        [unroll] for (int dx = 0; dx <= 1; ++dx) {
            int2 hp = clamp(h0 + int2(dx, dy), int2(0, 0), h_max);
            // Fetched ahead of the weight: behind the continue it costs more than the skipped loads save.
            float4 g = float4(0.0f, 0.0f, 0.0f, 0.0f);
            if (gi_slot < 4096u) g = g_bindless_textures[NonUniformResourceIndex(gi_slot)].Load(int3(hp, 0));
            float bw = ((dx != 0) ? fr.x : (1.0f - fr.x)) * ((dy != 0) ? fr.y : (1.0f - fr.y));
            float gw = 1.0f;
            if (gb_bda != 0ULL) {
                float3 hn; float hz;
                if (!unpack_half_gbuf_u32(gb[dx], hn, hz)) continue;
                gw = pow(max(dot(N_geom, hn), 0.0f), 16.0f) * exp(-min(abs(cam_z - hz) / (0.14f * cam_z + 0.05f), 16.0f));
            }
            // A tap on another surface counts so little that it only decides at an edge where all four are.
            float w = bw * max(gw, 1e-3f);
            if (w <= 0.0f) continue;

            if (gi_slot < 4096u) {
                if (g.a > 0.01f) { gi_sum += max(g.rgb, float3(0.0f, 0.0f, 0.0f)) * w; gi_w += w; }
            }
            if (sao_bda != 0ULL) {
                uint p = sao[dx];
                if (((p >> 24u) & 0xFFu) > 127u) {
                    float2 sa = float2(float(p & 0xFFu), float((p >> 8u) & 0xFFu)) * (1.0f / 255.0f);
                    sa_sum += sa * w; sa_w += w;
                }
            }
            if (spec_slot < 4096u) {
                float4 sp = g_bindless_textures[NonUniformResourceIndex(spec_slot)].Load(int3(hp, 0));
                if (sp.a > 0.01f) { sp_sum += max(sp.rgb, float3(0.0f, 0.0f, 0.0f)) * w; sp_w += w; }
            }
        }
    }
    if (gi_w > 0.0f) out_gi = float4(gi_sum / gi_w, saturate(gi_w * 4.0f));
    if (sa_w > 0.0f) { out_sao = sa_sum / sa_w; out_sao_valid = 1.0f; }
    if (sp_w > 0.0f) out_spec = float4(sp_sum / sp_w, saturate(sp_w * 4.0f));
}
