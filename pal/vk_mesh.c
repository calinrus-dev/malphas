#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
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
        if (e.data_offset < hdr.data_offset || e.data_offset > hdr.total_size) return -5;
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

#include "vk_internal.h"
#include "vk_guide_bvh.h"
#include "vk_mesh_volume.h"
#include "vk_sirius.h"
#include "pal_jobs.h"
#include "vk_alpha_sort.h"

#define MALPHAS_MPAK_MAX_FILE_BYTES (2048ULL * 1024ULL * 1024ULL)
#define MALPHAS_PI_F 3.14159265358979323846f

typedef struct TempMesh {
    float*           pos;
    GpuVertexAttr32* attr;
    uint32_t*        idx;
    uint32_t         vcount;
    uint32_t         icount;
    uint32_t         meshlet_count;
    uint32_t         mat_index;
    GpuMeshBounds32  bounds;
} TempMesh;

#include "vk_mesh_proc.h"
#include "vk_mesh_upload.h"
#include "vk_mesh_volume_build.h"

static uint8_t* read_file_bounded(const char* path, size_t* out_size) {
    if (!path || !out_size) return NULL;
    *out_size = 0u;
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz <= 0L || (uint64_t)sz > (uint64_t)MALPHAS_MPAK_MAX_FILE_BYTES) { fclose(f); return NULL; }
    rewind(f);
    uint8_t* buf = (uint8_t*)malloc((size_t)sz);
    if (!buf) { fclose(f); return NULL; }
    if (fread(buf, 1u, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *out_size = (size_t)sz;
    return buf;
}

void malphas_vk_mesh_pool_destroy(MalphasVkRenderer* r) {
    if (!r) return;
    malphas_vk_tex_destroy_all(r);
    malphas_vk_skin_unload(r);
    malphas_vk_destroy_bda_buffer(r, &r->buf_verts);
    malphas_vk_destroy_bda_buffer(r, &r->buf_attrs);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indices);
    malphas_vk_destroy_bda_buffer(r, &r->buf_mesh_bounds);
    malphas_vk_destroy_bda_buffer(r, &r->buf_guide_nodes);
    malphas_vk_destroy_bda_buffer(r, &r->buf_solid_nodes);
    malphas_vk_destroy_bda_buffer(r, &r->buf_mesh_volumes);
    malphas_vk_destroy_bda_buffer(r, &r->buf_materials);
    free(r->pak_lights);
    r->pak_lights = NULL;
    r->pak_light_count = 0u;
    r->mesh_count     = 0u;
    r->gpu_telemetry.reserved0 = 0u;
    r->material_count = 0u;
    malphas_vk_sirius_rebuild_emissive_table(r);
}

static int32_t try_load_mpak_into_pool(MalphasVkRenderer* r, const char* path) {
    size_t raw_sz = 0u;
    uint8_t* raw = read_file_bounded(path, &raw_sz);
    if (!raw) return -1;

    MalphasMpakView mpak;
    if (malphas_mpak_open_mem(raw, raw_sz, &mpak) != 0) {
        free(raw);
        return -2;
    }

    uint32_t want_meshes = MAX_MESH_ASSETS;
    MalphasMpakSlice man_sl;
    if (malphas_mpak_find_path(&mpak, "manifest.mbak", &man_sl) == 0 && man_sl.size >= sizeof(MbakManifestC)) {
        MbakManifestC man;
        memcpy(&man, man_sl.data, sizeof(man));
        if (man.magic == MALPHAS_MBAK_MAGIC_U64 && man.mesh_count > 0u && man.mesh_count <= MAX_MESH_ASSETS) {
            want_meshes = man.mesh_count;
        }
    }

    const GpuMaterial32* mats = NULL;
    uint32_t mat_count = 0u;
    MalphasMpakSlice mat_sl;
    if (malphas_mpak_find_path(&mpak, "materials.mmat", &mat_sl) == 0) {
        (void)malphas_mmat_parse(mat_sl.data, (size_t)mat_sl.size, &mats, &mat_count);
    }

    const uint32_t loaded_cap = want_meshes > 6u ? want_meshes : 6u;
    TempMesh* loaded = (TempMesh*)calloc(loaded_cap, sizeof(TempMesh));
    if (!loaded) { free(raw); return -3; }
    uint32_t count = 0u;
    uint32_t total_verts = 0u;
    uint32_t total_tris = 0u;

    for (uint32_t i = 0u; i < want_meshes; ++i) {
        char entry_path[64];
        snprintf(entry_path, sizeof(entry_path), "mesh/%u.mmesh", i);
        MalphasMpakSlice msl;
        if (malphas_mpak_find_path(&mpak, entry_path, &msl) != 0) break;

        MalphasMmeshView mv;
        if (malphas_mmesh_parse(msl.data, (size_t)msl.size, &mv) != 0) continue;

        loaded[count].vcount        = mv.header.vertex_count;
        loaded[count].icount        = mv.header.index_count;
        loaded[count].meshlet_count = mv.header.meshlet_count;
        loaded[count].mat_index     = mv.header.material_index;
        loaded[count].pos           = (float*)malloc((size_t)mv.header.vertex_count * 12u);
        loaded[count].attr          = (GpuVertexAttr32*)malloc((size_t)mv.header.vertex_count * sizeof(GpuVertexAttr32));
        loaded[count].idx           = (uint32_t*)malloc((size_t)mv.header.index_count * sizeof(uint32_t));
        if (!loaded[count].pos || !loaded[count].attr || !loaded[count].idx) {
            free_temp_meshes(loaded, count + 1u);
            free(loaded);
            free(raw);
            return -3;
        }
        memcpy(loaded[count].pos,  mv.positions, (size_t)mv.header.vertex_count * 12u);
        memcpy(loaded[count].attr, mv.attrs,     (size_t)mv.header.vertex_count * sizeof(GpuVertexAttr32));
        memcpy(loaded[count].idx,  mv.indices,   (size_t)mv.header.index_count * sizeof(uint32_t));
        loaded[count].bounds.min_p[0] = mv.header.aabb_min[0];
        loaded[count].bounds.min_p[1] = mv.header.aabb_min[1];
        loaded[count].bounds.min_p[2] = mv.header.aabb_min[2];
        loaded[count].bounds.proxy_flags = mv.header.flags & (MALPHAS_MESH_SPHERE_PROXY | MALPHAS_MESH_SKYLIGHT);
        loaded[count].bounds.max_p[0] = mv.header.aabb_max[0];
        loaded[count].bounds.max_p[1] = mv.header.aabb_max[1];
        loaded[count].bounds.max_p[2] = mv.header.aabb_max[2];
        loaded[count].bounds.open_faces = 0u;
        total_verts += mv.header.vertex_count;
        total_tris  += mv.header.index_count / 3u;
        count++;
    }

    /* Keep studio stage geometry in remaining slots when loading a single/few-mesh external .glb */
    if (count > 0u && count < 6u) {
        if (count <= 1u && build_proc_sphere(&loaded[1], 24u, 14u) == 0) count = 2u;
        if (count <= 2u && build_proc_torus(&loaded[2], 24u, 12u) == 0) count = 3u;
        while (count < 6u) {
            if (build_proc_cube(&loaded[count]) != 0) break;
            count++;
        }
    }

    GpuLight64* lights = NULL;
    MalphasMpakSlice light_sl = {0};
    int32_t rc = count ? 0 : -4;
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
    if (!rc) rc = upload_mesh_pool(r, loaded, count, mats, mat_count, &mpak);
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
        build_guide_index(r, &r->buf_guide_nodes, NULL);
        build_mesh_volumes(r, loaded, count);
        malphas_vk_sirius_rebuild_emissive_table(r);
        (void)malphas_vk_skin_load_from_mpak(r, &mpak);
    }
    free_temp_meshes(loaded, count);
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
    TempMesh proc[4];
    memset(proc, 0, sizeof(proc));
    int32_t rc = build_proc_cube(&proc[0]);
    if (rc == 0) rc = build_proc_sphere(&proc[1], 24u, 14u);
    if (rc == 0) rc = build_proc_torus(&proc[2], 24u, 12u);
    if (rc == 0) rc = build_proc_cube(&proc[3]);
    if (rc == 0) {
        rc = upload_mesh_pool(r, proc, 4u, NULL, 0u, NULL);
        /* Only this complete built-in pool has a known ordering. Small packs can mix sources. */
        if (rc == 0) r->gpu_telemetry.reserved0 = MALPHAS_MESH_POOL_BUILTIN;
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
