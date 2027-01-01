#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if !defined(_DEFAULT_SOURCE) && !defined(_WIN32)
  #define _DEFAULT_SOURCE /* pread, posix_memalign and madvise */
#endif

#include "vk_mesh.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* =========================================================================
 * Part 1: Pure C11 MPAK0001 / MMSH0001 / MMAT0001 Parser (Cross-Platform)
 * ========================================================================= */

static size_t mesh_align_up(size_t val, size_t align) {
    return (val + (align - 1u)) & ~(align - 1u);
}

uint64_t malphas_fnv1a_64(const void* data, size_t len) {
    const uint8_t* p = (const uint8_t*)data;
    uint64_t h = 0xCBF29CE484222325ULL;
    for (size_t i = 0u; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 0x00000100000001B3ULL;
    }
    return h;
}

int32_t malphas_mpak_open_mem(const uint8_t* data, size_t size, MalphasMpakView* out) {
    if (!data || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (size < sizeof(MpakHeaderC)) return -4;

    MpakHeaderC hdr;
    memcpy(&hdr, data, sizeof(hdr));
    if (hdr.magic != MALPHAS_MPAK_MAGIC_U64) return -2;
    if (hdr.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (hdr.flags != 0u) return -8;
    if (hdr.entry_count > 1048576u) return -5;
    if (hdr.total_size < sizeof(MpakHeaderC) || hdr.total_size > (uint64_t)size) return -4;
    if (hdr.data_offset < sizeof(MpakHeaderC) || hdr.data_offset > hdr.total_size) return -8;

    const uint64_t toc_bytes = (uint64_t)hdr.entry_count * (uint64_t)sizeof(MpakTocEntryC);
    if (hdr.toc_offset < sizeof(MpakHeaderC) || hdr.toc_offset > hdr.total_size) return -8;
    if (toc_bytes > hdr.total_size - hdr.toc_offset) return -4;

    if (malphas_fnv1a_64(data + hdr.toc_offset, (size_t)toc_bytes) != hdr.toc_checksum) return -8;

    const uint64_t toc_end = hdr.toc_offset + toc_bytes;
    uint64_t prev_hash = 0ULL;
    for (uint32_t i = 0u; i < hdr.entry_count; ++i) {
        MpakTocEntryC e;
        memcpy(&e, data + hdr.toc_offset + (uint64_t)i * sizeof(MpakTocEntryC), sizeof(e));
        if (i > 0u && e.path_hash <= prev_hash) return -8;
        prev_hash = e.path_hash;
        if (e.flags != 0u) return -8; /* compressed payloads included: nothing here can unpack them */
        if (e.data_offset < hdr.data_offset || e.data_offset > hdr.total_size) return -5;
        if (e.data_offset % 8ULL != 0ULL) return -8; /* the parsers cast payloads, and both writers align them */
        if (e.data_size > hdr.total_size - e.data_offset) return -4;
        if (e.data_size > 0ULL && toc_bytes > 0ULL &&
            e.data_offset < toc_end && (e.data_offset + e.data_size) > hdr.toc_offset) {
            return -8;
        }
    }

    out->base        = data;
    out->total_size  = hdr.total_size;
    out->toc_offset  = hdr.toc_offset;
    out->data_offset = hdr.data_offset;
    out->entry_count = hdr.entry_count;
    out->flags       = hdr.flags;
    return 0;
}

int32_t malphas_mpak_find_path(const MalphasMpakView* view, const char* path, MalphasMpakSlice* out) {
    if (!view || !view->base || !path || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (view->entry_count == 0u) return -7;

    const uint64_t target = malphas_fnv1a_64(path, strlen(path));
    uint32_t lo = 0u;
    uint32_t hi = view->entry_count;
    while (lo < hi) {
        const uint32_t mid = lo + ((hi - lo) >> 1u);
        MpakTocEntryC e;
        memcpy(&e, view->base + view->toc_offset + (uint64_t)mid * sizeof(MpakTocEntryC), sizeof(e));
        if (e.path_hash == target) {
            out->data  = view->base + e.data_offset;
            out->size  = e.data_size;
            out->kind  = e.kind;
            out->flags = e.flags;
            return 0;
        }
        if (e.path_hash < target) lo = mid + 1u;
        else hi = mid;
    }
    return -7;
}

int32_t malphas_mmesh_parse(const uint8_t* data, size_t size, MalphasMmeshView* out) {
    if (!data || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (size < sizeof(MmeshHeaderC)) return -4;

    MmeshHeaderC h;
    memcpy(&h, data, sizeof(h));
    if (h.magic != MALPHAS_MMSH_MAGIC_U64) return -2;
    if (h.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (h.vertex_count == 0u || h.index_count < 3u || (h.index_count % 3u) != 0u) return -8;
    if (h.vertex_count > 1048576u || h.index_count > 4194304u || h.meshlet_count > 131072u) return -5;

    const size_t pos_off  = sizeof(MmeshHeaderC);
    const size_t pos_sz   = mesh_align_up((size_t)h.vertex_count * 12u, 64u);
    const size_t attr_off = pos_off + pos_sz;
    const size_t attr_sz  = mesh_align_up((size_t)h.vertex_count * sizeof(GpuVertexAttr32), 64u);
    const size_t idx_off  = attr_off + attr_sz;
    const size_t idx_sz   = mesh_align_up((size_t)h.index_count * sizeof(uint32_t), 64u);
    const size_t ml_off   = idx_off + idx_sz;
    const size_t ml_sz    = mesh_align_up((size_t)h.meshlet_count * 16u, 64u);

    if (ml_off + ml_sz > size) return -4;

    const uint32_t* indices = (const uint32_t*)(data + idx_off);
    for (uint32_t i = 0u; i < h.index_count; ++i) {
        if (indices[i] >= h.vertex_count) return -8;
    }

    out->header    = h;
    out->positions = (const float*)(data + pos_off);
    out->attrs     = (const GpuVertexAttr32*)(data + attr_off);
    out->indices   = indices;
    out->meshlets  = h.meshlet_count > 0u ? (const uint32_t*)(data + ml_off) : NULL;
    return 0;
}

int32_t malphas_mmat_parse(const uint8_t* data, size_t size, const GpuMaterial32** out_mats, uint32_t* out_count) {
    if (!data || !out_mats || !out_count) return -1;
    *out_mats  = NULL;
    *out_count = 0u;
    if (size < sizeof(MmatHeaderC)) return -4;

    MmatHeaderC h;
    memcpy(&h, data, sizeof(h));
    if (h.magic != MALPHAS_MMAT_MAGIC_U64) return -2;
    if (h.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (h.material_count > MALPHAS_MAX_GPU_MATERIALS) return -5;
    if (sizeof(MmatHeaderC) + (size_t)h.material_count * sizeof(GpuMaterial32) > size) return -4;

    *out_mats  = (const GpuMaterial32*)(data + sizeof(MmatHeaderC));
    *out_count = h.material_count;
    return 0;
}

int32_t malphas_minst_parse(const uint8_t* data, size_t size, const MinstRecord64** out_insts, uint32_t* out_count) {
    if (!data || !out_insts || !out_count) return -1;
    *out_insts = NULL;
    *out_count = 0u;
    if (size < sizeof(MinstHeaderC)) return -4;

    MinstHeaderC h;
    memcpy(&h, data, sizeof(h));
    if (h.magic != MALPHAS_MINST_MAGIC_U64) return -2;
    if (h.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (h.instance_count > 65536u) return -5;
    if (sizeof(MinstHeaderC) + (size_t)h.instance_count * sizeof(MinstRecord64) > size) return -4;

    *out_insts = (const MinstRecord64*)(data + sizeof(MinstHeaderC));
    *out_count = h.instance_count;
    return 0;
}

uint32_t malphas_default_pbr_materials(GpuMaterial32* out_mats, uint32_t max_count) {
    static const GpuMaterial32 k_defaults[10] = {
        { { 0.20f, 0.23f, 0.29f }, 0.18f, { 0.00f, 0.00f, 0.00f }, 0.90f }, /* 1: Obsidian Titanium */
        { { 0.88f, 0.64f, 0.26f }, 0.15f, { 0.00f, 0.00f, 0.00f }, 0.96f }, /* 2: Machined Amber Brass */
        { { 0.04f, 0.34f, 0.24f }, 0.10f, { 0.00f, 0.00f, 0.00f }, 0.08f }, /* 3: Imperial Sirius Jade */
        { { 0.11f, 0.12f, 0.14f }, 0.50f, { 0.00f, 0.00f, 0.00f }, 0.05f }, /* 4: Dark Honed Basalt Floor */
        { { 0.16f, 0.17f, 0.20f }, 0.60f, { 0.00f, 0.00f, 0.00f }, 0.06f }, /* 5: Basalt Column */
        { { 0.12f, 0.13f, 0.15f }, 0.70f, { 0.00f, 0.00f, 0.00f }, 0.04f }, /* 6: Basalt Brise-Soleil */
        { { 0.76f, 0.44f, 0.17f }, 0.76f, { 0.00f, 0.00f, 0.00f }, 0.00f }, /* 7: Warm Ochre Travertine */
        { { 1.00f, 0.76f, 0.42f }, 0.40f, { 3.20f, 1.95f, 0.85f }, 0.00f }, /* 8: Alabaster Cove 3000K */
        { { 0.035f, 0.11f, 0.095f }, 0.40f, { 0.00f, 0.00f, 0.00f }, 0.48f }, /* 9: Obsidian Emerald Bronze */
        { { 0.03f, 0.035f, 0.045f }, 0.04f, { 0.00f, 0.00f, 0.00f }, 0.90f }, /* 10: Mirror Obsidian Basin */
    };
    if (!out_mats || max_count == 0u) return 0u;
    const uint32_t n = max_count < 10u ? max_count : 10u;
    memcpy(out_mats, k_defaults, (size_t)n * sizeof(GpuMaterial32));
    return n;
}

/* =========================================================================
 * Part 2: Vulkan 1.3 Multi-Mesh BDA Pool + Procedural Fallback (Linux)
 * ========================================================================= */

#if !defined(MALPHAS_RG_STANDALONE)

#if !defined(_WIN32)
  #include <errno.h>
  #include <stdatomic.h>
  #include <sys/mman.h>
  #include <unistd.h>
#endif
#include "vk_internal.h"
#include "vk_guide_bvh.h"
#include "vk_mesh_volume.h"
#include "vk_sirius.h"
#include "pal_jobs.h"
#include "vk_alpha_sort.h"

#define MALPHAS_MPAK_MAX_FILE_BYTES (2048ULL * 1024ULL * 1024ULL)
#define MALPHAS_PI_F 3.14159265358979323846f

#include "vk_mesh_blas.h"
#include "vk_mesh_proc.h"

static void mesh_dispatch(MalphasJobFn job, void* ctx, uint32_t count) {
    void* fn = NULL;
    memcpy(&fn, &job, sizeof(fn));
    malphas_job_pool_dispatch(fn, ctx, count, 1u);
}

#if !defined(_WIN32)
#define FILE_READ_CHUNK ((size_t)2u << 20u)

typedef struct FileRead { uint8_t* dst; size_t size; int fd; atomic_int failed; } FileRead;

static void file_read_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    FileRead* w = (FileRead*)ctx;
    const size_t stop = end * FILE_READ_CHUNK < w->size ? end * FILE_READ_CHUNK : w->size;
    (void)worker;
    for (size_t at = begin * FILE_READ_CHUNK; at < stop;) {
        const ssize_t got = pread(w->fd, w->dst + at, stop - at, (off_t)at);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) { atomic_store(&w->failed, 1); return; }
        at += (size_t)got;
    }
}
#endif

uint8_t* malphas_vk_read_file(const char* path, size_t* out_size) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    void* buf = NULL;
    const long sz = fseek(f, 0, SEEK_END) == 0 ? ftell(f) : 0L;
    if (sz > 0L && (uint64_t)sz <= (uint64_t)MALPHAS_MPAK_MAX_FILE_BYTES) {
#if defined(_WIN32)
        rewind(f);
        buf = malloc((size_t)sz);
        if (buf && fread(buf, 1u, (size_t)sz, f) != (size_t)sz) { free(buf); buf = NULL; }
#else
        FileRead w = { NULL, (size_t)sz, fileno(f), 0 };
        if (posix_memalign(&buf, FILE_READ_CHUNK, w.size) != 0) buf = NULL;
#if defined(MADV_HUGEPAGE)
        if (buf) (void)madvise(buf, w.size, MADV_HUGEPAGE); /* page faults cost more than the copy */
#endif
        if ((w.dst = (uint8_t*)buf) != NULL) {
            mesh_dispatch(file_read_job, &w, (uint32_t)((w.size + FILE_READ_CHUNK - 1u) / FILE_READ_CHUNK));
            if (atomic_load(&w.failed)) { free(buf); buf = NULL; }
        }
#endif
    }
    fclose(f);
    if (buf) *out_size = (size_t)sz;
    return (uint8_t*)buf;
}

/* The first `own` meshes are not from imports. With `keep` they are those of the live pool, so its textures stay, and a
 * failure leaves that pool as it was. Without it only a failure before the textures does. */
static int32_t upload_mesh_pool(MalphasVkRenderer* r, TempMesh* meshes, uint32_t own, uint32_t mesh_count, const GpuMaterial32* mats,
                                uint32_t mat_count, const MalphasMpakView* mpak, int keep) {
    if (!r || !meshes || mesh_count == 0u || mesh_count > MAX_MESH_ASSETS || !r->mesh_vcounts) return -1;

    uint64_t total_verts = 0u, total_indices = 0u;
    for (uint32_t i = 0u; i < mesh_count; ++i) {
        meshes[i].v_offset = (uint32_t)total_verts;
        meshes[i].i_offset = (uint32_t)total_indices;
        /* Align per-mesh vertex & index starts to 16 elements (192B pos, 512B attr, 64B idx) */
        total_verts   += ((uint64_t)meshes[i].vcount + 15u) & ~15ULL;
        total_indices += ((uint64_t)meshes[i].icount + 15u) & ~15ULL;
    }
    /* Aliased .mpak entries can pass every per-mesh limit and still exceed the 32-bit offsets. */
    if (total_verts > UINT32_MAX || total_indices > UINT32_MAX) return -5;

    const VkFlags ssbo      = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags rt_in     = r->rt_enabled ? VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR : 0u;
    const VkFlags host_vis  = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const size_t mat_bytes  = MALPHAS_MAX_GPU_MATERIALS * (sizeof(GpuMaterial32) + sizeof(GpuMaterialTexInfo16) + sizeof(uint32_t));

    BdaBuffer n_verts = {0}, n_attrs = {0}, n_indices = {0}, n_bounds = {0}, n_mats = {0};
    const struct { BdaBuffer* buf; VkDeviceSize bytes; VkFlags usage; } pool[] = {
        { &n_verts,   total_verts * 12u,                             ssbo | rt_in },
        { &n_attrs,   total_verts * sizeof(GpuVertexAttr32),         ssbo },
        { &n_indices, total_indices * sizeof(uint32_t),              ssbo | rt_in | VK_BUFFER_USAGE_INDEX_BUFFER_BIT },
        { &n_bounds,  MAX_MESH_ASSETS * sizeof(GpuMeshBounds32),     ssbo },
        { &n_mats,    mat_bytes,                                     ssbo },
    };
    int32_t rc = -2;
    MeshRows* old = NULL;
    /* The frame reads the material tables too, so the pool keeps them in host memory and maps only the upload. */
    GpuMaterial32* dst_mats = (GpuMaterial32*)calloc(1u, mat_bytes);
    if (!dst_mats) goto fail;
    /* A buffer mapped by the PAL is cleared first. From half a block on it has its own memory, so map that without the clear. */
    for (uint32_t i = 0u; i < 5u; ++i) {
        if (malphas_vk_create_bda_buffer_ex(r, pool[i].bytes, pool[i].usage, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | host_vis, host_vis,
                                            pool[i].bytes < MALPHAS_VRAM_DEFAULT_DEVICE_BLOCK / 2u, pool[i].buf) != 0) goto fail;
    }
    for (uint32_t i = 0u; i < 5u; ++i) {
        BdaBuffer* b = pool[i].buf;
        if (!b->mapped && r->map_mem(r->device, (VkDeviceMemory)b->alloc.device_memory, 0u, VK_WHOLE_SIZE, 0u, &b->mapped) != VK_SUCCESS) goto fail;
    }

    PoolCopy copy = { meshes, n_verts.mapped, n_attrs.mapped, n_indices.mapped };
    mesh_dispatch(pool_copy_job, &copy, mesh_count);
    for (uint32_t i = 0u; i < mesh_count; ++i) ((GpuMeshBounds32*)n_bounds.mapped)[i] = meshes[i].bounds;

    const uint32_t def_n = malphas_default_pbr_materials(dst_mats, MALPHAS_MAX_GPU_MATERIALS);
    uint32_t final_mats = def_n;
    if (mats && mat_count > 0u) {
        const uint32_t copy_n = mat_count < MALPHAS_MAX_GPU_MATERIALS ? mat_count : MALPHAS_MAX_GPU_MATERIALS;
        memcpy(dst_mats, mats, (size_t)copy_n * sizeof(GpuMaterial32));
        final_mats = copy_n > def_n ? copy_n : def_n;
    }

    rc = -5;
    if (malphas_vk_tex_check_mpak(mpak, final_mats) != 0) goto fail;

    if (r->device && r->device_wait_idle && r->buf_verts.buf && r->device_wait_idle(r->device) != VK_SUCCESS && keep) goto fail;
    GpuMaterialTexInfo16* dst_tex = (GpuMaterialTexInfo16*)(dst_mats + MALPHAS_MAX_GPU_MATERIALS);
    uint32_t* emission = (uint32_t*)(dst_tex + MALPHAS_MAX_GPU_MATERIALS);
    if (keep) {
        const size_t factors = MALPHAS_MAX_GPU_MATERIALS * sizeof(*dst_mats);
        memcpy(dst_tex, (const uint8_t*)r->buf_materials.mapped + factors, mat_bytes - factors);
    } else {
        malphas_vk_mesh_pool_destroy(r);
        if (malphas_vk_tex_load_from_mpak(r, mpak, final_mats, dst_tex, emission) < 0) {
            malphas_vk_tex_destroy_all(r);
            goto fail;
        }
    }
    const uint32_t own_mats = final_mats;
    final_mats = append_import_materials(r, final_mats, dst_mats, dst_tex, emission);
    for (uint32_t i = final_mats; i < MALPHAS_MAX_GPU_MATERIALS; ++i) dst_mats[i] = dst_mats[i % final_mats];
    memcpy(n_mats.mapped, dst_mats, mat_bytes);

    GpuMeshAsset* assets = (GpuMeshAsset*)r->buf_mesh_assets.mapped;
    const uint32_t old_meshes = r->mesh_count, old_mats = r->material_count;
    if (keep && r->rt_enabled) {
        rc = -3;
        if (!(old = (MeshRows*)malloc(sizeof(*old)))) goto fail;
        memcpy(old->assets, assets, sizeof(old->assets));
        memcpy(old->vcounts, r->mesh_vcounts, sizeof(old->vcounts));
        memcpy(old->bounds, r->mesh_bounds, sizeof(old->bounds));
        memcpy(old->alpha_mask, r->mesh_alpha_mask, sizeof(old->alpha_mask));
    }
    r->mesh_count     = mesh_count;
    r->material_count = final_mats;
    for (uint32_t i = 0u; i < MAX_MESH_ASSETS; ++i) {
        const uint32_t src = (i < mesh_count) ? i : 0u;
        assets[i].vertex_pos_bda     = n_verts.bda + (VkDeviceAddress)meshes[src].v_offset * 12ULL;
        assets[i].vertex_attr_bda    = n_attrs.bda + (VkDeviceAddress)meshes[src].v_offset * (VkDeviceAddress)sizeof(GpuVertexAttr32);
        assets[i].index_bda          = n_indices.bda + (VkDeviceAddress)meshes[src].i_offset * 4ULL;
        assets[i].volume_bda         = 0ULL;
        assets[i].meshlet_bounds_bda = n_bounds.bda + (VkDeviceAddress)src * (VkDeviceAddress)sizeof(GpuMeshBounds32);
        assets[i].index_count        = meshes[src].icount;
        assets[i].meshlet_count      = meshes[src].meshlet_count;
        r->mesh_vcounts[i]           = meshes[src].vcount;
        if (r->mesh_bounds) r->mesh_bounds[i] = meshes[src].bounds;
        if (r->mesh_alpha_mask) {
            const uint32_t mi = meshes[src].mat_index;
            const uint32_t midx = (mi > 0u && final_mats > 0u) ? ((mi - 1u) % final_mats) : 0u;
            const uint32_t mf = mi == UINT32_MAX ? 0u : dst_tex[midx].flags; /* the entities of an import have its coverage */
            r->mesh_alpha_mask[i] = (uint8_t)((mf & MALPHAS_MAT_FLAG_ALPHA_MASK ? 1u : 0u) | (mf & MALPHAS_MAT_FORWARD ? 2u : 0u));
        }
    }
    if (r->rt_enabled && (keep ? replace_mesh_blas(r, meshes, dst_tex, mpak) : build_mesh_blas(r, meshes, dst_tex, mpak)) != 0) {
        fprintf(stderr, "error: BLAS build failed; %s\n", keep ? "the mesh pool stays as it was" : "ray queries see no mesh geometry");
        if (keep) {
            memcpy(assets, old->assets, sizeof(old->assets));
            memcpy(r->mesh_vcounts, old->vcounts, sizeof(old->vcounts));
            memcpy(r->mesh_bounds, old->bounds, sizeof(old->bounds));
            memcpy(r->mesh_alpha_mask, old->alpha_mask, sizeof(old->alpha_mask));
            r->mesh_count     = old_meshes;
            r->material_count = old_mats;
            goto fail;
        }
    }
    free(old);
    if (keep) { /* nothing fails from here on */
        const uint32_t textures = r->pbr_tex_count;
        r->pbr_tex_count = 0u;
        malphas_vk_mesh_pool_destroy(r);
        r->pbr_tex_count = textures;
    }
    n_mats.mapped      = dst_mats;
    r->buf_verts       = n_verts;
    r->buf_attrs       = n_attrs;
    r->buf_indices     = n_indices;
    r->buf_mesh_bounds = n_bounds;
    r->buf_materials   = n_mats;
    r->mesh_count      = mesh_count;
    r->material_count  = final_mats;
    number_imports(r, own, own_mats);
    return 0;

fail:
    free(old);
    free(dst_mats);
    for (uint32_t i = 0u; i < 5u; ++i) malphas_vk_destroy_bda_buffer(r, pool[i].buf);
    return rc;
}

void malphas_vk_mesh_pool_destroy(MalphasVkRenderer* r) {
    if (!r) return;
    malphas_vk_tex_destroy_all(r);
    malphas_vk_skin_unload(r);
    BdaBuffer* const pool[] = { &r->buf_verts, &r->buf_attrs, &r->buf_indices, &r->buf_mesh_bounds, &r->buf_guide_nodes,
                                &r->buf_solid_nodes, &r->buf_mesh_volumes, &r->buf_materials };
    free(r->buf_materials.mapped); /* host tables, see upload_mesh_pool */
    for (uint32_t i = 0u; i < sizeof(pool) / sizeof(pool[0]); ++i) malphas_vk_destroy_bda_buffer(r, pool[i]);
    free(r->pak_lights);
    r->pak_lights = NULL;
    r->pak_light_count = 0u;
    r->mesh_count     = 0u;
    r->gpu_telemetry.reserved0 = 0u;
    r->material_count = 0u;
    malphas_vk_sirius_rebuild_emissive_table(r);
}

/* See malphas_guide_build for `group`. */
static void build_guide_index(MalphasVkRenderer* r, BdaBuffer* buf, const uint8_t* group) {
    if (!r->pak_inst_count || r->rt_enabled) return;
    const VkDeviceSize bytes = (2u * r->pak_inst_count - 1u) * sizeof(GuideNode32);
    const VkFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    if (malphas_vk_create_bda_buffer_ex(r, bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                        host | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, host, 1u, buf) == 0) {
        if (!malphas_guide_build((GuideNode32*)buf->mapped, r->pak_insts, r->pak_inst_count,
                                 r->mesh_bounds, r->mesh_count, group)) malphas_vk_destroy_bda_buffer(r, buf);
    }
    if (buf == &r->buf_guide_nodes) fprintf(stderr, "SIRIUS GUIDE | slots=%u index=%s bytes=%llu\n", r->pak_inst_count,
                                            buf->bda ? "bvh" : "linear", (unsigned long long)(buf->bda ? bytes : 0u));
}

#define MESH_VOLUME_BUDGET (64ULL * 1024ULL * 1024ULL)
#define MESH_TURNED_BOX_INDICES 36u /* TURNED_BOX_INDICES in shaders/sdf_surface.slang */

typedef struct MeshVolume {
    const TempMesh*    mesh;
    uint32_t*          open_faces;
    MeshVolumeHeader32 header; /* a cell size of 0 marks a mesh without a volume */
    float              bounds[6];
    float              scale;
    uint32_t           stretched;
    uint64_t           offset;
    uint8_t*           out;
} MeshVolume;

/* The baker widens the box of a mesh that clips move to hold its whole path. That box cannot stand for the surface. */
static int mesh_box_is_wider(const GpuMeshBounds32* box, const float b[6]) {
    float size = 0.0f, excess = 0.0f;
    for (unsigned k = 0u; k < 3u; ++k) {
        size   = fmaxf(size, b[3u + k] - b[k]);
        excess = fmaxf(excess, (box->max_p[k] - box->min_p[k]) - (b[3u + k] - b[k]));
    }
    return excess > 1e-3f * size;
}

static void mesh_volume_measure_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    (void)worker;
    for (MeshVolume* v = (MeshVolume*)ctx + begin; v < (MeshVolume*)ctx + end; ++v) {
        const TempMesh* m = v->mesh;
        float* b = v->bounds;
        if ((m->bounds.proxy_flags & (MALPHAS_MESH_SPHERE_PROXY | MALPHAS_MESH_SKYLIGHT)) != 0u ||
            !mesh_volume_bounds(m->pos, m->idx, m->icount, b, b + 3) ||
            (!mesh_box_is_wider(&m->bounds, b) &&
             mesh_volume_is_box(m->pos, m->idx, m->icount, b, b + 3, v->open_faces))) memset(b, 0, sizeof(v->bounds));
    }
}

static void mesh_volume_fill_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    (void)worker;
    for (MeshVolume* v = (MeshVolume*)ctx + begin; v < (MeshVolume*)ctx + end; ++v) {
        MeshVolumeHeader32* h = &v->header;
        if (h->cell == 0.0f) continue;
        /* The cuts are read back while they are built, which mapped memory would make slow. */
        const size_t bytes = (size_t)h->dim[0] * h->dim[1] * h->dim[2] * (h->cuts ? 4u : 1u);
        uint8_t* cells = (uint8_t*)malloc(bytes);
        if (cells && mesh_volume_fill(v->mesh->pos, v->mesh->idx, v->mesh->icount, h, cells)) {
            memcpy(v->out + v->offset, h, sizeof(*h));
            memcpy(v->out + v->offset + sizeof(*h), cells, bytes);
        } else {
            h->cell = 0.0f;
        }
        free(cells);
    }
}

/* Cells start at a voxel of the SDF clipmap and grow until all volumes fit the budget. A mesh that would need cells
 * above half a metre keeps its box as a hull: the box of a hill or a courtyard would shade everything in it. `scale` is
 * the largest of its instances, 0 if only entities use the mesh. Those can have any scale, now or later, so their volumes
 * have cuts, as those of meshes with a stretched instance do. */
static uint64_t mesh_volume_plan(MeshVolume* volumes, uint32_t count) {
    uint64_t total = MESH_VOLUME_BUDGET + 1u;
    for (float cell = MALPHAS_SDF_BASE_VOXEL_M; total > MESH_VOLUME_BUDGET; cell *= 1.25f) {
        total = 0u;
        for (MeshVolume* v = volumes; v < volumes + count; ++v) {
            const float* b = v->bounds;
            const float size = fmaxf(b[3] - b[0], fmaxf(b[4] - b[1], b[5] - b[2]));
            const float metres = v->scale > 0.0f ? v->scale : 1.0f;
            v->header.cell = 0.0f;
            if (!(size > 0.0f)) continue;
            /* Without an instance to tell its size, a small mesh still gets 48 cells across. */
            const float local = v->scale > 0.0f ? cell / metres : fminf(cell, size / 48.0f);
            const uint64_t bytes = mesh_volume_layout(b, b + 3, local, v->scale == 0.0f || v->stretched, &v->header);
            *v->open_faces = v->header.cell * metres > 0.5f ? MALPHAS_MESH_HULL : 0u;
            if (*v->open_faces) { v->header.cell = 0.0f; continue; }
            v->offset = total;
            total += bytes;
        }
    }
    return total;
}

/* Gives every mesh that is not a box a distance volume and indexes the instances, for the tier without ray queries. */
static void build_mesh_volumes(MalphasVkRenderer* r, const TempMesh* meshes, uint32_t count) {
    if (r->rt_enabled) return;
    MeshVolume* volumes = (MeshVolume*)calloc(count, sizeof(*volumes));
    uint8_t* group = (uint8_t*)calloc(count, sizeof(*group));
    uint64_t total = 0u;
    if (volumes && group) {
        for (uint32_t i = 0u; i < count; ++i) {
            volumes[i].mesh = &meshes[i];
            volumes[i].open_faces = &((GpuMeshBounds32*)r->buf_mesh_bounds.mapped)[i].open_faces;
        }
        for (uint32_t i = 0u; i < r->pak_inst_count; ++i) {
            const float* m = r->pak_insts[i].world;
            const uint32_t mid = r->pak_insts[i].mesh_id;
            if (mid >= count) continue;
            float lo = INFINITY, hi = 0.0f;
            for (unsigned k = 0u; k < 3u; ++k) {
                const float s = sqrtf(m[k] * m[k] + m[4u + k] * m[4u + k] + m[8u + k] * m[8u + k]);
                lo = fminf(lo, s);
                hi = fmaxf(hi, s);
            }
            volumes[mid].scale = fmaxf(volumes[mid].scale, hi);
            volumes[mid].stretched |= hi > 1.1f * lo;
        }
        mesh_dispatch(mesh_volume_measure_job, volumes, count);
        total = mesh_volume_plan(volumes, count);
        /* A box or a sphere stands for a mesh without a volume, at any distance. */
        for (uint32_t i = 0u; i < count; ++i) group[i] = volumes[i].header.cell == 0.0f;
        build_guide_index(r, &r->buf_solid_nodes, group);
        memset(group, 1, count);
    }
    const VkFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    BdaBuffer* buf = &r->buf_mesh_volumes;
    if (total && malphas_vk_create_bda_buffer_ex(r, total, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                                 host | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, host, 1u, buf) == 0) {
        GpuMeshAsset* assets = (GpuMeshAsset*)r->buf_mesh_assets.mapped;
        uint32_t built = 0u;
        for (uint32_t i = 0u; i < count; ++i) volumes[i].out = (uint8_t*)buf->mapped;
        mesh_dispatch(mesh_volume_fill_job, volumes, count);
        for (uint32_t i = 0u; i < count; ++i) {
            if (volumes[i].header.cell == 0.0f) continue;
            assets[i].volume_bda = buf->bda + volumes[i].offset;
            if (meshes[i].icount != MESH_TURNED_BOX_INDICES) group[i] = 2u;
            ++built;
        }
        fprintf(stderr, "SDF VOLUMES | meshes=%u bytes=%llu\n", built, (unsigned long long)total);
    }
    /* The first box of a mesh that needs its volume sends a World Cache ray to the distance field and ends its walk of
     * this tree, so those meshes come last. */
    build_guide_index(r, &r->buf_guide_nodes, group);
    free(group);
    free(volumes);
}

/* The table builder reads the streams through their mapping, which is uncached in device-local memory. Point it at host
 * copies of the meshes that may emit. */
static void rebuild_emissive_table(MalphasVkRenderer* r, TempMesh* meshes) {
    const BdaBuffer verts = r->buf_verts, indices = r->buf_indices;
    uint8_t* host = (uint8_t*)malloc((size_t)(verts.size + indices.size));
    if (host) {
        const GpuMaterial32* mats = (const GpuMaterial32*)r->buf_materials.mapped;
        r->buf_verts.mapped   = host;
        r->buf_indices.mapped = host + verts.size;
        for (uint32_t i = 0u; i < r->pak_inst_count; ++i) {
            const MinstRecord64* rec = &r->pak_insts[i];
            const float* e = mats[rec->material_id > 0u ? (rec->material_id - 1u) % r->material_count : 0u].emissive;
            TempMesh* m = &meshes[rec->mesh_id < r->mesh_count ? rec->mesh_id : 0u];
            if (m->in_host || (e[0] <= 0.0f && e[1] <= 0.0f && e[2] <= 0.0f)) continue;
            mesh_copy_stream(r->buf_verts.mapped, m->v_offset, m->pos, m->vcount, 12u);
            mesh_copy_stream(r->buf_indices.mapped, m->i_offset, m->idx, m->icount, sizeof(uint32_t));
            m->in_host = 1u;
        }
    }
    malphas_vk_sirius_rebuild_emissive_table(r);
    r->buf_verts   = verts;
    r->buf_indices = indices;
    free(host);
}

static int32_t try_load_mpak_into_pool(MalphasVkRenderer* r, const char* path) {
    size_t raw_sz = 0u;
    uint8_t* raw = malphas_vk_read_file(path, &raw_sz);
    if (!raw) return -1;

    MalphasMpakView mpak;
    if (malphas_mpak_open_mem(raw, raw_sz, &mpak) != 0) { free(raw); return -2; }

    uint32_t want_meshes = MAX_MESH_ASSETS;
    MalphasMpakSlice man_sl;
    if (malphas_mpak_find_path(&mpak, "manifest.mbak", &man_sl) == 0 && man_sl.size >= sizeof(MbakManifestC)) {
        MbakManifestC man;
        memcpy(&man, man_sl.data, sizeof(man));
        if (man.magic == MALPHAS_MBAK_MAGIC_U64 && man.version == MALPHAS_ASSET_VERSION_U32 &&
            man.mesh_count > 0u && man.mesh_count <= MAX_MESH_ASSETS) {
            want_meshes = man.mesh_count;
        }
    }

    const GpuMaterial32* mats = NULL;
    uint32_t mat_count = 0u;
    MalphasMpakSlice mat_sl;
    if (malphas_mpak_find_path(&mpak, "materials.mmat", &mat_sl) == 0) {
        (void)malphas_mmat_parse(mat_sl.data, (size_t)mat_sl.size, &mats, &mat_count);
    }

    TempMesh* loaded = (TempMesh*)calloc(MAX_MESH_ASSETS, sizeof(TempMesh));
    if (!loaded) { free(raw); return -3; }
    uint32_t count = 0u, total_verts = 0u, total_tris = 0u;

    for (uint32_t i = 0u; i < want_meshes; ++i) {
        char entry_path[64];
        snprintf(entry_path, sizeof(entry_path), "mesh/%u.mmesh", i);
        MalphasMpakSlice msl;
        if (malphas_mpak_find_path(&mpak, entry_path, &msl) != 0) break;

        MalphasMmeshView mv;
        if (malphas_mmesh_parse(msl.data, (size_t)msl.size, &mv) != 0) continue;

        /* The streams stay in the pack buffer, which outlives the upload. */
        TempMesh* m = &loaded[count];
        m->vcount        = mv.header.vertex_count;
        m->icount        = mv.header.index_count;
        m->meshlet_count = mv.header.meshlet_count;
        m->mat_index     = mv.header.material_index;
        m->pos           = (float*)mv.positions;
        m->attr          = (GpuVertexAttr32*)mv.attrs;
        m->idx           = (uint32_t*)mv.indices;
        memcpy(m->bounds.min_p, mv.header.aabb_min, sizeof(m->bounds.min_p));
        memcpy(m->bounds.max_p, mv.header.aabb_max, sizeof(m->bounds.max_p));
        m->bounds.proxy_flags = mv.header.flags & (MALPHAS_MESH_SPHERE_PROXY | MALPHAS_MESH_SKYLIGHT);
        total_verts += mv.header.vertex_count;
        total_tris  += mv.header.index_count / 3u;
        count++;
    }

    const uint32_t packed = count;
    /* Keep studio stage geometry in remaining slots when loading a single/few-mesh external .glb */
    if (count > 0u && count < 6u) {
        if (count <= 1u && build_proc_sphere(&loaded[1], 24u, 14u) == 0) count = 2u;
        if (count <= 2u && build_proc_torus(&loaded[2], 24u, 12u) == 0) count = 3u;
        while (count < 6u && build_proc_cube(&loaded[count]) == 0) count++;
    }

    const uint32_t own = count;
    count = append_imports(r, loaded, count);

    GpuLight64* lights = NULL;
    MalphasMpakSlice light_sl = {0};
    int32_t rc = own ? 0 : -4;
    if (!rc && malphas_mpak_find_path(&mpak, "lights.bin", &light_sl) == 0) {
        if (light_sl.kind != MALPHAS_MPAK_KIND_LIGHTS || !light_sl.size || light_sl.size % sizeof(GpuLight64) ||
            light_sl.size > MAX_GPU_LIGHTS * sizeof(GpuLight64)) {
            fprintf(stderr, "Invalid lights.bin in scene pack\n");
            rc = -5;
        } else {
            lights = (GpuLight64*)malloc((size_t)light_sl.size);
            if (lights) memcpy(lights, light_sl.data, (size_t)light_sl.size);
            else rc = -3;
        }
    }
    if (!rc) rc = upload_mesh_pool(r, loaded, own, count, mats, mat_count, &mpak, path == r->pack_path && r->mesh_count != 0u);
    if (rc) free(lights);
    if (rc == 0) {
        r->pak_lights = lights;
        r->pak_light_count = (uint32_t)(light_sl.size / sizeof(GpuLight64));
        free(r->pak_insts); r->pak_insts = NULL;
        r->pak_inst_count = 0u; r->pak_insts_seeded = 0u;
        MalphasMpakSlice isl;
        const MinstRecord64* insts = NULL;
        uint32_t icnt = 0u;
        if (malphas_mpak_find_path(&mpak, "instances.minst", &isl) == 0 &&
            malphas_minst_parse(isl.data, (size_t)isl.size, &insts, &icnt) == 0 && icnt > 0u) {
            /* Append reusable forward-sort scratch after the immutable records. */
            r->pak_insts = (MinstRecord64*)malloc((size_t)icnt * (sizeof(MinstRecord64) + sizeof(AlphaSortItem)));
            if (r->pak_insts) {
                memcpy(r->pak_insts, insts, (size_t)icnt * sizeof(MinstRecord64));
                r->pak_inst_count = icnt;
            }
        }
        build_mesh_volumes(r, loaded, count);
        rebuild_emissive_table(r, loaded);
        (void)malphas_vk_skin_load_from_mpak(r, &mpak);
        if (path != r->pack_path) snprintf(r->pack_path, sizeof(r->pack_path), "%s", path);
    }
    free_temp_meshes(loaded + packed, own - packed);
    free(loaded);
    free(raw);
    if (rc == 0) {
        fprintf(stderr, "MESH POOL | source=%s meshes=%u mats=%u insts=%u verts=%u tris=%u\n",
                path, count, r->material_count, r->pak_inst_count, total_verts, total_tris);
    }
    return rc;
}

void malphas_vk_mesh_apply_lights(const MalphasVkRenderer* r, GpuLightEnvHeader32* env) {
    if (!r->pak_light_count) return;
    /* Imported static lighting replaces the Player spotlight and implicit sun. */
    env->light_count = r->pak_light_count;
    if (!r->sun_override_active) {
        env->flags |= 2u; /* ENV_FLAG_AMBIENT makes explicit zero sun intensity meaningful. */
        env->sun_intensity = 0.0f;
    }
    memcpy(env + 1, r->pak_lights, r->pak_light_count * sizeof(GpuLight64));
}

void malphas_vk_mesh_seed_pak_instances(MalphasVkRenderer* r, uint32_t fi, uint32_t* io_dirty, uint32_t* io_draw) {
    if (!r || !io_dirty || !io_draw || !r->pak_insts || r->pak_inst_count == 0u) return;
    if (r->pak_inst_count > *io_draw) *io_draw = r->pak_inst_count;
    if (r->pak_insts_seeded >= r->pak_inst_count) {
        *io_dirty = 0u;
        return;
    }
    DirtyXformPacket* pkts = (DirtyXformPacket*)r->buf_upload_ring[fi].mapped;
    if (!pkts) return;
    const uint32_t start = r->pak_insts_seeded;
    uint32_t batch = r->pak_inst_count - start;
    if (batch > UPLOAD_RING_CAPACITY) batch = UPLOAD_RING_CAPACITY;
    for (uint32_t k = 0u; k < batch; ++k) {
        const uint32_t idx = start + k;
        const MinstRecord64* rec = &r->pak_insts[idx];
        const uint32_t mid = (rec->mesh_id < r->mesh_count) ? rec->mesh_id : 0u;
        const float* w = rec->world; /* row-major 3x4 -> column-major 3x4 (c0, c1, c2, t) */
        DirtyXformPacket* p = &pkts[k];
        p->world_rel_cam[0]  = w[0]; p->world_rel_cam[1]  = w[4]; p->world_rel_cam[2]  = w[8];
        p->world_rel_cam[3]  = w[1]; p->world_rel_cam[4]  = w[5]; p->world_rel_cam[5]  = w[9];
        p->world_rel_cam[6]  = w[2]; p->world_rel_cam[7]  = w[6]; p->world_rel_cam[8]  = w[10];
        p->world_rel_cam[9]  = w[3]; p->world_rel_cam[10] = w[7]; p->world_rel_cam[11] = w[11];
        float lcx = 0.0f, lcy = 0.0f, lcz = 0.0f, lhx = 0.5f, lhy = 0.5f, lhz = 0.5f;
        if (r->mesh_bounds) {
            const GpuMeshBounds32* b = &r->mesh_bounds[mid];
            lcx = 0.5f * (b->min_p[0] + b->max_p[0]); lcy = 0.5f * (b->min_p[1] + b->max_p[1]); lcz = 0.5f * (b->min_p[2] + b->max_p[2]);
            lhx = 0.5f * (b->max_p[0] - b->min_p[0]); lhy = 0.5f * (b->max_p[1] - b->min_p[1]); lhz = 0.5f * (b->max_p[2] - b->min_p[2]);
        }
        p->bound_sphere[0] = w[3]  + w[0] * lcx + w[1] * lcy + w[2]  * lcz;
        p->bound_sphere[1] = w[7]  + w[4] * lcx + w[5] * lcy + w[6]  * lcz;
        p->bound_sphere[2] = w[11] + w[8] * lcx + w[9] * lcy + w[10] * lcz;
        const float whx = fabsf(w[0]) * lhx + fabsf(w[1]) * lhy + fabsf(w[2])  * lhz;
        const float why = fabsf(w[4]) * lhx + fabsf(w[5]) * lhy + fabsf(w[6])  * lhz;
        const float whz = fabsf(w[8]) * lhx + fabsf(w[9]) * lhy + fabsf(w[10]) * lhz;
        const float rad = sqrtf(whx * whx + why * why + whz * whz);
        p->bound_sphere[3] = rad > 0.01f ? rad : 0.01f;
        p->gpu_slot        = idx;
        p->mesh_asset_id   = mid;
        uint32_t mat_id_out = rec->material_id;
        if (r->mesh_alpha_mask && (r->mesh_alpha_mask[mid] & 2u) != 0u) {
            mat_id_out |= 0x80000000u;
        } else if (r->buf_materials.mapped && r->material_count > 0u && rec->material_id > 0u) {
            const GpuMaterialTexInfo16* tinfos = (const GpuMaterialTexInfo16*)(
                (const uint8_t*)r->buf_materials.mapped + (size_t)MALPHAS_MAX_GPU_MATERIALS * sizeof(GpuMaterial32));
            const uint32_t midx = (rec->material_id - 1u) % r->material_count;
            if ((tinfos[midx].flags & MALPHAS_MAT_FORWARD) != 0u) mat_id_out |= 0x80000000u;
        }
        p->material_id     = mat_id_out;
        p->entity_id       = idx + 1u;
    }
    r->pak_insts_seeded = start + batch;
    *io_dirty = batch;
}

int32_t malphas_vk_mesh_pool_init(MalphasVkRenderer* r, const char* pak_path) {
    if (!r) return -1;

    const char* cand = pak_path;
    if (!cand || cand[0] == '\0') cand = getenv("MALPHAS_PAK");
    const int builtin = cand && strcmp(cand, "@builtin") == 0;
    if (!builtin && cand && cand[0] != '\0') {
        int32_t result = try_load_mpak_into_pool(r, cand);
        if (result == 0 || result == -5) return result;
        fprintf(stderr, "warn: failed to load pak '%s' (using fallback mesh pool)\n", cand);
    }
    if (!builtin && (!pak_path || pak_path[0] == '\0') && try_load_mpak_into_pool(r, "./build/assets/showcase.mpak") == 0) {
        return 0;
    }

    /* Built-in procedural smooth fallback meshes (Cube, Smooth Sphere, Smooth Torus, Plinth) */
    static TempMesh proc[MAX_MESH_ASSETS]; /* leaves room for the imports */
    memset(proc, 0, sizeof(proc));
    int32_t rc = build_proc_cube(&proc[0]);
    if (rc == 0) rc = build_proc_sphere(&proc[1], 24u, 14u);
    if (rc == 0) rc = build_proc_torus(&proc[2], 24u, 12u);
    if (rc == 0) rc = build_proc_cube(&proc[3]);
    if (rc == 0) {
        rc = upload_mesh_pool(r, proc, 4u, append_imports(r, proc, 4u), NULL, 0u, NULL, r->mesh_count != 0u);
        if (rc == 0 && r->imports) build_mesh_volumes(r, proc, r->mesh_count);
        /* Only this complete built-in pool has a known ordering. Small packs can mix sources. */
        if (rc == 0) r->gpu_telemetry.reserved0 = MALPHAS_MESH_POOL_BUILTIN;
        if (rc == 0) fprintf(stderr, "MESH POOL | source=@builtin meshes=%u mats=%u\n", r->mesh_count, r->material_count);
    }
    free_temp_meshes(proc, 4u);
    return rc;
}

int32_t malphas_vk_renderer_load_pak(void* renderer, const char* pak_path) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || !pak_path || pak_path[0] == '\0') return -1;
    return try_load_mpak_into_pool(r, pak_path);
}

#else

int32_t malphas_vk_renderer_load_pak(void* renderer, const char* pak_path) {
    (void)renderer;
    (void)pak_path;
    return -1;
}

#endif /* !MALPHAS_RG_STANDALONE */
