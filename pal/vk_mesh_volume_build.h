#ifndef MALPHAS_VK_MESH_VOLUME_BUILD_H
#define MALPHAS_VK_MESH_VOLUME_BUILD_H

/* Internal guide index and distance volume builders included only by pal/vk_mesh.c. */

#include <inttypes.h>

/* `solid` marks the meshes to keep, all without it. */
static void build_guide_index(MalphasVkRenderer* r, BdaBuffer* buf, const uint8_t* solid) {
    if (!r->pak_inst_count || r->rt_enabled) return;
    const VkDeviceSize bytes = (2u * r->pak_inst_count - 1u) * sizeof(GuideNode32);
    const VkFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    if (malphas_vk_create_bda_buffer_ex(r, bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                        host | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, host, 1u, buf) == 0) {
        if (!malphas_guide_build((GuideNode32*)buf->mapped, r->pak_insts, r->pak_inst_count,
                                 r->mesh_bounds, r->mesh_count, solid)) malphas_vk_destroy_bda_buffer(r, buf);
    }
    if (!solid) fprintf(stderr, "SIRIUS GUIDE | slots=%u index=%s bytes=%" PRIu64 "\n", r->pak_inst_count,
                        buf->bda ? "bvh" : "linear", (uint64_t)(buf->bda ? bytes : 0u));
}

#define MESH_VOLUME_BUDGET (64ULL * 1024ULL * 1024ULL)

typedef struct MeshVolumeWork {
    const TempMesh*     meshes;
    MeshVolumeHeader32* headers;  /* a cell size of 0 marks a mesh without a volume */
    float             (*bounds)[6];
    GpuMeshBounds32*    boxes;
    uint64_t*           offsets;
    uint8_t*            out;
} MeshVolumeWork;

static void mesh_volume_measure_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    const MeshVolumeWork* w = (const MeshVolumeWork*)ctx;
    (void)worker;
    for (uint32_t i = begin; i < end; ++i) {
        const TempMesh* m = &w->meshes[i];
        float* b = w->bounds[i];
        if ((m->bounds.proxy_flags & (MALPHAS_MESH_SPHERE_PROXY | MALPHAS_MESH_SKYLIGHT)) != 0u ||
            !mesh_volume_bounds(m->pos, m->idx, m->icount, b, b + 3) ||
            mesh_volume_is_box(m->pos, m->idx, m->icount, b, b + 3, &w->boxes[i].open_faces)) memset(b, 0, sizeof(w->bounds[i]));
    }
}

static void mesh_volume_fill_job(void* ctx, uint32_t begin, uint32_t end, uint32_t worker) {
    const MeshVolumeWork* w = (const MeshVolumeWork*)ctx;
    (void)worker;
    for (uint32_t i = begin; i < end; ++i) {
        const TempMesh* m = &w->meshes[i];
        MeshVolumeHeader32* h = &w->headers[i];
        if (h->cell == 0.0f) continue;
        /* The cuts are read back while they are built, which mapped memory would make slow. */
        const size_t bytes = (size_t)h->dim[0] * h->dim[1] * h->dim[2] * (h->cuts ? 4u : 1u);
        uint8_t* cells = (uint8_t*)malloc(bytes);
        if (cells && mesh_volume_fill(m->pos, m->idx, m->icount, h, cells)) {
            memcpy(w->out + w->offsets[i], h, sizeof(*h));
            memcpy(w->out + w->offsets[i] + sizeof(*h), cells, bytes);
        } else {
            h->cell = 0.0f;
        }
        free(cells);
    }
}

static void mesh_volume_dispatch(MalphasJobFn job, MeshVolumeWork* w, uint32_t count) {
    void* fn = NULL;
    memcpy(&fn, &job, sizeof(fn));
    malphas_job_pool_dispatch(fn, w, count, 1u);
}

/* Cells start at a voxel of the SDF clipmap and grow until all volumes fit the budget. A mesh that would need cells
 * above half a metre keeps its box. `scale` is the largest of its instances, 0 if only entities use the mesh. Those can
 * have any scale, now or later, so their volumes have cuts, as those of meshes with a stretched instance do. */
static uint64_t mesh_volume_plan(MeshVolumeWork* w, const float* scale, const uint8_t* stretched, uint32_t count) {
    uint64_t total = MESH_VOLUME_BUDGET + 1u;
    for (float cell = MALPHAS_SDF_BASE_VOXEL_M; total > MESH_VOLUME_BUDGET; cell *= 1.25f) {
        total = 0u;
        for (uint32_t i = 0u; i < count; ++i) {
            const float* b = w->bounds[i];
            const float size = fmaxf(b[3] - b[0], fmaxf(b[4] - b[1], b[5] - b[2]));
            const float metres = scale[i] > 0.0f ? scale[i] : 1.0f;
            w->headers[i].cell = 0.0f;
            if (!(size > 0.0f)) continue;
            /* Without an instance to tell its size, a small mesh still gets 48 cells across. */
            const float local = scale[i] > 0.0f ? cell / metres : fminf(cell, size / 48.0f);
            const uint32_t cuts = scale[i] == 0.0f || stretched[i];
            const uint64_t bytes = mesh_volume_layout(b, b + 3, local, cuts, &w->headers[i]);
            if (w->headers[i].cell * metres > 0.5f) { w->headers[i].cell = 0.0f; continue; }
            w->offsets[i] = total;
            total += bytes;
        }
    }
    return total;
}

/* Gives every mesh that is not a box a distance volume, for the tier without ray queries. */
static void build_mesh_volumes(MalphasVkRenderer* r, const TempMesh* meshes, uint32_t count) {
    if (r->rt_enabled) return;
    MeshVolumeWork w = { meshes, NULL, NULL, (GpuMeshBounds32*)r->buf_mesh_bounds.mapped, NULL, NULL };
    float* scale = (float*)calloc(count, sizeof(*scale));
    uint8_t* stretched = (uint8_t*)calloc(count, sizeof(*stretched));
    uint8_t* solid = (uint8_t*)calloc(count, sizeof(*solid));
    w.headers    = (MeshVolumeHeader32*)calloc(count, sizeof(*w.headers));
    w.bounds     = (float(*)[6])calloc(count, sizeof(*w.bounds));
    w.offsets    = (uint64_t*)calloc(count, sizeof(*w.offsets));
    uint64_t total = 0u;
    if (scale && stretched && solid && w.headers && w.bounds && w.offsets) {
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
            scale[mid] = fmaxf(scale[mid], hi);
            stretched[mid] |= hi > 1.1f * lo;
        }
        mesh_volume_dispatch(mesh_volume_measure_job, &w, count);
        total = mesh_volume_plan(&w, scale, stretched, count);
        /* The measure clears the bounds of a mesh whose box or sphere is its shape. */
        for (uint32_t i = 0u; i < count; ++i) solid[i] = memcmp(w.bounds[i], (const float[6]){ 0.0f }, sizeof(w.bounds[i])) == 0;
        build_guide_index(r, &r->buf_solid_nodes, solid);
    }
    const VkFlags host = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    BdaBuffer* buf = &r->buf_mesh_volumes;
    if (total && malphas_vk_create_bda_buffer_ex(r, total, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                                 host | VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, host, 1u, buf) == 0) {
        GpuMeshAsset* assets = (GpuMeshAsset*)r->buf_mesh_assets.mapped;
        uint32_t built = 0u;
        w.out = (uint8_t*)buf->mapped;
        mesh_volume_dispatch(mesh_volume_fill_job, &w, count);
        for (uint32_t i = 0u; i < count; ++i) {
            if (w.headers[i].cell == 0.0f) continue;
            assets[i].volume_bda = buf->bda + w.offsets[i];
            ++built;
        }
        fprintf(stderr, "SDF VOLUMES | meshes=%u bytes=%" PRIu64 "\n", built, total);
    }
    free(w.offsets);
    free(w.bounds);
    free(w.headers);
    free(solid);
    free(stretched);
    free(scale);
}

#endif /* MALPHAS_VK_MESH_VOLUME_BUILD_H */
