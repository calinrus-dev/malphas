#include "pal_bench.h"
#include "vk_alloc.h"
#include "vk_graph.h"
#include "vk_mesh.h"
#include "vk_tex.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../shaders/sdf_distance.slang"

typedef struct MockMemBlock {
    uint64_t handle;
    uint64_t size;
    uint8_t* bytes;
    uint32_t mem_type;
    uint32_t bda_flag;
    uint32_t mapped;
    uint32_t alive;
} MockMemBlock;

typedef struct MockBackendCtx {
    MockMemBlock blocks[256];
    uint32_t     count;
    uint32_t     live_blocks;
    uint64_t     next_handle;
    uint64_t     live_bytes;
} MockBackendCtx;

static int32_t mock_alloc(void* ctx, uint32_t mem_type, uint64_t size, uint32_t bda, uint64_t* out) {
    MockBackendCtx* m = (MockBackendCtx*)ctx;
    for (uint32_t i = 0u; i < 256u; ++i) {
        if (!m->blocks[i].alive) {
            uint8_t* raw = (uint8_t*)calloc(1u, (size_t)size);
            if (!raw) return -1;
            m->next_handle += 1ULL;
            m->blocks[i].handle   = 0xAA000000ULL + m->next_handle;
            m->blocks[i].size     = size;
            m->blocks[i].bytes    = raw;
            m->blocks[i].mem_type = mem_type;
            m->blocks[i].bda_flag = bda;
            m->blocks[i].mapped   = 0u;
            m->blocks[i].alive    = 1u;
            m->live_blocks       += 1u;
            m->live_bytes        += size;
            if (i >= m->count) m->count = i + 1u;
            *out = m->blocks[i].handle;
            return 0;
        }
    }
    return -2;
}

static void mock_free(void* ctx, uint64_t handle) {
    MockBackendCtx* m = (MockBackendCtx*)ctx;
    for (uint32_t i = 0u; i < m->count; ++i) {
        if (m->blocks[i].alive && m->blocks[i].handle == handle) {
            if (m->blocks[i].mapped) {
                fprintf(stderr, "FAIL: freed still-mapped block 0x%llx\n", (unsigned long long)handle);
                exit(1);
            }
            free(m->blocks[i].bytes);
            m->live_bytes  -= m->blocks[i].size;
            m->live_blocks -= 1u;
            memset(&m->blocks[i], 0, sizeof(MockMemBlock));
            return;
        }
    }
    fprintf(stderr, "FAIL: double-free or unknown handle 0x%llx\n", (unsigned long long)handle);
    exit(1);
}

static int32_t mock_map(void* ctx, uint64_t handle, uint64_t size, void** out_ptr) {
    MockBackendCtx* m = (MockBackendCtx*)ctx;
    for (uint32_t i = 0u; i < m->count; ++i) {
        if (m->blocks[i].alive && m->blocks[i].handle == handle) {
            if (size > m->blocks[i].size || m->blocks[i].mapped) return -1;
            m->blocks[i].mapped = 1u;
            *out_ptr = m->blocks[i].bytes;
            return 0;
        }
    }
    return -2;
}

static void mock_unmap(void* ctx, uint64_t handle) {
    MockBackendCtx* m = (MockBackendCtx*)ctx;
    for (uint32_t i = 0u; i < m->count; ++i) {
        if (m->blocks[i].alive && m->blocks[i].handle == handle) {
            m->blocks[i].mapped = 0u;
            return;
        }
    }
}

static uint32_t xorshift32(uint32_t* s) {
    uint32_t x = *s;
    x ^= x << 13u;
    x ^= x >> 17u;
    x ^= x << 5u;
    *s = x;
    return x;
}

#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); return 1; } } while (0)

static int check_no_overlap(const MalphasVramAlloc* arr, uint32_t n, const MalphasVramAlloc* cand) {
    for (uint32_t i = 0u; i < n; ++i) {
        if (arr[i].device_memory == 0ULL || arr[i].device_memory != cand->device_memory) continue;
        uint64_t a0 = arr[i].offset, a1 = a0 + arr[i].size;
        uint64_t b0 = cand->offset,  b1 = b0 + cand->size;
        if (a0 < b1 && b0 < a1) return 0;
    }
    return 1;
}

int main(void) {
    /* The encoder omits -128. Neighboring packed bytes must not affect the sample. */
    for (uint32_t lane = 0u; lane < 4u; ++lane) {
        const uint32_t shift = lane * 8u;
        for (int q = -127; q <= 127; ++q) {
            uint32_t word = (0x1234ABCDu & ~(0xFFu << shift)) | (((uint32_t)q & 255u) << shift);
            CHECK(fabsf(sdf_decode_snorm8(word, lane) - (float)q / 127.0f) < 1e-7f, "SDF SNORM8");
        }
    }

    MockBackendCtx mock;
    memset(&mock, 0, sizeof(mock));
    MalphasVkMemBackend be = { mock_alloc, mock_free, mock_map, mock_unmap, &mock };

    MalphasVramAllocator va;
    CHECK(malphas_vram_init(&va, &be, 4ULL * 1024ULL * 1024ULL, 2ULL * 1024ULL * 1024ULL) == 0, "init");

    /* 1. Alignment & disjoint-class isolation test (256 B .. 65536 B), including UMA same-mem_type dev+host */
    static const uint64_t aligns[6] = { 16ULL, 256ULL, 512ULL, 4096ULL, 16384ULL, 65536ULL };
    MalphasVramAlloc linear_a[6];
    MalphasVramAlloc linear_dev_a[6];
    MalphasVramAlloc optimal_a[6];
    for (uint32_t i = 0u; i < 6u; ++i) {
        uint64_t req_sz = 300ULL + (uint64_t)i * 7777ULL;
        CHECK(malphas_vram_alloc(&va, 0u, MALPHAS_VRAM_CLASS_LINEAR_DEV, req_sz, aligns[i],
                                 MALPHAS_VRAM_ALLOC_FLAG_BDA, &linear_dev_a[i]) == 0, "linear_dev alloc");
        CHECK(linear_dev_a[i].mapped == NULL, "linear_dev unmapped");
        CHECK(malphas_vram_alloc(&va, 0u, MALPHAS_VRAM_CLASS_LINEAR_HOST, req_sz, aligns[i],
                                 MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS | MALPHAS_VRAM_ALLOC_FLAG_BDA, &linear_a[i]) == 0, "linear_host alloc");
        uint64_t eff = aligns[i] < 256ULL ? 256ULL : aligns[i];
        CHECK((linear_a[i].offset & (eff - 1ULL)) == 0ULL, "linear alignment");
        CHECK(linear_a[i].mapped != NULL, "host_vis mapped even on same UMA mem_type");
        memset(linear_a[i].mapped, (int)(0x20u + i), (size_t)req_sz);

        CHECK(malphas_vram_alloc(&va, 0u, MALPHAS_VRAM_CLASS_OPTIMAL, req_sz, aligns[i], 0u, &optimal_a[i]) == 0, "optimal alloc");
        CHECK((optimal_a[i].offset & (eff - 1ULL)) == 0ULL, "optimal alignment");
        CHECK(optimal_a[i].device_memory != linear_a[i].device_memory &&
              optimal_a[i].device_memory != linear_dev_a[i].device_memory, "linear vs optimal separate VkDeviceMemory");
    }
    CHECK(malphas_vram_validate(&va) == 0, "validate after alignment test");
    for (uint32_t i = 0u; i < 6u; ++i) {
        uint8_t* ptr = (uint8_t*)linear_a[i].mapped;
        CHECK(ptr[0] == (uint8_t)(0x20u + i) && ptr[299] == (uint8_t)(0x20u + i), "no memory stomp");
        malphas_vram_free(&va, &linear_a[i]);
        malphas_vram_free(&va, &linear_dev_a[i]);
        malphas_vram_free(&va, &optimal_a[i]);
    }
    CHECK(malphas_vram_validate(&va) == 0, "validate after alignment free");

    /* 2. 50-cycle scene load/unload churn (0 byte growth + 0 overlap + coalescing) */
    uint32_t rng = 0x13579BDFu;
    uint64_t baseline_reserved = 0ULL;
    MalphasVramAlloc slots[128];
    memset(slots, 0, sizeof(slots));

    for (uint32_t cycle = 0u; cycle < 50u; ++cycle) {
        for (uint32_t s = 0u; s < 128u; ++s) {
            uint64_t sz = 256ULL + (uint64_t)(xorshift32(&rng) % 65536u);
            uint64_t al = 1ULL << (8u + (xorshift32(&rng) % 9u)); /* 256 B .. 65536 B */
            uint32_t cls = (s & 1u) ? MALPHAS_VRAM_CLASS_OPTIMAL : MALPHAS_VRAM_CLASS_LINEAR_HOST;
            uint32_t flg = (cls == MALPHAS_VRAM_CLASS_LINEAR_HOST)
                ? (MALPHAS_VRAM_ALLOC_FLAG_HOST_VIS | MALPHAS_VRAM_ALLOC_FLAG_BDA) : 0u;
            MalphasVramAlloc a;
            CHECK(malphas_vram_alloc(&va, cls == MALPHAS_VRAM_CLASS_LINEAR_HOST ? 1u : 0u, cls, sz, al, flg, &a) == 0, "cycle alloc");
            CHECK((a.offset & (al - 1ULL)) == 0ULL, "cycle align");
            CHECK(check_no_overlap(slots, 128u, &a), "zero overlap");
            slots[s] = a;
        }
        CHECK(malphas_vram_validate(&va) == 0, "validate mid-cycle");

        /* Free in pseudo-random order to stress left/right/both-side coalescing */
        for (uint32_t k = 0u; k < 128u; ++k) {
            uint32_t idx = (k * 37u + cycle * 13u) & 127u;
            malphas_vram_free(&va, &slots[idx]);
        }
        CHECK(malphas_vram_validate(&va) == 0, "validate post-cycle");

        MalphasVramStats st;
        malphas_vram_get_stats(&va, &st);
        CHECK(st.used_bytes == 0ULL && st.active_allocations == 0u, "zero used after cycle");
        if (cycle == 0u) {
            baseline_reserved = st.reserved_bytes;
        } else {
            CHECK(st.reserved_bytes == baseline_reserved, "zero byte growth across 50 load/unload cycles");
        }
    }

    /* 3. Dedicated oversized allocation + transient Render Graph aliasing heap */
    MalphasVramAlloc big;
    CHECK(malphas_vram_alloc(&va, 0u, MALPHAS_VRAM_CLASS_LINEAR_DEV, 3ULL * 1024ULL * 1024ULL, 256ULL,
                             MALPHAS_VRAM_ALLOC_FLAG_BDA, &big) == 0, "dedicated alloc");
    CHECK((big.flags & MALPHAS_VRAM_ALLOC_FLAG_DEDICATED) != 0u, "dedicated flag set");
    malphas_vram_free(&va, &big);

    uint64_t tr_mem1 = 0ULL, tr_mem2 = 0ULL;
    CHECK(malphas_vram_transient_ensure(&va, 0u, 1024ULL * 1024ULL, 0u, &tr_mem1) == 0, "transient ensure 1");
    CHECK(malphas_vram_transient_ensure(&va, 0u, 512ULL * 1024ULL, 0u, &tr_mem2) == 0, "transient reuse");
    CHECK(tr_mem1 == tr_mem2, "transient heap reused without realloc");
    CHECK(malphas_vram_transient_ensure(&va, 0u, 2ULL * 1024ULL * 1024ULL, 0u, &tr_mem2) == 0, "transient grow");
    CHECK(tr_mem2 != 0ULL && tr_mem2 != tr_mem1, "transient grew cleanly");

    uint32_t trimmed = malphas_vram_trim(&va);
    CHECK(trimmed >= 2u, "trim released warm idle blocks");

    MalphasVramStats final_st;
    malphas_vram_get_stats(&va, &final_st);
    CHECK(final_st.used_bytes == 0ULL && final_st.active_allocations == 0u, "final zero active allocs");

    malphas_vram_destroy(&va);
    CHECK(mock.live_blocks == 0u && mock.live_bytes == 0ULL, "zero leaked device memory blocks");

    printf("PASS VK_ALLOC TLSF | 50-cycle churn zero-growth verified | allocs=%u frees=%u peak=%.2f MiB | 0 leaks\n",
           final_st.total_alloc_calls, final_st.total_free_calls,
           (double)final_st.peak_used_bytes / (1024.0 * 1024.0));

    /* 4. Pure C11 Render Graph compiler verification: dead-pass culling, minimal sync2, transient aliasing */
    MalphasRgPlan rg;
    malphas_rg_reset(&rg);
    const uint32_t r_a    = malphas_rg_add_resource(&rg, MALPHAS_RG_RES_IMAGE_COLOR, 0u, 2ULL << 20, 65536ULL, 1ULL, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_b    = malphas_rg_add_resource(&rg, MALPHAS_RG_RES_IMAGE_COLOR, 0u, 2ULL << 20, 65536ULL, 2ULL, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_c    = malphas_rg_add_resource(&rg, MALPHAS_RG_RES_IMAGE_COLOR, 0u, 2ULL << 20, 65536ULL, 3ULL, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_dead = malphas_rg_add_resource(&rg, MALPHAS_RG_RES_IMAGE_COLOR, 0u, 4ULL << 20, 65536ULL, 4ULL, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_swap = malphas_rg_add_resource(&rg, MALPHAS_RG_RES_SWAPCHAIN,   1u, 0ULL,       65536ULL, 5ULL, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);

    const uint32_t p0 = malphas_rg_add_pass(&rg, "GenA",   MALPHAS_RG_PASS_GRAPHICS, 0u);
    CHECK(malphas_rg_pass_use(&rg, p0, r_a, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "rg p0");

    const uint32_t p_dead = malphas_rg_add_pass(&rg, "DeadPass", MALPHAS_RG_PASS_GRAPHICS, 0u);
    CHECK(malphas_rg_pass_use(&rg, p_dead, r_dead, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "rg dead");

    const uint32_t p1 = malphas_rg_add_pass(&rg, "AtoB",   MALPHAS_RG_PASS_GRAPHICS, 0u);
    CHECK(malphas_rg_pass_use(&rg, p1, r_a, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED) == 0, "rg p1 r");
    CHECK(malphas_rg_pass_use(&rg, p1, r_b, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "rg p1 w");

    /* Read-after-read in identical layout on r_b should NOT emit a redundant image barrier */
    const uint32_t p2 = malphas_rg_add_pass(&rg, "ReadB1", MALPHAS_RG_PASS_GRAPHICS, 0u);
    CHECK(malphas_rg_pass_use(&rg, p2, r_b, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED) == 0, "rg p2 r");
    CHECK(malphas_rg_pass_use(&rg, p2, r_c, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "rg p2 w");

    const uint32_t p3 = malphas_rg_add_pass(&rg, "Final",  MALPHAS_RG_PASS_GRAPHICS, 0u);
    CHECK(malphas_rg_pass_use(&rg, p3, r_b, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED) == 0, "rg p3 r_b");
    CHECK(malphas_rg_pass_use(&rg, p3, r_c, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED) == 0, "rg p3 r_c");
    CHECK(malphas_rg_pass_use(&rg, p3, r_swap, MALPHAS_RG_USAGE_COLOR_WRITE) == 0, "rg p3 swap");

    CHECK(malphas_rg_compile(&rg) == 0, "rg compile");
    CHECK(rg.live_pass_count == 4u, "dead pass culled (4 of 5 live)");
    CHECK(rg.passes[p_dead].is_live == 0u && rg.resources[r_dead].is_live == 0u, "dead resource excluded");
    /* r_a dies at exec 1, r_c starts at exec 2 -> r_c MUST alias onto r_a's offset 0! */
    CHECK(rg.transient_unaliased_bytes == (6ULL << 20), "unaliased = 6 MiB");
    CHECK(rg.transient_peak_bytes == (4ULL << 20), "aliased peak = 4 MiB (33% VRAM saved)");
    CHECK(rg.resources[r_a].alias_offset == rg.resources[r_c].alias_offset, "r_c aliases r_a");
    /* p3 reads r_b again in SHADER_READ_ONLY_OPTIMAL (already transitioned in p2): only r_c + r_swap need barriers */
    CHECK(rg.passes[p3].barrier_count == 2u, "zero spurious read-read barrier on r_b");

    printf("PASS VK_GRAPH C11 | live=%u/%u barriers=%u transient_alias=%.1fMiB->%.1fMiB\n",
           rg.live_pass_count, rg.pass_count, rg.barrier_count,
           (double)rg.transient_unaliased_bytes / (1024.0 * 1024.0),
           (double)rg.transient_peak_bytes / (1024.0 * 1024.0));

    /* C11 MPAK / MMESH / MMAT binary parser + corruption rejection gate */
    {
        GpuMaterial32 def_mats[16];
        const uint32_t def_n = malphas_default_pbr_materials(def_mats, 16u);
        CHECK(def_n == 10u, "default pbr material count");
        CHECK(def_mats[7].emissive[0] > 1.0f, "default emissive panel radiance");

        /* Build minimal valid 1-triangle MMSH0001 blob in memory (64B aligned sections) */
        uint8_t mesh_blob[64u + 64u + 128u + 64u];
        memset(mesh_blob, 0, sizeof(mesh_blob));
        MmeshHeaderC mh;
        memset(&mh, 0, sizeof(mh));
        mh.magic = MALPHAS_MMSH_MAGIC_U64;
        mh.version = MALPHAS_ASSET_VERSION_U32;
        mh.vertex_count = 3u;
        mh.index_count = 3u;
        mh.meshlet_count = 0u;
        mh.material_index = 1u;
        mh.aabb_min[0] = -0.5f; mh.aabb_min[1] = -0.5f; mh.aabb_min[2] = -0.5f;
        mh.aabb_max[0] =  0.5f; mh.aabb_max[1] =  0.5f; mh.aabb_max[2] =  0.5f;
        mh.bound_radius = 0.87f;
        memcpy(mesh_blob, &mh, sizeof(mh));
        uint32_t tri_idx[3] = { 0u, 1u, 2u };
        memcpy(mesh_blob + 64u + 64u + 128u, tri_idx, sizeof(tri_idx));

        MalphasMmeshView mv;
        CHECK(malphas_mmesh_parse(mesh_blob, sizeof(mesh_blob), &mv) == 0, "valid mmesh parse");
        CHECK(mv.header.vertex_count == 3u && mv.indices[2] == 2u, "mmesh fields");

        /* Out-of-bounds vertex index must be rejected */
        uint32_t bad_idx[3] = { 0u, 1u, 99u };
        memcpy(mesh_blob + 64u + 64u + 128u, bad_idx, sizeof(bad_idx));
        CHECK(malphas_mmesh_parse(mesh_blob, sizeof(mesh_blob), &mv) != 0, "reject bad index");
        memcpy(mesh_blob + 64u + 64u + 128u, tri_idx, sizeof(tri_idx));

        /* Build minimal valid MMAT0001 blob */
        uint8_t mat_blob[sizeof(MmatHeaderC) + sizeof(GpuMaterial32) * 2u];
        memset(mat_blob, 0, sizeof(mat_blob));
        MmatHeaderC mth;
        memset(&mth, 0, sizeof(mth));
        mth.magic = MALPHAS_MMAT_MAGIC_U64;
        mth.version = MALPHAS_ASSET_VERSION_U32;
        mth.material_count = 2u;
        memcpy(mat_blob, &mth, sizeof(mth));
        memcpy(mat_blob + sizeof(MmatHeaderC), def_mats, sizeof(GpuMaterial32) * 2u);

        const GpuMaterial32* parsed_mats = NULL;
        uint32_t parsed_mcount = 0u;
        CHECK(malphas_mmat_parse(mat_blob, sizeof(mat_blob), &parsed_mats, &parsed_mcount) == 0, "valid mmat parse");
        CHECK(parsed_mcount == 2u && parsed_mats != NULL, "mmat count");

        /* Pack both into a valid MPAK0001 archive and verify binary-search lookup + checksum tampering */
        const size_t off_mesh = 64u;
        const size_t off_mat  = off_mesh + sizeof(mesh_blob);
        const size_t off_toc  = off_mat + sizeof(mat_blob);
        const size_t tot_sz   = off_toc + 2u * sizeof(MpakTocEntryC);
        uint8_t* pak = (uint8_t*)calloc(1u, tot_sz);
        CHECK(pak != NULL, "pak alloc");
        memcpy(pak + off_mesh, mesh_blob, sizeof(mesh_blob));
        memcpy(pak + off_mat,  mat_blob,  sizeof(mat_blob));

        MpakTocEntryC toc[2];
        memset(toc, 0, sizeof(toc));
        const uint64_t h_mesh = malphas_fnv1a_64("mesh/0.mmesh", 12u);
        const uint64_t h_mat  = malphas_fnv1a_64("materials.mmat", 14u);
        const int mesh_first = (h_mesh < h_mat) ? 1 : 0;
        toc[mesh_first ? 0 : 1] = (MpakTocEntryC){ h_mesh, off_mesh, sizeof(mesh_blob), 1u, 0u };
        toc[mesh_first ? 1 : 0] = (MpakTocEntryC){ h_mat,  off_mat,  sizeof(mat_blob),  2u, 0u };
        memcpy(pak + off_toc, toc, sizeof(toc));

        MpakHeaderC ph;
        memset(&ph, 0, sizeof(ph));
        ph.magic        = MALPHAS_MPAK_MAGIC_U64;
        ph.version      = MALPHAS_ASSET_VERSION_U32;
        ph.entry_count  = 2u;
        ph.toc_offset   = off_toc;
        ph.data_offset  = 64u;
        ph.total_size   = tot_sz;
        ph.toc_checksum = malphas_fnv1a_64(pak + off_toc, sizeof(toc));
        memcpy(pak, &ph, sizeof(ph));

        MalphasMpakView pv;
        MalphasMpakSlice sl;
        CHECK(malphas_mpak_open_mem(pak, tot_sz, &pv) == 0, "valid mpak open");
        CHECK(malphas_mpak_find_path(&pv, "mesh/0.mmesh", &sl) == 0 && sl.size == sizeof(mesh_blob), "find mesh");
        CHECK(malphas_mpak_find_path(&pv, "materials.mmat", &sl) == 0 && sl.size == sizeof(mat_blob), "find mats");
        CHECK(malphas_mpak_find_path(&pv, "missing.mmesh", &sl) != 0, "miss rejected");

        /* Flip 1 bit in TOC -> checksum mismatch must reject */
        pak[off_toc + 24u] ^= 1u;
        CHECK(malphas_mpak_open_mem(pak, tot_sz, &pv) != 0, "corrupt toc rejected");
        free(pak);

        /* MTEX0001 mipmapped texture parser + corruption rejection gate */
        {
            const size_t mip_bytes = 4u * 4u * 4u + 2u * 2u * 4u + 1u * 1u * 4u; /* 84 B */
            uint8_t tex_blob[sizeof(MtexHeaderC) + 84u];
            memset(tex_blob, 0x7Fu, sizeof(tex_blob));
            MtexHeaderC th;
            memset(&th, 0, sizeof(th));
            th.magic     = MALPHAS_MTEX_MAGIC_U64;
            th.version   = MALPHAS_ASSET_VERSION_U32;
            th.width     = 4u;
            th.height    = 4u;
            th.mip_count = 3u;
            th.format    = MALPHAS_MTEX_FMT_RGBA8_SRGB;
            th.data_size = (uint64_t)mip_bytes;
            memcpy(tex_blob, &th, sizeof(th));

            MalphasMtexView tv;
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob), &tv) == 0, "valid mtex srgb parse");
            CHECK(malphas_albedo_flags(&tv) == MALPHAS_MAT_FLAG_HAS_ALBEDO, "MTEX albedo already tinted");
            CHECK(tv.mip_offsets[0] == 0ULL && tv.mip_offsets[1] == 64ULL && tv.mip_offsets[2] == 80ULL, "mtex mip offsets");
            CHECK(tv.mip_widths[2] == 1u && tv.mip_heights[2] == 1u, "mtex mip2 dims");
            CHECK(tv.mip_data == tex_blob + sizeof(MtexHeaderC), "mtex mip_data ptr");

            for (size_t i = sizeof(th) + 3u; i < sizeof(th) + 64u; i += 4u) tex_blob[i] = 0u;
            CHECK(malphas_albedo_flags(&tv) & MALPHAS_MAT_FLAG_EMPTY_ALPHA, "empty RGBA base mip");
            tex_blob[sizeof(th) + 63u] = 1u;
            CHECK(!(malphas_albedo_flags(&tv) & MALPHAS_MAT_FLAG_EMPTY_ALPHA), "nonempty final texel");

            /* Truncated payload must fail */
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob) - 1u, &tv) != 0, "reject truncated mtex");

            /* Bad format must fail */
            th.format = 99u;
            memcpy(tex_blob, &th, sizeof(th));
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob), &tv) != 0, "reject bad mtex fmt");

            /* Valid UNORM must pass */
            th.format = MALPHAS_MTEX_FMT_RGBA8_UNORM;
            memcpy(tex_blob, &th, sizeof(th));
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob), &tv) == 0, "valid mtex unorm parse");

            /* Zero/oversized dimensions or corrupt magic must fail */
            th.width = 0u;
            memcpy(tex_blob, &th, sizeof(th));
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob), &tv) != 0, "reject zero width mtex");
            th.width = 4u;
            th.magic ^= 1ULL;
            memcpy(tex_blob, &th, sizeof(th));
            CHECK(malphas_mtex_parse(tex_blob, sizeof(tex_blob), &tv) != 0, "reject bad mtex magic");

            /* BC7 block-compressed MTEX0001 (8x8 -> 4x4 + 2x2 + 1x1 = 4+1+1 = 6 blocks = 96 B) */
            uint8_t bc7_blob[sizeof(MtexHeaderC) + 96u];
            memset(bc7_blob, 0xA5u, sizeof(bc7_blob));
            memset(&th, 0, sizeof(th));
            th.magic     = MALPHAS_MTEX_MAGIC_U64;
            th.version   = MALPHAS_ASSET_VERSION_U32;
            th.width     = 8u;
            th.height    = 8u;
            th.mip_count = 3u;
            th.format    = MALPHAS_MTEX_FMT_BC7_SRGB;
            th.data_size = 96ULL;
            memcpy(bc7_blob, &th, sizeof(th));
            CHECK(malphas_mtex_parse(bc7_blob, sizeof(bc7_blob), &tv) == 0, "valid bc7 mtex parse");
            CHECK(tv.mip_offsets[0] == 0ULL && tv.mip_sizes[0] == 64ULL && tv.mip_offsets[1] == 64ULL && tv.mip_offsets[2] == 80ULL, "bc7 mtex mip offsets");

            /* KTX2 container parser (BC7_SRGB 8x8 with 2 mips: 80B header + 48B level index + 80B blocks) */
            uint8_t ktx2_blob[80u + 48u + 80u];
            memset(ktx2_blob, 0, sizeof(ktx2_blob));
            static const uint8_t ktx2_magic[12] = { 0xABu, 0x4Bu, 0x54u, 0x58u, 0x20u, 0x32u, 0x30u, 0xBBu, 0x0Du, 0x0Au, 0x1Au, 0x0Au };
            memcpy(ktx2_blob, ktx2_magic, 12u);
            uint32_t k_fmt = 146u, k_w = 8u, k_h = 8u, k_mips = 2u;
            memcpy(ktx2_blob + 12u, &k_fmt, 4u);
            memcpy(ktx2_blob + 20u, &k_w, 4u);
            memcpy(ktx2_blob + 24u, &k_h, 4u);
            memcpy(ktx2_blob + 40u, &k_mips, 4u);
            uint64_t lv0_off = 128ULL, lv0_len = 64ULL, lv1_off = 192ULL, lv1_len = 16ULL;
            memcpy(ktx2_blob + 80u,  &lv0_off, 8u); memcpy(ktx2_blob + 88u,  &lv0_len, 8u);
            memcpy(ktx2_blob + 104u, &lv1_off, 8u); memcpy(ktx2_blob + 112u, &lv1_len, 8u);
            CHECK(malphas_mtex_parse(ktx2_blob, sizeof(ktx2_blob), &tv) == 0, "valid ktx2 bc7 parse");
            CHECK(malphas_albedo_flags(&tv) == (MALPHAS_MAT_FLAG_HAS_ALBEDO | MALPHAS_MAT_FLAG_RAW_ALBEDO),
                  "KTX2 albedo needs the material factor");
            CHECK(tv.header.format == MALPHAS_MTEX_FMT_BC7_SRGB && tv.mip_offsets[0] == 128ULL && tv.mip_sizes[1] == 16ULL, "ktx2 bc7 fields");
            CHECK(malphas_mtex_parse(ktx2_blob, sizeof(ktx2_blob) - 1u, &tv) != 0, "reject truncated ktx2");

            /* MINST001 instancing table parser gate (2 instances = 32B header + 128B records) */
            uint8_t inst_blob[sizeof(MinstHeaderC) + sizeof(MinstRecord64) * 2u];
            memset(inst_blob, 0, sizeof(inst_blob));
            MinstHeaderC ih;
            memset(&ih, 0, sizeof(ih));
            ih.magic = MALPHAS_MINST_MAGIC_U64;
            ih.version = MALPHAS_ASSET_VERSION_U32;
            ih.instance_count = 2u;
            memcpy(inst_blob, &ih, sizeof(ih));
            MinstRecord64 ir[2];
            memset(ir, 0, sizeof(ir));
            ir[0].mesh_id = 0u; ir[0].material_id = 1u; ir[0].flags = 1u;
            ir[1].mesh_id = 1200u; ir[1].material_id = 300u; ir[1].flags = 1u;
            memcpy(inst_blob + sizeof(MinstHeaderC), ir, sizeof(ir));
            const MinstRecord64* parsed_ir = NULL;
            uint32_t parsed_ir_n = 0u;
            CHECK(malphas_minst_parse(inst_blob, sizeof(inst_blob), &parsed_ir, &parsed_ir_n) == 0, "valid minst parse");
            CHECK(parsed_ir_n == 2u && parsed_ir[1].mesh_id == 1200u && parsed_ir[1].material_id == 300u, "minst fields");
            CHECK(malphas_minst_parse(inst_blob, sizeof(inst_blob) - 4u, &parsed_ir, &parsed_ir_n) != 0, "reject truncated minst");
        }
        printf("PASS VK_MESH C11 | mpak+mmesh+mmat+mtex+bc7+ktx2+minst parser & corruption gates OK\n");
    }
    /* PAL_BENCH CLI, Bevy quaternion projection & stats unit tests under ASan/UBSan */
    {
        MalphasBenchConfig cfg;
        malphas_bench_config_init(&cfg);
        CHECK(cfg.cam_override == 0u && !cfg.no_local_lights && cfg.warmup_frames == 10u && fabsf(cfg.cam_fov_deg - 60.0f) < 1e-4f, "bench defaults");

        uint32_t flags = 6u;
        float ev = 2.5f;
        malphas_bench_apply_exposure(&cfg.exposure, &flags, &ev);
        CHECK(!cfg.exposure.fixed && flags == 6u && ev == 2.5f, "default preserves scene exposure");
        struct { char* arg; float ev; } valid_ev[] = {{"0", 0.0f}, {"-1.5", -1.5f}, {"13", 13.0f}};
        for (size_t j = 0; j < sizeof(valid_ev) / sizeof(valid_ev[0]); ++j) {
            char* args[] = {"pal", "--fixed-ev100", valid_ev[j].arg};
            int idx = 1;
            CHECK(malphas_bench_parse_arg(&cfg, 3, args, &idx) == 1 && idx == 2 && cfg.exposure.fixed, "fixed EV parse");
            flags = 6u;
            malphas_bench_apply_exposure(&cfg.exposure, &flags, &ev);
            CHECK(flags == 7u && ev == valid_ev[j].ev, "fixed EV sets only the exposure bit");
            ev = 4.0f;
            malphas_bench_apply_exposure(&cfg.exposure, &flags, &ev);
            CHECK(ev == valid_ev[j].ev, "fixed EV overrides per-frame compensation");
        }
        char* invalid_ev[] = {NULL, "", "nan", "-inf", "1e90", "13x", "-33", "33"};
        for (size_t j = 0; j < sizeof(invalid_ev) / sizeof(invalid_ev[0]); ++j) {
            char* args[] = {"pal", "--fixed-ev100", invalid_ev[j]};
            int idx = 1;
            CHECK(malphas_bench_parse_arg(&cfg, args[2] ? 3 : 2, args, &idx) < 0 && idx == 1, "reject invalid EV");
            CHECK(cfg.exposure.fixed && cfg.exposure.ev100 == 13.0f, "invalid EV leaves config unchanged");
        }

        char* fake_argv[] = {
            "pal", "--cam-quat", "-10.5,1.7,-1.0,-0.05678932,0.7372272,-0.062454797,-0.670351,60.0",
            "--sun", "-0.3971,0.8178,0.4167", "--no-sun", "--outdoor-sky", "--hide-ui", "--no-local-lights",
            "--bench-frames", "5", "--bench-warmup", "2", "--bench-label", "unit_bistro"
        };
        const int fake_argc = (int)(sizeof(fake_argv) / sizeof(fake_argv[0]));
        int consumed = 0;
        for (int ai = 1; ai < fake_argc; ++ai) {
            consumed += malphas_bench_parse_arg(&cfg, fake_argc, fake_argv, &ai);
        }
        CHECK(consumed == 9 && cfg.no_sun == 1u && cfg.no_local_lights == 1u, "parse 9 bench flags");
        CHECK(cfg.cam_override == 2u && cfg.sun_override == 1u && cfg.outdoor_sky == 1u && cfg.hide_ui == 1u, "bench flag bits");
        CHECK(cfg.bench_frames == 5u && cfg.warmup_frames == 2u && strcmp(cfg.bench_label, "unit_bistro") == 0, "bench numeric/label");
        const float sun_len = sqrtf(cfg.sun_dir[0]*cfg.sun_dir[0] + cfg.sun_dir[1]*cfg.sun_dir[1] + cfg.sun_dir[2]*cfg.sun_dir[2]);
        CHECK(fabsf(sun_len - 1.0f) < 1e-4f, "sun normalized");

        struct { float vp[16]; int32_t sec[3]; uint32_t p0; float loc[3]; float p1; } cam96;
        memset(&cam96, 0, sizeof(cam96));
        malphas_bench_write_camera(&cfg, 1920u, 1080u, &cam96);
        CHECK(fabsf(cam96.loc[0] - (-10.5f)) < 1e-4f && fabsf(cam96.loc[1] - 1.7f) < 1e-4f, "cam_local_m stored");

        /* Bevy Cam 1 forward = -Z rotated by q: approx (+0.981, +0.168, +0.093). Project point 5m ahead. */
        const float qx = cfg.cam_param[0], qy = cfg.cam_param[1], qz = cfg.cam_param[2], qw = cfg.cam_param[3];
        const float bx = 2.0f*(qx*qz + qw*qy), by = 2.0f*(qy*qz - qw*qx), bz = 1.0f - 2.0f*(qx*qx + qy*qy);
        const float px = cam96.loc[0] - 5.0f * bx, py = cam96.loc[1] - 5.0f * by, pz = cam96.loc[2] - 5.0f * bz;
        const float cx = cam96.vp[0]*px + cam96.vp[4]*py + cam96.vp[8]*pz  + cam96.vp[12];
        const float cy = cam96.vp[1]*px + cam96.vp[5]*py + cam96.vp[9]*pz  + cam96.vp[13];
        const float cz = cam96.vp[2]*px + cam96.vp[6]*py + cam96.vp[10]*pz + cam96.vp[14];
        const float cw = cam96.vp[3]*px + cam96.vp[7]*py + cam96.vp[11]*pz + cam96.vp[15];
        CHECK(cw > 1.0f && fabsf(cx / cw) < 1e-3f && fabsf(cy / cw) < 1e-3f && (cz / cw) > 0.0f && (cz / cw) < 1.0f,
              "bevy quat forward projects to Vulkan NDC center");

        /* LookAt mode check */
        char* look_argv[] = { "pal", "--cam-lookat", "0,2,5,0,2,0,45.0" };
        int li = 1;
        CHECK(malphas_bench_parse_arg(&cfg, 3, look_argv, &li) == 1 && cfg.cam_override == 1u, "lookat parse");
        malphas_bench_write_camera(&cfg, 1280u, 720u, &cam96);
        const float lcw = cam96.vp[3]*0.0f + cam96.vp[7]*2.0f + cam96.vp[11]*0.0f + cam96.vp[15];
        const float lcx = cam96.vp[0]*0.0f + cam96.vp[4]*2.0f + cam96.vp[8]*0.0f  + cam96.vp[12];
        CHECK(lcw > 1.0f && fabsf(lcx / lcw) < 1e-3f, "lookat target projects to center");

        MalphasBenchClock timer = {0};
        double wall_us;
        CHECK(!malphas_bench_frame_wall_us(&timer, 0u, 36000.000, &wall_us), "first frame");
        CHECK(!malphas_bench_frame_wall_us(&timer, 1u, 36000.016, &wall_us), "second frame");
        CHECK(malphas_bench_frame_wall_us(&timer, 2u, 36000.041, &wall_us) &&
              fabs(wall_us - 16000.0) < 0.001, "GPU frame 0 uses start 0 to start 1");
        CHECK(!malphas_bench_frame_wall_us(&timer, 2u, 36000.052, &wall_us), "skip retry");
        CHECK(malphas_bench_frame_wall_us(&timer, 3u, 36000.080, &wall_us) &&
              fabs(wall_us - 25000.0) < 0.001, "GPU frame 1 keeps the original frame 2 start");
        CHECK(malphas_bench_frame_wall_us(&timer, 4u, 36000.090, &wall_us) &&
              fabs(wall_us - 39000.0) < 0.001, "GPU frame 2 includes retry time");

        MalphasBenchStats st;
        malphas_bench_stats_init(&st, 4u);
        for (uint32_t k = 0u; k < 8u; ++k) {
            malphas_bench_stats_record(&st, 2u, 1000.0 + (double)k * 100.0, 1200.0 + (double)k * 100.0);
        }
        CHECK(st.seen_frames == 8u && st.count == 4u && st.gpu_us[0] == 1200.0 && st.gpu_us[3] == 1500.0,
              "bench stats warmup & cap");
        malphas_bench_stats_destroy(&st);
        printf("PASS PAL_BENCH C11 | cli+quat+lookat+stats ASan/UBSan gates OK\n");
    }
    return 0;
}
