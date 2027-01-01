#ifndef MALPHAS_VK_LUT_BANK_H
#define MALPHAS_VK_LUT_BANK_H

/*
 * GPU Sampling & Energy Conservation LUT Bank (assets/luts binary tables).
 * Loads STBN 128x128x64 (scalar, vec2, cosine hemisphere), 128^3 Curl-Worley,
 * Heitz LTC GGX, and 2M-spp Kulla-Conty tables into a single BDA buffer and
 * exposes their device addresses via LutBankHeaderGPU appended to FrameExt320GPU.
 */

#include "vk_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MALPHAS_LUT_FLAG_STBN_SCALAR  (1u << 0u)
#define MALPHAS_LUT_FLAG_STBN_VEC2    (1u << 1u)
#define MALPHAS_LUT_FLAG_STBN_HEMI    (1u << 2u)
#define MALPHAS_LUT_FLAG_CURL_WORLEY  (1u << 3u)
#define MALPHAS_LUT_FLAG_LTC_GGX      (1u << 4u)
#define MALPHAS_LUT_FLAG_KULLA_CONTY  (1u << 5u)

typedef struct LutBankHeaderGPU {
    uint64_t bda_stbn_scalar;
    uint64_t bda_stbn_vec2;
    uint64_t bda_stbn_hemi;
    uint64_t bda_curl_worley;
    uint64_t bda_ltc_ggx;
    uint64_t bda_kulla_conty;
    uint32_t flags;
    uint32_t reserved0;
    uint64_t bda_voxel_grid; /* set each frame, 0 without external voxels */
} LutBankHeaderGPU;
MALPHAS_STATIC_ASSERT(sizeof(LutBankHeaderGPU) == 64, "LutBankHeaderGPU must be 64 bytes");

typedef struct MalphasVkLutBank {
    BdaBuffer        buf_packed;
    LutBankHeaderGPU hdr;
} MalphasVkLutBank;

typedef struct LutTableSpec {
    const char* filename;
    uint32_t    magic_le;
    uint32_t    header_bytes;
    uint32_t    payload_bytes;
    uint32_t    flag_bit;
} LutTableSpec;

static uint32_t lut_read_u32_le(const uint8_t* p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8u)
         | ((uint32_t)p[2] << 16u)
         | ((uint32_t)p[3] << 24u);
}

static FILE* lut_open_asset(const char* shader_dir, const char* filename) {
    char path[1024];
    const char* env_dir = getenv("MALPHAS_LUTS_DIR");
    if (env_dir && env_dir[0]) {
        int n = snprintf(path, sizeof(path), "%s/%s", env_dir, filename);
        if (n > 0 && (size_t)n < sizeof(path)) {
            FILE* f = fopen(path, "rb");
            if (f) return f;
        }
    }
    {
        int n = snprintf(path, sizeof(path), "assets/luts/%s", filename);
        if (n > 0 && (size_t)n < sizeof(path)) {
            FILE* f = fopen(path, "rb");
            if (f) return f;
        }
    }
    if (shader_dir && shader_dir[0]) {
        /* A bundle keeps shaders/ beside assets/, a checkout builds them into build/shaders/. */
        int n = snprintf(path, sizeof(path), "%s/../assets/luts/%s", shader_dir, filename);
        if (n > 0 && (size_t)n < sizeof(path)) {
            FILE* f = fopen(path, "rb");
            if (f) return f;
        }
        n = snprintf(path, sizeof(path), "%s/../../assets/luts/%s", shader_dir, filename);
        if (n > 0 && (size_t)n < sizeof(path)) {
            FILE* f = fopen(path, "rb");
            if (f) return f;
        }
    }
    return NULL;
}

static uint8_t* lut_read_validated_payload(
    const char* shader_dir,
    const LutTableSpec* spec
) {
    FILE* f = lut_open_asset(shader_dir, spec->filename);
    if (!f) {
        fprintf(stderr, "warn: lookup table '%s' not found (set MALPHAS_LUTS_DIR)\n", spec->filename);
        return NULL;
    }
    uint8_t hdr[24];
    if (spec->header_bytes > sizeof(hdr) || fread(hdr, 1u, spec->header_bytes, f) != spec->header_bytes) {
        fclose(f);
        return NULL;
    }
    if (lut_read_u32_le(hdr) != spec->magic_le) {
        fclose(f);
        return NULL;
    }
    uint8_t* payload = (uint8_t*)malloc(spec->payload_bytes);
    if (!payload) {
        fclose(f);
        return NULL;
    }
    if (fread(payload, 1u, spec->payload_bytes, f) != spec->payload_bytes) {
        free(payload);
        fclose(f);
        return NULL;
    }
    fclose(f);
    return payload;
}

static void malphas_vk_lut_bank_destroy(MalphasVkRenderer* r, MalphasVkLutBank* bank) {
    if (!r || !bank) return;
    malphas_vk_destroy_bda_buffer(r, &bank->buf_packed);
    memset(&bank->hdr, 0, sizeof(bank->hdr));
}

static void malphas_vk_lut_bank_init(
    MalphasVkRenderer* r,
    MalphasVkLutBank*  bank,
    const char*        shader_dir
) {
    if (!r || !bank || bank->buf_packed.buf) return;
    static const LutTableSpec specs[6] = {
        { "stbn_128x128x64_scalar_r8.bin",     0x4E425453u, 20u, 1048576u, MALPHAS_LUT_FLAG_STBN_SCALAR },
        { "stbn_128x128x64_vec2_rg8.bin",      0x32425453u, 20u, 2097152u, MALPHAS_LUT_FLAG_STBN_VEC2   },
        { "stbn_128x128x64_hemi_rgb8.bin",     0x48425453u, 20u, 3145728u, MALPHAS_LUT_FLAG_STBN_HEMI   },
        { "curl_worley_128x128x128_rgba8.bin", 0x44335743u, 16u, 8388608u, MALPHAS_LUT_FLAG_CURL_WORLEY },
        { "ltc_ggx_64.bin",                    0x3243544Cu, 12u,   65536u, MALPHAS_LUT_FLAG_LTC_GGX     },
        { "ggx_kulla_conty_128.bin",           0x4747434Bu, 12u,   33024u, MALPHAS_LUT_FLAG_KULLA_CONTY },
    };

    uint8_t* payloads[6] = { NULL, NULL, NULL, NULL, NULL, NULL };
    uint64_t offsets[6]  = { 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL };
    uint64_t total_bytes = 0ULL;
    uint32_t loaded_mask = 0u;

    for (uint32_t i = 0u; i < 6u; ++i) {
        payloads[i] = lut_read_validated_payload(shader_dir, &specs[i]);
        if (payloads[i]) {
            offsets[i] = (total_bytes + 15ULL) & ~15ULL;
            total_bytes = offsets[i] + (uint64_t)specs[i].payload_bytes;
            loaded_mask |= specs[i].flag_bit;
        }
    }

    if (total_bytes == 0ULL) return;

    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags rebar    = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | host_vis;
    if (malphas_vk_create_bda_buffer_ex(
            r, (VkDeviceSize)total_bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
            rebar, host_vis, 1u, &bank->buf_packed) == 0 && bank->buf_packed.mapped) {
        uint8_t* dst = (uint8_t*)bank->buf_packed.mapped;
        const uint64_t base = bank->buf_packed.bda;
        for (uint32_t i = 0u; i < 6u; ++i) {
            if (payloads[i]) {
                memcpy(dst + offsets[i], payloads[i], specs[i].payload_bytes);
            }
        }
        bank->hdr.bda_stbn_scalar = payloads[0] ? (base + offsets[0]) : 0ULL;
        bank->hdr.bda_stbn_vec2   = payloads[1] ? (base + offsets[1]) : 0ULL;
        bank->hdr.bda_stbn_hemi   = payloads[2] ? (base + offsets[2]) : 0ULL;
        bank->hdr.bda_curl_worley = payloads[3] ? (base + offsets[3]) : 0ULL;
        bank->hdr.bda_ltc_ggx     = payloads[4] ? (base + offsets[4]) : 0ULL;
        bank->hdr.bda_kulla_conty = payloads[5] ? (base + offsets[5]) : 0ULL;
        bank->hdr.flags           = loaded_mask;
    }

    for (uint32_t i = 0u; i < 6u; ++i) {
        free(payloads[i]);
    }
}

#endif /* MALPHAS_VK_LUT_BANK_H */
