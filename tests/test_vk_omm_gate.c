/* Opacity micromap baker: curve order, packing, conservative alpha classification, scene gathering, BLAS lifetime
 * and a live device probe. */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "../pal/vk_rt.c"
#include <stdio.h>
#include <stdlib.h>
#if defined(_WIN32)
  #include <windows.h>
#else
  #include <dlfcn.h>
#endif

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);                        \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

/* The NVIDIA driver maps memory inside ASan's shadow gap and leaks a few allocations of its own. */
#if defined(__has_feature)
  #if __has_feature(address_sanitizer) && !defined(__SANITIZE_ADDRESS__)
    #define __SANITIZE_ADDRESS__ 1
  #endif
#endif
#if defined(__SANITIZE_ADDRESS__) && !defined(_WIN32)
  #include <sanitizer/lsan_interface.h>
const char* __asan_default_options(void);
const char* __asan_default_options(void) { return "protect_shadow_gap=0"; }
  #define DRIVER_LEAKS_BEGIN() __lsan_disable()
  #define DRIVER_LEAKS_END()   __lsan_enable()
#else
  #define DRIVER_LEAKS_BEGIN() ((void)0)
  #define DRIVER_LEAKS_END()   ((void)0)
#endif

#define FMT2 VK_OPACITY_MICROMAP_FORMAT_2_STATE_EXT
#define FMT4 VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT
#define DIM 256

static uint8_t g_leaf[DIM * DIM], g_fence[DIM * DIM];
static const float g_quad[2][6] = { { 0, 0, 1, 0, 0, 1 }, { 1, 1, 0, 1, 1, 0 } };

static uint32_t g_rng = 0x2545F491u;
static float rnd(void) {
    g_rng ^= g_rng << 13u; g_rng ^= g_rng >> 17u; g_rng ^= g_rng << 5u;
    return (float)(g_rng >> 8u) * (1.0f / 16777216.0f);
}

/* Integer only, so every platform bakes the same bytes. */
static void make_masks(void) {
    static const int leaf[6][4] = { /* center x, center y, half width, half height */
        { 64, 60, 30, 48 }, { 150, 50, 44, 26 }, { 206, 118, 26, 46 },
        { 60, 178, 40, 30 }, { 138, 136, 24, 40 }, { 176, 210, 50, 24 }
    };
    for (int y = 0; y < DIM; ++y) {
        for (int x = 0; x < DIM; ++x) {
            int a = 0;
            for (int l = 0; l < 6; ++l) {
                const int dx = abs(x - leaf[l][0]), dy = abs(y - leaf[l][1]);
                const int d = 1024 - dx * dx * 1024 / (leaf[l][2] * leaf[l][2]) - dy * dy * 1024 / (leaf[l][3] * leaf[l][3]);
                const int v = d <= 0 ? 0 : (d >= 128 ? 255 : d * 2);
                if (v > a) a = v;
            }
            g_leaf[y * DIM + x]  = (uint8_t)a;
            g_fence[y * DIM + x] = ((x + y) % 32 < 4 || (x - y + DIM) % 32 < 4) ? 255u : 0u;
        }
    }
}

/* mask_solid() from shaders/alpha_mask.slang with the linear repeat sampler, in float. */
static int sample_solid(const MalphasOmmAlphaMask* m, const float uv[6], float b1, float b2) {
    const float w = 1.0f - b1 - b2;
    const float x = (uv[0] * w + uv[2] * b1 + uv[4] * b2) * (float)m->width - 0.5f;
    const float y = (uv[1] * w + uv[3] * b1 + uv[5] * b2) * (float)m->height - 0.5f;
    const int W = (int)m->width, H = (int)m->height;
    const int x0 = (int)floorf(x), y0 = (int)floorf(y);
    float t[4];
    for (int i = 0; i < 4; ++i) {
        const int tx = (((x0 + (i & 1)) % W) + W) % W, ty = (((y0 + (i >> 1)) % H) + H) % H;
        t[i] = (float)m->alpha_u8[ty * W + tx] / 255.0f;
    }
    const float fx = x - (float)x0, fy = y - (float)y0;
    const float top = t[0] + (t[1] - t[0]) * fx, bottom = t[2] + (t[3] - t[2]) * fx;
    return (float)m->alpha_base * (top + (bottom - top) * fy) >= (float)m->alpha_cutoff;
}

/* The spec's recursion: the child at vertex 0, the middle one flipped, vertex 1, then vertex 2 flipped.
 * Corners are in units of 1/UNIT along u and v. Returns the leaves whose index disagrees. */
enum { UNIT = 1 << MALPHAS_OMM_MAX_LEVEL };
static uint32_t walk_curve(const int a[2], const int b[2], const int c[2], uint32_t depth, uint32_t level, uint32_t* next) {
    if (depth == 0u) {
        const int cell = UNIT >> level, u = a[0] + b[0] + c[0], v = a[1] + b[1] + c[1];
        const int iu = u / (3 * cell), iv = v / (3 * cell);
        const uint32_t upper = u % (3 * cell) + v % (3 * cell) >= 3 * cell ? 1u : 0u;
        return malphas_omm_micro_tri_index((uint32_t)iu, (uint32_t)iv, upper, level) != (*next)++ ? 1u : 0u;
    }
    const int ab[2] = { (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
    const int bc[2] = { (b[0] + c[0]) / 2, (b[1] + c[1]) / 2 };
    const int ac[2] = { (a[0] + c[0]) / 2, (a[1] + c[1]) / 2 };
    uint32_t wrong = walk_curve(a, ab, ac, depth - 1u, level, next);
    wrong += walk_curve(ac, bc, ab, depth - 1u, level, next);
    wrong += walk_curve(ab, b, bc, depth - 1u, level, next);
    return wrong + walk_curve(bc, ac, c, depth - 1u, level, next);
}

static int test_curve(void) {
    static const int v0[2] = { 0, 0 }, v1[2] = { UNIT, 0 }, v2[2] = { 0, UNIT };
    for (uint32_t level = 0u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
        uint32_t next = 0u;
        CHECK(walk_curve(v0, v1, v2, level, level, &next) == 0u, "the index follows the recursive curve");
        CHECK(next == malphas_omm_micro_tri_count(level), "the curve covers the triangle");
    }
    printf("PASS OMM CURVE | levels 0..%u match the recursive definition\n", MALPHAS_OMM_MAX_LEVEL);
    return 0;
}

/* Heap buffers have the exact size, so ASan sees any write past the packed range. */
static int test_packing(void) {
    static const uint32_t bytes[2][8] = {
        { 1u, 1u, 2u, 8u, 32u, 128u, 512u, 2048u }, { 1u, 1u, 4u, 16u, 64u, 256u, 1024u, 4096u }
    };
    static const uint8_t order[4] = { 1u, 0u, 3u, 2u };
    uint8_t one = 0u;
    CHECK(malphas_omm_pack_subdivision(order, 1u, FMT4, &one, 1u) == 1u && one == 0xb1u, "element 0 is in the low bits");
    for (uint32_t format = FMT2; format <= FMT4; ++format) {
        for (uint32_t level = 0u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
            const uint32_t count = malphas_omm_micro_tri_count(level), size = bytes[format - 1u][level];
            uint8_t* states = (uint8_t*)malloc(count);
            uint8_t* out = (uint8_t*)malloc(size);
            CHECK(states && out, "alloc");
            for (uint32_t i = 0u; i < count; ++i) states[i] = (uint8_t)((i * 7u + (i >> 3u)) & ((1u << format) - 1u));
            memset(out, 0xa5, size);
            CHECK(malphas_omm_pack_subdivision(states, level, format, out, size - 1u) == 0u && out[0] == 0xa5u,
                  "a short buffer is left alone");
            CHECK(malphas_omm_pack_subdivision(states, level, format, out, size) == size, "packed size");
            for (uint32_t i = 0u; i < count; ++i) {
                CHECK(((uint32_t)out[i * format / 8u] >> (i * format % 8u) & ((1u << format) - 1u)) == states[i], "round trip");
            }
            free(out);
            free(states);
        }
    }
    printf("PASS OMM PACKING | 2-state and 4-state at levels 0..%u\n", MALPHAS_OMM_MAX_LEVEL);
    return 0;
}

/* A resolved element must agree with the shader at every sample. Returns the violations. */
static uint32_t count_leaks(const MalphasOmmAlphaMask* m, const float uv[6], uint32_t level, uint32_t format,
                            const uint8_t* states, uint32_t samples) {
    const uint32_t n = 1u << level;
    uint32_t leaks = 0u;
    for (uint32_t i = 0u; i < samples; ++i) {
        float u = rnd(), v = rnd();
        if (u + v > 1.0f) { u = 1.0f - u; v = 1.0f - v; }
        /* Half of the samples sit on micro-triangle edges, where a tight footprint would fail first. */
        if (i & 1u) u = floorf(u * (float)n) / (float)n;
        uint32_t iu = (uint32_t)(u * (float)n), iv = (uint32_t)(v * (float)n);
        if (iu + iv >= n) continue;
        const float frac = (u * (float)n - (float)iu) + (v * (float)n - (float)iv);
        const uint32_t up = frac >= 1.0f && iu + iv + 1u < n ? 1u : 0u;
        const uint32_t s = states[malphas_omm_micro_tri_index(iu, iv, up, level)];
        const int solid = sample_solid(m, uv, u, v);
        if (s == MALPHAS_OMM_TRANSPARENT && solid) ++leaks;
        if (s == MALPHAS_OMM_OPAQUE && !solid && format == FMT4) ++leaks;
    }
    return leaks;
}

static int test_conservative(void) {
    const MalphasOmmAlphaMask masks[3] = {
        { g_leaf, DIM, DIM, 255u, 128u }, { g_fence, DIM, DIM, 255u, 128u }, { g_leaf, DIM, DIM, 200u, 77u }
    };
    uint32_t resolved = 0u, triangles = 0u;
    for (uint32_t t = 0u; t < 240u; ++t) {
        const MalphasOmmAlphaMask* m = &masks[t % 3u];
        const uint32_t level = t / 3u % (MALPHAS_OMM_MAX_LEVEL + 1u), count = malphas_omm_micro_tri_count(level);
        float uv[6];
        for (uint32_t k = 0u; k < 6u; ++k) uv[k] = t < 36u ? g_quad[t & 1u][k] : (rnd() - 0.5f) * (t & 1u ? 0.5f : 5.0f);
        uint8_t* states = (uint8_t*)malloc(count);
        CHECK(states, "alloc");
        for (uint32_t format = FMT2; format <= FMT4; ++format) {
            (void)malphas_omm_classify_triangle(m, uv, level, format, states);
            CHECK(count_leaks(m, uv, level, format, states, 20000u) == 0u, "a resolved element contradicts the shader test");
        }
        for (uint32_t i = 0u; i < count; ++i) resolved += states[i] <= MALPHAS_OMM_OPAQUE ? 1u : 0u;
        ++triangles;
        free(states);
    }
    CHECK(resolved > 0u, "some elements are resolved");

    /* A vertical alpha step makes the columns around u = 0, 0.5 and 1 unknown and resolves the rest. */
    uint8_t half[4 * UNIT];
    for (uint32_t i = 0u; i < sizeof(half); ++i) half[i] = i < sizeof(half) / 2u ? 255u : 0u;
    const MalphasOmmAlphaMask step = { half, 4u * UNIT, 1u, 255u, 128u };
    for (uint32_t level = 1u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
        const uint32_t n = 1u << level;
        uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS];
        uint32_t want[2] = { 0u, 0u }, got[4] = { 0u, 0u, 0u, 0u };
        (void)malphas_omm_classify_triangle(&step, g_quad[0], level, FMT4, states);
        for (uint32_t c = 1u; c + 1u < n; ++c) {
            if (c != n / 2u - 1u && c != n / 2u) want[c < n / 2u ? 1u : 0u] += 2u * (n - c) - 1u;
        }
        for (uint32_t i = 0u; i < n * n; ++i) ++got[states[i]];
        CHECK(got[0] == want[0] && got[1] == want[1], "the step resolves every column away from it");
    }
    printf("PASS OMM CONSERVATIVE | %u triangles in both formats, no contradicted sample\n", triangles);
    return 0;
}

static int test_special_indices(void) {
    static const uint8_t solid[4] = { 128u, 128u, 128u, 128u }, clear[4] = { 127u, 127u, 127u, 127u };
    static const uint8_t split[4] = { 255u, 0u, 0u, 255u };
    static const float point[6] = { 0.5f, 0.5f, 0.5f, 0.5f, 0.5f, 0.5f };
    static const float nan_uv[6] = { NAN, 0, 1, 0, 0, 1 }, far_uv[6] = { 1e30f, 0, 1, 0, 0, 1 };
    static const float wide[6] = { -4e6f, -4e6f, 4e6f, -4e6f, 0, 4e6f };
    const struct { const uint8_t* a; uint32_t dim, base, cutoff, format; const float* uv; int32_t want; } cases[] = {
        { solid, 2u, 255u, 128u, FMT4, g_quad[0], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT },
        { solid, 1u, 255u, 128u, FMT2, g_quad[1], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT },
        { clear, 2u, 255u, 128u, FMT4, g_quad[0], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_TRANSPARENT_EXT },
        { clear, 1u, 255u, 128u, FMT2, g_quad[1], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_TRANSPARENT_EXT },
        { solid, 2u, 127u, 64u, FMT4, g_quad[0], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_TRANSPARENT_EXT },
        { split, 2u, 255u, 0u, FMT4, g_quad[0], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT },
        { split, 2u, 255u, 128u, FMT2, g_quad[0], VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT },
        { split, 2u, 255u, 200u, FMT4, point, VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_TRANSPARENT_EXT },
        { solid, 2u, 255u, 128u, FMT4, point, VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_OPAQUE_EXT },
        { clear, 2u, 255u, 128u, FMT4, nan_uv, VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT },
        { clear, 2u, 255u, 128u, FMT4, far_uv, VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT },
        { solid, 2u, 255u, 128u, FMT4, wide, VK_OPACITY_MICROMAP_SPECIAL_INDEX_FULLY_UNKNOWN_OPAQUE_EXT },
    };
    for (uint32_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        const MalphasOmmAlphaMask m = { cases[i].a, cases[i].dim, cases[i].dim, cases[i].base, cases[i].cutoff };
        for (uint32_t level = 0u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
            uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS];
            if (malphas_omm_classify_triangle(&m, cases[i].uv, level, cases[i].format, states) != cases[i].want) {
                fprintf(stderr, "FAIL special index case %u at level %u\n", i, level);
                return 1;
            }
        }
    }
    uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS];
    const MalphasOmmAlphaMask leaf = { g_leaf, DIM, DIM, 255u, 128u };
    CHECK(malphas_omm_classify_triangle(&leaf, g_quad[0], 5u, FMT4, states) == MALPHAS_OMM_MIXED, "the leaf stays indexed");
    printf("PASS OMM SPECIAL INDEX | uniform, equal to cutoff, degenerate, non-finite and oversized UVs\n");
    return 0;
}

/* Bakes the leaf quad and returns the packed bytes. counts holds the four states over both triangles. */
static uint32_t bake_leaf(uint32_t level, uint32_t format, uint32_t counts[4]) {
    const MalphasOmmAlphaMask leaf = { g_leaf, DIM, DIM, 255u, 128u };
    uint32_t bytes = 0u;
    memset(counts, 0, 4u * sizeof(counts[0]));
    for (uint32_t t = 0u; t < 2u; ++t) {
        uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS], packed[MALPHAS_OMM_MAX_MICRO_TRIS / 4u];
        (void)malphas_omm_classify_triangle(&leaf, g_quad[t], level, format, states);
        for (uint32_t i = 0u; i < malphas_omm_micro_tri_count(level); ++i) ++counts[states[i]];
        bytes += malphas_omm_pack_subdivision(states, level, format, packed, sizeof(packed));
    }
    return bytes;
}

static int test_leaf_rates(void) {
    for (uint32_t level = 0u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
        uint32_t c[4];
        const uint32_t bytes = bake_leaf(level, FMT4, c), total = c[0] + c[1] + c[2] + c[3];
        printf("  leaf L%u | %4u bytes | opaque %5.1f%% transparent %5.1f%% unknown %5.1f%%\n", level, bytes,
               100.0 * c[1] / total, 100.0 * c[0] / total, 100.0 * (c[2] + c[3]) / total);
        CHECK(level < 5u || c[0] + c[1] > c[2] + c[3], "level 5 resolves most of the leaf quad");
    }
    return 0;
}

/* The expected hash comes from Pillow's BC7 decoder, one block at a time, over the same blocks. */
static int test_bc7(void) {
    uint32_t state = 0x2545F491u, hash = 0x811c9dc5u;
    for (uint32_t i = 0u; i < 4096u; ++i) {
        uint8_t block[16], alpha[16];
        for (uint32_t b = 0u; b < 16u; ++b) {
            if (b % 4u == 0u) { state ^= state << 13u; state ^= state >> 17u; state ^= state << 5u; }
            block[b] = (uint8_t)(state >> (b % 4u * 8u));
        }
        block[0] = (uint8_t)((block[0] & ~((2u << (i & 7u)) - 1u)) | 1u << (i & 7u));
        malphas_omm_bc7_alpha(block, alpha);
        for (uint32_t t = 0u; t < 16u; ++t) hash = (hash ^ alpha[t]) * 0x01000193u;
    }
    CHECK(hash == 0x143db538u, "alpha matches the reference decoder in modes 0 to 7");
    printf("PASS OMM BC7 | 4096 blocks over all modes\n");
    return 0;
}

/* ---- A pack with a leaf material, and a device that only counts objects ---- */

enum { MESHES = 6 };
static const MinstRecord64 g_insts[7] = {
    { .mesh_id = 0u, .material_id = 1u }, { .mesh_id = 1u, .material_id = 1u }, { .mesh_id = 2u, .material_id = 1u },
    { .mesh_id = 2u, .material_id = 2u }, { .mesh_id = 3u, .material_id = 1u }, { .mesh_id = 4u, .material_id = 1u },
    { .mesh_id = 5u, .material_id = 2u }
};
static uint8_t g_leaf_rgba[DIM * DIM * 4];

int32_t malphas_mpak_find_path(const MalphasMpakView* view, const char* path, MalphasMpakSlice* out) {
    (void)view;
    memset(out, 0, sizeof(*out));
    return strcmp(path, "instances.minst") && strcmp(path, "skin/3.mskin") && strcmp(path, "tex/0_albedo.mtex") ? -1 : 0;
}
int32_t malphas_minst_parse(const uint8_t* data, size_t size, const MinstRecord64** insts, uint32_t* count) {
    (void)data; (void)size;
    *insts = g_insts;
    *count = 7u;
    return 0;
}
int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) {
    (void)data; (void)size;
    memset(out, 0, sizeof(*out));
    out->header.width = out->header.height = DIM;
    out->header.format = MALPHAS_MTEX_FMT_RGBA8_SRGB;
    out->mip_data = g_leaf_rgba;
    return 0;
}
static void run_serial(void* job, void* ctx, uint32_t count, uint32_t grain) {
    MalphasJobFn fn;
    memcpy(&fn, &job, sizeof(fn));
    for (uint32_t i = 0u; i < count; i += grain) fn(ctx, i, i + grain, 0u);
}

static int g_live, g_fail_micromap, g_fail_blas, g_attached, g_micromap_builds;
static uint32_t g_usage;
int32_t malphas_vk_create_bda_buffer_ex(MalphasVkRenderer* r, VkDeviceSize size, VkFlags usage, VkFlags pref, VkFlags req,
                                        uint32_t map_cpu, BdaBuffer* out) {
    (void)r; (void)usage; (void)pref; (void)req;
    memset(out, 0, sizeof(*out));
    out->size = size;
    out->buf = (VkBuffer)++g_live;
    out->bda = 0x1040u; /* aligned to 64 bytes only */
    if (map_cpu) out->mapped = calloc(1u, (size_t)size);
    return map_cpu && !out->mapped ? -1 : 0;
}
void malphas_vk_destroy_bda_buffer(MalphasVkRenderer* r, BdaBuffer* b) {
    (void)r;
    if (b->buf) --g_live;
    free(b->mapped);
    memset(b, 0, sizeof(*b));
}
VkShaderModule malphas_vk_load_spv_module(MalphasVkRenderer* r, const char* dir, const char* file) {
    (void)r; (void)dir; (void)file; return 0;
}
static VkResult VK_CALL mock_create_as(VkDevice d, const VkAccelerationStructureCreateInfoKHR* ci, const void* a, VkAccelerationStructureKHR* out) {
    (void)d; (void)a;
    if (g_fail_blas && ci->type == VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR) return -1;
    *out = 7u; ++g_live;
    return VK_SUCCESS;
}
static void VK_CALL mock_destroy_as(VkDevice d, VkAccelerationStructureKHR as, const void* a) { (void)d; (void)as; (void)a; --g_live; }
static void VK_CALL mock_as_sizes(VkDevice d, uint32_t type, const VkAccelerationStructureBuildGeometryInfoKHR* info,
                                  const uint32_t* count, VkAccelerationStructureBuildSizesInfoKHR* out) {
    (void)d; (void)type; (void)info; (void)count;
    out->accelerationStructureSize = out->buildScratchSize = out->updateScratchSize = 256u;
}
static VkDeviceAddress VK_CALL mock_as_bda(VkDevice d, const VkAccelerationStructureDeviceAddressInfoKHR* i) { (void)d; (void)i; return 256u; }
static void VK_CALL mock_build_as(VkCommandBuffer cb, uint32_t n, const VkAccelerationStructureBuildGeometryInfoKHR* info,
                                  const VkAccelerationStructureBuildRangeInfoKHR* const* ranges) {
    (void)cb; (void)ranges;
    for (uint32_t i = 0u; i < n; ++i) {
        const VkAccelerationStructureTrianglesOpacityMicromapEXT* omm =
            (const VkAccelerationStructureTrianglesOpacityMicromapEXT*)info[i].pGeometries->geometry.triangles.pNext;
        if (!omm) continue;
        g_attached |= 1 << i;
        for (uint32_t u = 0u; u < omm->usageCountsCount; ++u) g_usage += omm->pUsageCounts[u].count;
    }
}
static void VK_CALL mock_update_sets(VkDevice d, uint32_t n, const VkWriteDescriptorSet* w, uint32_t c, const void* p) {
    (void)d; (void)n; (void)w; (void)c; (void)p;
}
static VkResult VK_CALL mock_reset(VkCommandBuffer cb, VkFlags f) { (void)cb; (void)f; return VK_SUCCESS; }
static VkResult VK_CALL mock_begin(VkCommandBuffer cb, const VkCommandBufferBeginInfo* i) { (void)cb; (void)i; return VK_SUCCESS; }
static VkResult VK_CALL mock_end(VkCommandBuffer cb) { (void)cb; return VK_SUCCESS; }
static VkResult VK_CALL mock_submit(VkQueue q, uint32_t n, const VkSubmitInfo* s, VkFence f) { (void)q; (void)n; (void)s; (void)f; return VK_SUCCESS; }
static VkResult VK_CALL mock_idle(VkDevice d) { (void)d; return VK_SUCCESS; }
static void VK_CALL mock_barrier(VkCommandBuffer cb, const VkDependencyInfo* d) { (void)cb; (void)d; }
static VkResult VK_CALL mock_create_micromap(VkDevice d, const VkMicromapCreateInfoEXT* i, const void* a, VkMicromapEXT* out) {
    (void)d; (void)i; (void)a;
    if (g_fail_micromap) return -1;
    *out = 9u; ++g_live;
    return VK_SUCCESS;
}
static void VK_CALL mock_destroy_micromap(VkDevice d, VkMicromapEXT m, const void* a) { (void)d; (void)m; (void)a; --g_live; }
static void VK_CALL mock_build_micromap(VkCommandBuffer cb, uint32_t n, const VkMicromapBuildInfoEXT* i) {
    (void)cb;
    if (!((i->data.deviceAddress | i->triangleArray.deviceAddress | i->scratchData.deviceAddress) & 255u)) g_micromap_builds += (int)n;
}
static void VK_CALL mock_micromap_sizes(VkDevice d, uint32_t t, const VkMicromapBuildInfoEXT* i, VkMicromapBuildSizesInfoEXT* out) {
    (void)d; (void)t; (void)i;
    out->micromapSize = out->buildScratchSize = 256u;
}

static int test_scene(void) {
    static const uint32_t indices[6] = { 0u, 1u, 2u, 3u, 4u, 5u };
    const uint32_t leaf_flags = MALPHAS_MAT_FLAG_HAS_ALBEDO | MALPHAS_MAT_FLAG_ALPHA_MASK | 128u << 8u | 255u << 16u;
    const GpuMaterialTexInfo16 infos[2] = { { 1u, 0u, 1.0f, leaf_flags }, { 2u, 0u, 1.0f, MALPHAS_MAT_FLAG_HAS_ALBEDO } };
    const MalphasMpakView mpak = { 0 };
    GpuVertexAttr32 attrs[6];
    MalphasOmmMesh meshes[MESHES];
    memset(attrs, 0, sizeof(attrs));
    for (uint32_t v = 0u; v < 6u; ++v) memcpy(attrs[v].uv, &g_quad[v / 3u][v % 3u * 2u], 8u);
    for (uint32_t i = 0u; i < DIM * DIM; ++i) g_leaf_rgba[i * 4u + 3u] = g_leaf[i];
    for (uint32_t m = 0u; m < MESHES; ++m) meshes[m] = (MalphasOmmMesh){ attrs, indices, 6u, m == 4u };

    MalphasOmmSet set;
    CHECK(malphas_omm_set_gather(&set, &mpak, meshes, MESHES, infos, 2u, 12u), "the leaf meshes are gathered");
    malphas_omm_set_bake(&set, run_serial);
    /* Mesh 2 has two materials, 3 has a skin, 4 is drawn by the forward pass and 5 is opaque. */
    CHECK(set.mesh_first[0] == 1u && set.mesh_first[1] == 3u, "both leaf meshes take part");
    for (uint32_t m = 2u; m < MESHES; ++m) CHECK(set.mesh_first[m] == 0u, "the other meshes keep the shader test");
    CHECK(set.triangle_count == 2u && set.prim_count == 4u && set.prims[1] == set.prims[3], "equal triangles share an entry");
    uint8_t states[MALPHAS_OMM_MAX_MICRO_TRIS], packed[MALPHAS_OMM_MAX_MICRO_TRIS / 4u];
    const MalphasOmmAlphaMask leaf = { g_leaf, DIM, DIM, 255u, 128u };
    const MalphasOmmTriangle* t = &set.triangles[1];
    (void)malphas_omm_classify_triangle(&leaf, g_quad[1], t->level, FMT4, states);
    CHECK(memcmp(packed, set.data + t->data_offset, malphas_omm_pack_subdivision(states, t->level, FMT4, packed, sizeof(packed))) == 0,
          "the set holds the bake of the decoded texture");

    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(*r));
    GpuMeshAsset assets[MESHES];
    VkAccelerationStructureKHR blas[MALPHAS_RT_MAX_BLAS] = { 0 };
    uint64_t blas_bda[MALPHAS_RT_MAX_BLAS] = { 0 };
    BdaBuffer blas_buf[MALPHAS_RT_MAX_BLAS];
    uint32_t vcounts[MESHES];
    CHECK(r, "alloc");
    memset(assets, 0, sizeof(assets));
    memset(blas_buf, 0, sizeof(blas_buf));
    for (uint32_t m = 0u; m < MESHES; ++m) assets[m].index_count = vcounts[m] = 6u;
    r->device = (VkDevice)0x1; r->rt_enabled = 1u; r->mesh_count = MESHES; r->mesh_vcounts = vcounts;
    r->rt_blas = blas; r->rt_blas_bda = blas_bda; r->buf_rt_blas = blas_buf; r->buf_mesh_assets.mapped = assets;
    r->create_as = mock_create_as; r->destroy_as = mock_destroy_as; r->get_as_sizes = mock_as_sizes; r->get_as_bda = mock_as_bda;
    r->cmd_build_as = mock_build_as; r->update_desc_sets = mock_update_sets; r->reset_cmd_buf = mock_reset;
    r->begin_cmd_buf = mock_begin; r->end_cmd_buf = mock_end; r->queue_submit = mock_submit; r->device_wait_idle = mock_idle;
    r->cmd_barrier2 = mock_barrier;
    r->omm.vkCreateMicromapEXT = mock_create_micromap; r->omm.vkDestroyMicromapEXT = mock_destroy_micromap;
    r->omm.vkCmdBuildMicromapsEXT = mock_build_micromap; r->omm.vkGetMicromapBuildSizesEXT = mock_micromap_sizes;

    /* TLAS with 3 buffers, then each BLAS with its buffer, the table, and the micromap with its buffer. */
    const int plain = 4 + 2 * MESHES + 1;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0 && g_live == plain && g_attached == 0, "no set, no micromap");
    r->rt_omm_set = &set;
    for (int i = 0; i < 2; ++i) {
        CHECK(malphas_vk_rt_rebuild_blas(r) == 0 && g_live == plain + 2, "a rebuild replaces the micromap");
    }
    CHECK(g_attached == 3 && g_usage == 8u && g_micromap_builds == 2, "only the leaf meshes use it, with aligned inputs");
    g_attached = 0; g_fail_micromap = 1;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0 && g_live == plain && g_attached == 0, "a failed micromap leaves plain BLASes");
    g_fail_micromap = 0; g_fail_blas = 1;
    CHECK(malphas_vk_rt_rebuild_blas(r) != 0 && g_live == 4, "a failed BLAS releases the micromap");
    g_fail_blas = 0;
    CHECK(malphas_vk_rt_rebuild_blas(r) == 0 && g_live == plain + 2, "the next build recovers");
    malphas_vk_rt_destroy(r);
    CHECK(g_live == 0, "destroy releases every object");
    free(r);
    malphas_omm_set_free(&set);
    printf("PASS OMM SCENE | material filter, shared entries, BLAS attachment and lifetime\n");
    return 0;
}

static void* load_gipa(void) {
#if defined(_WIN32)
    HMODULE lib = LoadLibraryA("vulkan-1.dll");
    return lib ? (void*)GetProcAddress(lib, "vkGetInstanceProcAddr") : NULL;
#elif defined(__APPLE__)
    void* lib = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
    return lib ? dlsym(lib, "vkGetInstanceProcAddr") : NULL;
#else
    void* lib = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    return lib ? dlsym(lib, "vkGetInstanceProcAddr") : NULL;
#endif
}

/* Creates and destroys a leaf micromap at each level the baker supports. */
static int run_device(PFN_vkGetInstanceProcAddr gipa, VkInstance inst, VkPhysicalDevice phys, PalVkOmmCaps* caps) {
    static const char* const exts[4] = {
        "VK_KHR_acceleration_structure", "VK_KHR_deferred_host_operations", "VK_KHR_synchronization2",
        VK_EXT_OPACITY_MICROMAP_EXTENSION_NAME
    };
    VkPhysicalDeviceOpacityMicromapFeaturesEXT f_omm = {
        VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_OPACITY_MICROMAP_FEATURES_EXT, 0u, NULL, VK_TRUE, VK_FALSE, VK_FALSE, 0u
    };
    VkPhysicalDeviceAccelerationStructureFeaturesKHR f_as;
    memset(&f_as, 0, sizeof(f_as));
    f_as.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR;
    f_as.pNext = &f_omm;
    f_as.accelerationStructure = VK_TRUE;
    VkPhysicalDeviceVulkan12Features f12;
    memset(&f12, 0, sizeof(f12));
    f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES;
    f12.pNext = &f_as;
    f12.fields[9]  = VK_TRUE; /* descriptorIndexing */
    f12.fields[38] = VK_TRUE; /* bufferDeviceAddress */
    const float priority = 1.0f;
    VkDeviceQueueCreateInfo qci;
    memset(&qci, 0, sizeof(qci));
    qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qci.queueCount = 1u;
    qci.pQueuePriorities = &priority;
    VkDeviceCreateInfo dci;
    memset(&dci, 0, sizeof(dci));
    dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.pNext = &f12;
    dci.queueCreateInfoCount = 1u;
    dci.pQueueCreateInfos = &qci;
    dci.enabledExtensionCount = 4u;
    dci.ppEnabledExtensionNames = exts;
    VkDevice dev = NULL;
    CHECK(((PFN_vkCreateDevice)gipa(inst, "vkCreateDevice"))(phys, &dci, NULL, &dev) == VK_SUCCESS, "vkCreateDevice");

    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)gipa(inst, "vkGetDeviceProcAddr");
    PFN_vkCreateBuffer create_buffer = (PFN_vkCreateBuffer)gdpa(dev, "vkCreateBuffer");
    PFN_vkDestroyBuffer destroy_buffer = (PFN_vkDestroyBuffer)gdpa(dev, "vkDestroyBuffer");
    PFN_vkGetBufferMemoryRequirements get_req = (PFN_vkGetBufferMemoryRequirements)gdpa(dev, "vkGetBufferMemoryRequirements");
    PFN_vkAllocateMemory alloc_mem = (PFN_vkAllocateMemory)gdpa(dev, "vkAllocateMemory");
    PFN_vkBindBufferMemory bind_mem = (PFN_vkBindBufferMemory)gdpa(dev, "vkBindBufferMemory");
    PFN_vkFreeMemory free_mem = (PFN_vkFreeMemory)gdpa(dev, "vkFreeMemory");
    malphas_vk_omm_load_dispatch(gdpa, dev, caps);
    CHECK(caps->supported && caps->vkCmdBuildMicromapsEXT, "the device exports the micromap commands");

    for (uint32_t format = FMT2; format <= FMT4; ++format) {
        for (uint32_t level = 0u; level <= MALPHAS_OMM_MAX_LEVEL; ++level) {
            uint32_t counts[4];
            const uint32_t input = bake_leaf(level, format, counts);
            const VkMicromapUsageEXT usage = { 2u, level, format };
            VkMicromapBuildInfoEXT info;
            memset(&info, 0, sizeof(info));
            info.sType = VK_STRUCTURE_TYPE_MICROMAP_BUILD_INFO_EXT;
            info.flags = VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT;
            info.usageCountsCount = 1u;
            info.pUsageCounts = &usage;
            info.triangleArrayStride = sizeof(VkMicromapTriangleEXT);
            VkMicromapBuildSizesInfoEXT sizes;
            memset(&sizes, 0, sizeof(sizes));
            sizes.sType = VK_STRUCTURE_TYPE_MICROMAP_BUILD_SIZES_INFO_EXT;
            caps->vkGetMicromapBuildSizesEXT(dev, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &info, &sizes);
            CHECK(sizes.micromapSize > 0u, "the driver reports a micromap size");

            VkBufferCreateInfo bci;
            memset(&bci, 0, sizeof(bci));
            bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            bci.size = sizes.micromapSize;
            bci.usage = VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT;
            VkBuffer buffer = 0;
            CHECK(create_buffer(dev, &bci, NULL, &buffer) == VK_SUCCESS, "vkCreateBuffer");
            VkMemoryRequirements req;
            get_req(dev, buffer, &req);
            VkMemoryAllocateInfo mai;
            memset(&mai, 0, sizeof(mai));
            mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
            mai.allocationSize = req.size;
            while (!(req.memoryTypeBits >> mai.memoryTypeIndex & 1u)) ++mai.memoryTypeIndex;
            VkDeviceMemory memory = 0;
            CHECK(alloc_mem(dev, &mai, NULL, &memory) == VK_SUCCESS, "vkAllocateMemory");
            CHECK(bind_mem(dev, buffer, memory, 0u) == VK_SUCCESS, "vkBindBufferMemory");

            VkMicromapCreateInfoEXT mci;
            memset(&mci, 0, sizeof(mci));
            mci.sType = VK_STRUCTURE_TYPE_MICROMAP_CREATE_INFO_EXT;
            mci.buffer = buffer;
            mci.size = sizes.micromapSize;
            VkMicromapEXT micromap = 0;
            CHECK(caps->vkCreateMicromapEXT(dev, &mci, NULL, &micromap) == VK_SUCCESS && micromap, "vkCreateMicromapEXT");
            printf("  %u-state L%u | input %3u B, micromap %5llu B, build scratch %5llu B\n", 1u << format, level, input,
                   (unsigned long long)sizes.micromapSize, (unsigned long long)sizes.buildScratchSize);
            caps->vkDestroyMicromapEXT(dev, micromap, NULL);
            destroy_buffer(dev, buffer, NULL);
            free_mem(dev, memory, NULL);
        }
    }
    ((PFN_vkDestroyDevice)gdpa(dev, "vkDestroyDevice"))(dev, NULL);
    return 0;
}

static int test_live_device(void) {
    void* symbol = load_gipa();
    PFN_vkGetInstanceProcAddr gipa = NULL;
    memcpy(&gipa, &symbol, sizeof(gipa));
    if (!gipa) { printf("SKIP OMM DEVICE | no Vulkan loader\n"); return 0; }
    VkApplicationInfo app;
    memset(&app, 0, sizeof(app));
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.apiVersion = VK_MAKE_API_VERSION(0, 1, 3, 0);
    VkInstanceCreateInfo ici;
    memset(&ici, 0, sizeof(ici));
    ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ici.pApplicationInfo = &app;
    VkInstance inst = NULL;
    if (((PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance"))(&ici, NULL, &inst) != VK_SUCCESS) {
        printf("SKIP OMM DEVICE | no Vulkan driver\n");
        return 0;
    }
    PFN_vkEnumerateDeviceExtensionProperties enum_exts =
        (PFN_vkEnumerateDeviceExtensionProperties)gipa(inst, "vkEnumerateDeviceExtensionProperties");
    VkPhysicalDevice devs[8];
    uint32_t dev_count = 8u, tested = 0u;
    int rc = 0;
    if (((PFN_vkEnumeratePhysicalDevices)gipa(inst, "vkEnumeratePhysicalDevices"))(inst, &dev_count, devs) < 0) dev_count = 0u;
    for (uint32_t d = 0u; d < dev_count && rc == 0; ++d) {
        VkPhysicalDeviceProperties props;
        ((PFN_vkGetPhysicalDeviceProperties)gipa(inst, "vkGetPhysicalDeviceProperties"))(devs[d], &props);
        uint32_t ext_count = 0u;
        CHECK(enum_exts(devs[d], NULL, &ext_count, NULL) == VK_SUCCESS, "count device extensions");
        VkExtensionProperties* exts = (VkExtensionProperties*)calloc(ext_count + 1u, sizeof(*exts));
        CHECK(exts && enum_exts(devs[d], NULL, &ext_count, exts) == VK_SUCCESS, "list device extensions");
        PalVkOmmCaps caps, zero;
        memset(&caps, 0xff, sizeof(caps));
        memset(&zero, 0, sizeof(zero));
        const uint32_t supported = malphas_vk_omm_probe(gipa, inst, devs[d], exts, ext_count, &caps);
        free(exts);
        if (!supported) {
            CHECK(memcmp(&caps, &zero, sizeof(caps)) == 0, "an unsupported device leaves the caps zero");
            printf("  %s: no %s\n", props.deviceName, VK_EXT_OPACITY_MICROMAP_EXTENSION_NAME);
            continue;
        }
        printf("  %s: 2-state up to L%u, 4-state up to L%u\n", props.deviceName, caps.max_2state_subdiv, caps.max_4state_subdiv);
        CHECK(caps.max_2state_subdiv >= MALPHAS_OMM_MAX_LEVEL && caps.max_4state_subdiv >= MALPHAS_OMM_MAX_LEVEL,
              "the device accepts every baked level");
        rc = run_device(gipa, inst, devs[d], &caps);
        ++tested;
    }
    ((PFN_vkDestroyInstance)gipa(inst, "vkDestroyInstance"))(inst, NULL);
    if (rc == 0) printf("%s OMM DEVICE | %u of %u devices built micromap objects\n", tested ? "PASS" : "SKIP", tested, dev_count);
    return rc;
}

static int test_empty_gather(void) {
    MalphasOmmSet s;
    MalphasMpakView empty_pak;
    memset(&empty_pak, 0, sizeof(empty_pak));
    CHECK(malphas_omm_set_gather(&s, &empty_pak, NULL, 0u, NULL, 0u, 3u) == 0, "empty mesh/mat counts");
    CHECK(malphas_omm_set_gather(&s, &empty_pak, NULL, 1u, NULL, 0u, 3u) == 0, "zero material count");
    CHECK(malphas_omm_set_gather(&s, &empty_pak, NULL, 0u, NULL, 1u, 3u) == 0, "zero mesh count");
    malphas_omm_set_free(&s);
    return 0;
}

int main(void) {
    make_masks();
    if (test_curve() || test_packing() || test_conservative() || test_special_indices() || test_leaf_rates() ||
        test_bc7() || test_scene() || test_empty_gather()) return 1;
    DRIVER_LEAKS_BEGIN();
    const int rc = test_live_device();
    DRIVER_LEAKS_END();
    return rc;
}
