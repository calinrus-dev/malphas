#include "../pal/malphas_abi.h"
#include "../pal/vk_bootstrap.h"
#include "../pal/vk_alpha_sort.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void* KGEN_CompilerRT_AlignedAlloc(size_t alignment, size_t size);
extern void  KGEN_CompilerRT_AlignedFree(void* ptr);

#define PI_F          3.14159265358979323846f
#define FOUR_PI_F     12.56637061435917295385f
#define INV_FOUR_PI_F 0.07957747154594766788f
#define QUARTER_PI_F  0.78539816339744830962f

static float clampf(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

static int32_t floor_i32_18b(float x) {
    float cx = clampf(x, -131072.0f, 131071.0f);
    int32_t v = (int32_t)floorf(cx);
    if (v < -131072) v = -131072;
    if (v > 131071)  v = 131071;
    return v;
}

static int32_t sign_extend_18b(uint64_t raw) {
    uint32_t bits = (uint32_t)(raw & 0x3FFFFULL);
    return (bits & 0x20000u) ? ((int32_t)bits - 0x40000) : (int32_t)bits;
}

static void clarberg_encode(float dx, float dy, float dz, float* out_u, float* out_v) {
    float len = sqrtf(dx * dx + dy * dy + dz * dz);
    dx /= len; dy /= len; dz /= len;
    float ax = fabsf(dx), ay = fabsf(dy), az = fabsf(dz);
    float q = ax * ax + ay * ay;
    float n = sqrtf(q + az * az);
    float r = fminf(sqrtf(q / fmaxf(n * (n + az), 1e-30f)), 1.0f);
    float t = fminf(ax, ay) / fmaxf(fmaxf(ax, ay), 1e-30f);
    float s = t * t;
    float poly = 0.05656052f + s * (-0.0352493f + s * (0.0150439f + s * -0.00307272f));
    poly = 0.27323939f + s * (-0.15116404f + s * (0.10329859f + s * (-0.07696706f + s * poly)));
    float v = 0.5f * r * (t + t * (1.0f - s) * poly);
    float u = r - v;
    if (dz < 0.0f) {
        float tmp = u;
        u = 1.0f - v;
        v = 1.0f - tmp;
    }
    if (ax < ay) {
        float tmp = u; u = v; v = tmp;
    }
    float su = (dx >= 0.0f) ? u : -u;
    float sv = (dy >= 0.0f) ? v : -v;
    *out_u = clampf(su * 0.5f + 0.5f, 0.0f, 1.0f);
    *out_v = clampf(sv * 0.5f + 0.5f, 0.0f, 1.0f);
}

static void clarberg_decode(float u_in, float v_in, float* ox, float* oy, float* oz) {
    float sx = u_in * 2.0f - 1.0f;
    float sy = v_in * 2.0f - 1.0f;
    float u = fabsf(sx), v = fabsf(sy);
    int lower = u + v > 1.0f;
    if (lower) {
        float tmp = u;
        u = 1.0f - v;
        v = 1.0f - tmp;
    }
    float r = u + v;
    float t = fminf(u, v) / fmaxf(r, 1e-30f);
    float s = t * t;
    float sin_phi = t * (1.57079631f + s * (-0.64596294f + s * (0.0796759f + s * -0.00459229f)));
    float cos_phi = 1.0f - s * (1.23370054f + s * (-0.253669244f + s * (0.0208602885f + s * -9.04021671e-4f)));
    float st = r * sqrtf(fmaxf(0.0f, 2.0f - r * r));
    float x = (u >= v ? cos_phi : sin_phi) * st * (sx < 0.0f ? -1.0f : 1.0f);
    float y = (u >= v ? sin_phi : cos_phi) * st * (sy < 0.0f ? -1.0f : 1.0f);
    float z_mag = 1.0f - r * r;
    float z = lower ? -z_mag : z_mag;
    float len = sqrtf(x * x + y * y + z * z);
    *ox = x / len; *oy = y / len; *oz = z / len;
}

/* Lossless invertible 64-bit Sirius spatial key matching Mojo & Slang bit-for-bit */
static uint64_t sirius_pack_spatial_key(
    int32_t ix, int32_t iy, int32_t iz, uint32_t cascade, uint32_t nx, uint32_t ny
) {
    uint64_t ux = (uint64_t)((uint32_t)ix & 0x3FFFFu);
    uint64_t uy = (uint64_t)((uint32_t)iy & 0x3FFFFu);
    uint64_t uz = (uint64_t)((uint32_t)iz & 0x3FFFFu);
    uint64_t cb = (uint64_t)(cascade & 7u);
    uint64_t nb = (uint64_t)((nx & 7u) | ((ny & 7u) << 3u));
    return (ux << 46u) | (uy << 28u) | (uz << 10u) | (cb << 7u) | (nb << 1u) | 1ULL;
}

static uint64_t sirius_make_spatial_key(
    float px, float py, float pz,
    float nx_d, float ny_d, float nz_d,
    float cell_size,
    uint32_t cascade
) {
    float inv = 1.0f / fmaxf(cell_size, 1e-4f);
    int32_t ix = floor_i32_18b(px * inv);
    int32_t iy = floor_i32_18b(py * inv);
    int32_t iz = floor_i32_18b(pz * inv);
    float ax = fabsf(nx_d), ay = fabsf(ny_d), az = fabsf(nz_d), m = fmaxf(ax, fmaxf(ay, az));
    if (m * m > 0.96f * (ax * ax + ay * ay + az * az)) {
        nx_d = ax == m ? nx_d : 0.0f; ny_d = ay == m ? ny_d : 0.0f; nz_d = az == m ? nz_d : 0.0f;
    }
    float nu, nv;
    clarberg_encode(nx_d, ny_d, nz_d, &nu, &nv);
    int nxi = (int)(nu * 8.0f); if (nxi < 0) nxi = 0; if (nxi > 7) nxi = 7;
    int nyi = (int)(nv * 8.0f); if (nyi < 0) nyi = 0; if (nyi > 7) nyi = 7;
    return sirius_pack_spatial_key(ix, iy, iz, cascade, (uint32_t)nxi, (uint32_t)nyi);
}

static void sirius_unpack_spatial_key(
    uint64_t key,
    int32_t* out_ix, int32_t* out_iy, int32_t* out_iz,
    uint32_t* out_cascade, uint32_t* out_nx, uint32_t* out_ny
) {
    *out_nx      = (uint32_t)((key >> 1u) & 7ULL);
    *out_ny      = (uint32_t)((key >> 4u) & 7ULL);
    *out_cascade = (uint32_t)((key >> 7u) & 7ULL);
    *out_iz      = sign_extend_18b(key >> 10u);
    *out_iy      = sign_extend_18b(key >> 28u);
    *out_ix      = sign_extend_18b(key >> 46u);
}

static uint64_t sirius_fmix64(uint64_t h) {
    h ^= h >> 33u;
    h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33u;
    h *= 0xC4CEB9FE1A85EC53ULL;
    h ^= h >> 33u;
    return h;
}

static void sirius_hash_bucket_pair(uint64_t key, uint32_t mask, uint32_t* b0, uint32_t* b1) {
    uint64_t h = sirius_fmix64(key);
    uint32_t x0 = (uint32_t)(h & 0xFFFFFFFFULL) & mask;
    uint32_t x1 = (uint32_t)(h >> 32u) & mask;
    if (x1 == x0 && mask != 0u) x1 = (x0 + 1u) & mask;
    *b0 = x0;
    *b1 = x1;
}

static float cell_eval_pdf(const MalphasLightGuideCell* cell, float dx, float dy, float dz) {
    float u, v;
    clarberg_encode(dx, dy, dz, &u, &v);
    int col = (int)(u * 4.0f); if (col < 0) col = 0; if (col > 3) col = 3;
    int row = (int)(v * 4.0f); if (row < 0) row = 0; if (row > 3) row = 3;
    int total = 0;
    for (int i = 0; i < 16; ++i) total += (int)cell->bins_u8x16[i];
    int w = (int)cell->bins_u8x16[row * 4 + col];
    return ((float)w / (float)total) * (16.0f * INV_FOUR_PI_F);
}

static void cell_sample(
    const MalphasLightGuideCell* cell,
    float u1,
    float u2,
    float* ox,
    float* oy,
    float* oz,
    float* out_pdf
) {
    int rsums[4] = {0, 0, 0, 0};
    for (int r = 0; r < 4; ++r) {
        for (int c = 0; c < 4; ++c) {
            rsums[r] += (int)cell->bins_u8x16[r * 4 + c];
        }
    }
    int total = rsums[0] + rsums[1] + rsums[2] + rsums[3];
    float tr = (float)total * clampf(u1, 0.0f, 0.99999994f);
    int acc_r = 0, row = 3;
    float rem_r = 0.0f;
    for (int r = 0; r < 4; ++r) {
        int next_r = acc_r + rsums[r];
        if (tr < (float)next_r || r == 3) {
            row = r;
            rem_r = (tr - (float)acc_r) / (float)rsums[r];
            break;
        }
        acc_r = next_r;
    }

    int row_tot = rsums[row];
    float tc = (float)row_tot * clampf(u2, 0.0f, 0.99999994f);
    int acc_c = 0, col = 3;
    float rem_c = 0.0f;
    for (int c = 0; c < 4; ++c) {
        int wc = (int)cell->bins_u8x16[row * 4 + c];
        int next_c = acc_c + wc;
        if (tc < (float)next_c || c == 3) {
            col = c;
            rem_c = (tc - (float)acc_c) / (float)wc;
            break;
        }
        acc_c = next_c;
    }

    int chosen_w = (int)cell->bins_u8x16[row * 4 + col];
    *out_pdf = ((float)chosen_w / (float)total) * (16.0f * INV_FOUR_PI_F);
    float su = ((float)col + clampf(rem_c, 0x1p-22f, 1.0f - 0x1p-22f)) * 0.25f;
    float sv = ((float)row + clampf(rem_r, 0x1p-22f, 1.0f - 0x1p-22f)) * 0.25f;
    clarberg_decode(su, sv, ox, oy, oz);
}

static int verify_sirius_spatial_key_parity(void) {
    static const int32_t test_coords[6][3] = {
        {       0,       0,       0 },
        {      -1,      -1,      -1 },
        {      -1,       2,      -3 },
        { -131072,  131071,      -1 },
        {  131071, -131072,   65535 },
        {     -42,    1337,   -9001 }
    };
    for (uint32_t i = 0u; i < 6u; ++i) {
        uint32_t cas = i & 7u;
        uint32_t nx = (i * 3u) & 7u;
        uint32_t ny = (i * 5u + 1u) & 7u;
        uint64_t k = sirius_pack_spatial_key(
            test_coords[i][0], test_coords[i][1], test_coords[i][2], cas, nx, ny
        );
        if ((k & 1ULL) == 0ULL) return 1;
        int32_t ux, uy, uz;
        uint32_t ucas, unx, uny;
        sirius_unpack_spatial_key(k, &ux, &uy, &uz, &ucas, &unx, &uny);
        if (ux != test_coords[i][0] || uy != test_coords[i][1] || uz != test_coords[i][2] ||
            ucas != cas || unx != nx || uny != ny) {
            return 2;
        }
        uint32_t b0, b1;
        sirius_hash_bucket_pair(k, 16383u, &b0, &b1);
        if (b0 > 16383u || b1 > 16383u || b0 == b1) return 3;
    }

    /* Golden bit-parity check matching Mojo & Slang: (-1, 2, -3, cascade=5, nx=3, ny=6) */
    uint64_t golden = sirius_pack_spatial_key(-1, 2, -3, 5u, 3u, 6u);
    uint64_t expect = (0x3FFFFULL << 46u) | (2ULL << 28u) | (0x3FFFDULL << 10u) |
                      (5ULL << 7u) | ((3ULL | (6ULL << 3u)) << 1u) | 1ULL;
    if (golden != expect) return 4;

    /* True floor() check around origin: -0.01 must map to -1, not 0 */
    uint64_t k_neg = sirius_make_spatial_key(-0.01f, -0.01f, -0.01f, 0.0f, 1.0f, 0.0f, 0.5f, 0u);
    uint64_t k_pos = sirius_make_spatial_key( 0.01f,  0.01f,  0.01f, 0.0f, 1.0f, 0.0f, 0.5f, 0u);
    if (k_neg == k_pos) return 5;
    int32_t nx0, ny0, nz0, px0, py0, pz0;
    uint32_t c0, a0, b0;
    sirius_unpack_spatial_key(k_neg, &nx0, &ny0, &nz0, &c0, &a0, &b0);
    sirius_unpack_spatial_key(k_pos, &px0, &py0, &pz0, &c0, &a0, &b0);
    if (nx0 != -1 || ny0 != -1 || nz0 != -1 || px0 != 0 || py0 != 0 || pz0 != 0) return 6;
    return 0;
}

static uint32_t bitrev32(uint32_t x) {
    x = ((x & 0x55555555u) << 1u) | ((x & 0xAAAAAAAAu) >> 1u);
    x = ((x & 0x33333333u) << 2u) | ((x & 0xCCCCCCCCu) >> 2u);
    x = ((x & 0x0F0F0F0Fu) << 4u) | ((x & 0xF0F0F0F0u) >> 4u);
    x = ((x & 0x00FF00FFu) << 8u) | ((x & 0xFF00FF00u) >> 8u);
    return (x << 16u) | (x >> 16u);
}

static int verify_alpha_sort(void) {
    static const uint32_t sizes[] = {0, 1, 255, 256, 257, 4097, 65536};
    static AlphaSortItem items[65536];
    static uint8_t seen[65536];
    for (size_t t = 0; t < sizeof(sizes)/sizeof(sizes[0]); ++t) {
        uint32_t n = sizes[t];
        memset(seen, 0, n);
        for (uint32_t i = 0; i < n; ++i) {
            items[i].inst_idx = i;
            items[i].dist_sq = (float)((i * 13u) % 97u);
        }
        malphas_alpha_sort(items, n);
        for (uint32_t i = 0; i < n; ++i) {
            uint32_t id = items[i].inst_idx;
            if (id >= n || seen[id] || items[i].dist_sq != (float)((id * 13u) % 97u)) return 1;
            seen[id] = 1u;
            if (i && (items[i-1].dist_sq < items[i].dist_sq ||
                      (items[i-1].dist_sq == items[i].dist_sq && items[i-1].inst_idx > id))) return 1;
        }
    }
    return 0;
}

int main(void) {
    if (verify_alpha_sort()) { fprintf(stderr, "FAIL: transparent draw order\n"); return 1; }
    /* 1. Verify 64-byte aligned KGEN runtime shim allocator */
    void* mem = KGEN_CompilerRT_AlignedAlloc(64u, 256u);
    if (!mem || (((uintptr_t)mem & 63u) != 0u)) {
        fprintf(stderr, "FAIL: KGEN_CompilerRT_AlignedAlloc not 64-byte aligned\n");
        return 1;
    }
    KGEN_CompilerRT_AlignedFree(mem);

    /* 2. Verify lossless invertible Sirius 64-bit spatial key & 2-choice hash parity */
    int key_rc = verify_sirius_spatial_key_parity();
    if (key_rc != 0) {
        fprintf(stderr, "FAIL: Sirius spatial key parity check failed (rc=%d)\n", key_rc);
        return 10 + key_rc;
    }

    /* 3. Build multimodal Sirius LightGuideCell (floor >= 1) */
    MALPHAS_ALIGN(32) MalphasLightGuideCell cell;
    memset(&cell, 0, sizeof(cell));
    cell.key = sirius_make_spatial_key(1.2f, 0.5f, -3.4f, 0.0f, 1.0f, 0.0f, 0.5f, 0u);
    cell.sample_count = 128u;
    cell.frame_age = 7u;
    const uint8_t weights[16] = {
        1,   3,   2,   1,
        4, 255,  42,   2,
        1,  18,   9,   1,
        2,   1, 190,   5
    };
    memcpy(cell.bins_u8x16, weights, 16);
    cell.radiance_rgb9e5 = 0x78102040u;

    /* 4. Gate 1A: Spherical PDF integral over S^2 via 65,536 equal-area midpoint quadrature */
    double integral = 0.0;
    const int N_GRID = 256;
    const double d_omega = (double)FOUR_PI_F / (double)(N_GRID * N_GRID);
    for (int iy = 0; iy < N_GRID; ++iy) {
        for (int ix = 0; ix < N_GRID; ++ix) {
            float u = ((float)ix + 0.5f) / (float)N_GRID;
            float v = ((float)iy + 0.5f) / (float)N_GRID;
            float dx, dy, dz;
            clarberg_decode(u, v, &dx, &dy, &dz);
            float pdf = cell_eval_pdf(&cell, dx, dy, dz);
            if (!isfinite(pdf) || pdf <= 0.0f) {
                fprintf(stderr, "FAIL: non-finite or zero PDF\n");
                return 2;
            }
            integral += (double)pdf * d_omega;
        }
    }
    const double pdf_err = fabs(integral - 1.0);
    if (pdf_err > 1e-6) {
        fprintf(stderr, "FAIL: spherical PDF integral = %.8f (err=%.8f)\n", integral, pdf_err);
        return 3;
    }

    /* 5. Gate 1B: Stratified Hammersley Defensive-MIS White Furnace (< 0.001% relative bias) */
    /* One-sample MIS mixture: p_mix(w) = 0.75 * p_guide(w) + 0.25 * (1 / 4*pi) */
    const uint32_t N_STRAT = 524288u; /* 2^19: exact 2D (0,2)-net strata */
    double guide_acc = 0.0;
    double unif_acc  = 0.0;
    for (uint32_t i = 0u; i < N_STRAT; ++i) {
        float u1 = (float)(((double)i + 0.5) / (double)N_STRAT);
        float u2 = (float)((double)bitrev32(i) * 2.3283064365386963e-10);
        float dx, dy, dz, g_pdf;

        cell_sample(&cell, u1, u2, &dx, &dy, &dz, &g_pdf);
        float mix_g = 0.75f * g_pdf + 0.25f * INV_FOUR_PI_F;
        if (!isfinite(mix_g) || mix_g <= 0.0f) {
            fprintf(stderr, "FAIL: invalid stratified guide MIS PDF\n");
            return 4;
        }
        guide_acc += (double)INV_FOUR_PI_F / (double)mix_g;

        clarberg_decode(u1, u2, &dx, &dy, &dz);
        float u_pdf = cell_eval_pdf(&cell, dx, dy, dz);
        float mix_u = 0.75f * u_pdf + 0.25f * INV_FOUR_PI_F;
        if (!isfinite(mix_u) || mix_u <= 0.0f) {
            fprintf(stderr, "FAIL: invalid stratified uniform MIS PDF\n");
            return 4;
        }
        unif_acc += (double)INV_FOUR_PI_F / (double)mix_u;
    }
    const double strat_mean = (0.75 * guide_acc + 0.25 * unif_acc) / (double)N_STRAT;
    const double strat_bias = fabs(strat_mean - 1.0);
    if (strat_bias >= 1e-5) { /* Strictly < 0.001% (0.00001) */
        fprintf(stderr, "FAIL: stratified Sirius furnace bias %.6f%% >= 0.001%%\n", strat_bias * 100.0);
        return 5;
    }

    /* 6. Gate 1C: Unaligned R2 Low-Discrepancy Defensive-MIS White Furnace (< 0.01%) */
    const uint32_t N_SAMPLES = 1048576u;
    double furnace_acc = 0.0;
    for (uint32_t i = 0; i < N_SAMPLES; ++i) {
        double u_sel = fmod((double)i * 0.6180339887498949 + 0.5 / (double)N_SAMPLES, 1.0);
        float  u1    = (float)fmod((double)i * 0.7548776662466927 + 0.25, 1.0);
        float  u2    = (float)fmod((double)i * 0.5698402909980532 + 0.75, 1.0);
        float dx, dy, dz, guide_pdf;
        if (u_sel < 0.75) {
            cell_sample(&cell, u1, u2, &dx, &dy, &dz, &guide_pdf);
        } else {
            clarberg_decode(u1, u2, &dx, &dy, &dz);
            guide_pdf = cell_eval_pdf(&cell, dx, dy, dz);
        }
        float mix_pdf = 0.75f * guide_pdf + 0.25f * INV_FOUR_PI_F;
        if (!isfinite(mix_pdf) || mix_pdf <= 0.0f) {
            fprintf(stderr, "FAIL: invalid R2 MIS PDF\n");
            return 6;
        }
        furnace_acc += (double)INV_FOUR_PI_F / (double)mix_pdf;
    }
    const double r2_bias = fabs(furnace_acc / (double)N_SAMPLES - 1.0);
    if (r2_bias >= 1e-4) { /* Must be < 0.01% (0.0001) */
        fprintf(stderr, "FAIL: R2 Sirius furnace bias %.6f%% >= 0.01%%\n", r2_bias * 100.0);
        return 7;
    }

    /* 7. Probe Vulkan loader if present on host (non-fatal on headless CI runners without GPU ICD) */
    MalphasVkRuntime vk_rt;
    MALPHAS_ALIGN(64) MalphasVkCaps vk_caps;
    int32_t vk_rc = malphas_vk_probe(&vk_rt, &vk_caps);
    printf("PASS SIRIUS ABI+FURNACE | pdf_integral=%.7f | strat_bias=%.6f%% | r2_bias=%.6f%% | key_parity=OK | vk_rc=%d gpu=\"%s\" tier=%u sg=%u vram=%lluMiB xfer=0x%x max_inst=%u\n",
           integral,
           strat_bias * 100.0,
           r2_bias * 100.0,
           vk_rc,
           vk_rc == 0 ? vk_rt.device_name : "headless-no-icd",
           vk_caps.hw_ray_query,
           vk_caps.subgroup_size,
           (unsigned long long)(vk_caps.vram_bytes / (1024ULL * 1024ULL)),
           vk_caps.transfer_caps,
           vk_caps.max_gpu_instances);
    malphas_vk_unload(&vk_rt);
    return 0;
}
