// Shared GPU sampling & volumetric LUT helpers (STBN 128x128x64, Curl-Worley 128^3).
// Reads via aligned 32-bit BDA loads so no VK_KHR_8bit_storage extension is required.

#ifndef MALPHAS_LUT_BANK_SLANG
#define MALPHAS_LUT_BANK_SLANG

static const uint LUT_FLAG_STBN_SCALAR = 1u << 0u;
static const uint LUT_FLAG_STBN_VEC2   = 1u << 1u;
static const uint LUT_FLAG_STBN_HEMI   = 1u << 2u;
static const uint LUT_FLAG_CURL_WORLEY = 1u << 3u;

struct LutBankHeaderGPU {
    uint64_t bda_stbn_scalar;
    uint64_t bda_stbn_vec2;
    uint64_t bda_stbn_hemi;
    uint64_t bda_curl_worley;
    uint64_t bda_ltc_ggx;
    uint64_t bda_kulla_conty;
    uint     flags;
    uint     reserved0;
    uint64_t bda_voxel_grid; // voxel_grid.slang, 0 without external voxels
};

uint lut_read_u8(uint64_t bda, uint byte_idx) {
    uint word = ((uint*)bda)[byte_idx >> 2u];
    return (word >> ((byte_idx & 3u) * 8u)) & 0xFFu;
}

bool lut_has_bank(uint64_t ext_bda, uint req_flag, out LutBankHeaderGPU out_hdr) {
    out_hdr = (LutBankHeaderGPU)0;
    if (ext_bda == 0ULL) return false;
    FrameExt320* ext = (FrameExt320*)ext_bda;
    if ((ext[0].flags & 1u) == 0u) return false;
    out_hdr = ((LutBankHeaderGPU*)(ext_bda + 320ULL))[0];
    return (out_hdr.flags & req_flag) != 0u;
}

// Toroidal STBN 128x128x64 scalar sample in [0, 1). Falls back to fallback_val if table not loaded.
float lut_stbn_scalar(uint64_t ext_bda, uint2 px, uint frame_idx, uint slice_offset, float fallback_val) {
    LutBankHeaderGPU hdr;
    if (!lut_has_bank(ext_bda, LUT_FLAG_STBN_SCALAR, hdr) || hdr.bda_stbn_scalar == 0ULL) {
        return fallback_val;
    }
    uint x = (px.x + slice_offset * 37u) & 127u;
    uint y = (px.y + slice_offset * 73u) & 127u;
    uint z = (frame_idx + slice_offset * 19u) & 63u;
    uint idx = ((z << 14u) | (y << 7u) | x);
    return (float(lut_read_u8(hdr.bda_stbn_scalar, idx)) + 0.5f) * (1.0f / 256.0f);
}

// Toroidal STBN 128x128x64 decorrelated 2D sample in [0, 1)^2.
float2 lut_stbn_vec2(uint64_t ext_bda, uint2 px, uint frame_idx, float2 fallback_val) {
    LutBankHeaderGPU hdr;
    if (!lut_has_bank(ext_bda, LUT_FLAG_STBN_VEC2, hdr) || hdr.bda_stbn_vec2 == 0ULL) {
        return fallback_val;
    }
    uint x = px.x & 127u;
    uint y = px.y & 127u;
    uint z = frame_idx & 63u;
    uint pair_idx = ((z << 14u) | (y << 7u) | x);
    uint word = ((uint*)hdr.bda_stbn_vec2)[pair_idx >> 1u];
    uint packed = (pair_idx & 1u) != 0u ? (word >> 16u) : (word & 0xFFFFu);
    float u = (float(packed & 0xFFu) + 0.5f) * (1.0f / 256.0f);
    float v = (float((packed >> 8u) & 0xFFu) + 0.5f) * (1.0f / 256.0f);
    return float2(u, v);
}

// Divergence-free Curl-advected 3D Worley volumetric density multiplier centered near 1.0.
float lut_curl_worley_density(uint64_t ext_bda, float3 world_p, float time_s) {
    LutBankHeaderGPU hdr;
    if (!lut_has_bank(ext_bda, LUT_FLAG_CURL_WORLEY, hdr) || hdr.bda_curl_worley == 0ULL) {
        return 1.0f;
    }
    float3 uvw = frac(world_p * 0.045f + float3(time_s * 0.012f, 0.0f, time_s * 0.008f));
    uint3 c0 = uint3(uvw * 128.0f) & 127u;
    uint idx0 = (c0.z << 14u) | (c0.y << 7u) | c0.x;
    uint w0 = ((uint*)hdr.bda_curl_worley)[idx0];
    // Channels RGB = divergence-free curl velocity in [-1, 1], A = Perlin-Worley density
    float3 curl = float3(
        float(w0 & 0xFFu),
        float((w0 >> 8u) & 0xFFu),
        float((w0 >> 16u) & 0xFFu)
    ) * (2.0f / 255.0f) - 1.0f;
    float3 adv_uvw = frac(uvw + curl * 0.035f);
    uint3 c1 = uint3(adv_uvw * 128.0f) & 127u;
    uint idx1 = (c1.z << 14u) | (c1.y << 7u) | c1.x;
    uint w1 = ((uint*)hdr.bda_curl_worley)[idx1];
    float den = float((w1 >> 24u) & 0xFFu) * (1.0f / 255.0f);
    // Keep mean optical depth unchanged (~1.0) while adding 3D wispy variation in [0.68, 1.32]
    return clamp(0.68f + 0.66f * den, 0.68f, 1.32f);
}

#endif // MALPHAS_LUT_BANK_SLANG
