#ifndef MALPHAS_VK_MESH_BLAS_H
#define MALPHAS_VK_MESH_BLAS_H

/* Internal BLAS build and replacement for the mesh pool, included by pal/vk_mesh.c and tests/test_vk_rt.c. */

static int32_t build_mesh_blas(MalphasVkRenderer* r, const TempMesh* meshes, const GpuMaterialTexInfo16* infos, const MalphasMpakView* mpak) {
    MalphasOmmSet set;
    memset(&set, 0, sizeof(set));
    MalphasOmmMesh* in = r->omm.supported && mpak ? (MalphasOmmMesh*)calloc(r->mesh_count, sizeof(*in)) : NULL;
    for (uint32_t i = 0u; in && i < r->mesh_count; ++i) {
        in[i] = (MalphasOmmMesh){ meshes[i].attr, meshes[i].idx, meshes[i].icount, r->mesh_alpha_mask[i] & 2u };
    }
    if (in && malphas_omm_set_gather(&set, mpak, in, r->mesh_count, infos, r->material_count, r->omm.max_4state_subdiv)) {
        malphas_omm_set_bake(&set, malphas_job_pool_dispatch);
        r->rt_omm_set = &set;
    }
    const int32_t rc = malphas_vk_rt_rebuild_blas(r);
    r->rt_omm_set = NULL;
    malphas_omm_set_free(&set);
    free(in);
    return rc;
}

/* The rows that the BLAS build reads. All frames share the mesh table, so the old ones wait in host memory. */
typedef struct MeshRows {
    GpuMeshAsset    assets[MAX_MESH_ASSETS];
    uint32_t        vcounts[MAX_MESH_ASSETS];
    GpuMeshBounds32 bounds[MAX_MESH_ASSETS];
    uint8_t         alpha_mask[MAX_MESH_ASSETS];
} MeshRows;

/* The structures that ray queries read. */
typedef struct BlasSet {
    VkAccelerationStructureKHR* as;
    uint64_t*                   bda;
    BdaBuffer*                  bufs;
    uint32_t                    count;
    BdaBuffer                   table;
    VkMicromapEXT               omm;
    BdaBuffer                   omm_buf;
} BlasSet;

static BlasSet swap_blas_set(MalphasVkRenderer* r, BlasSet next) {
    const BlasSet was = { r->rt_blas, r->rt_blas_bda, r->buf_rt_blas, r->rt_blas_count, r->buf_rt_blas_table, r->rt_omm, r->buf_rt_omm };
    r->rt_blas           = next.as;
    r->rt_blas_bda       = next.bda;
    r->buf_rt_blas       = next.bufs;
    r->rt_blas_count     = next.count;
    r->buf_rt_blas_table = next.table;
    r->rt_omm            = next.omm;
    r->buf_rt_omm        = next.omm_buf;
    return was;
}

/* Builds the BLASes of the new meshes beside the live ones, which stay after a failure. */
static int32_t replace_mesh_blas(MalphasVkRenderer* r, const TempMesh* meshes, const GpuMaterialTexInfo16* infos, const MalphasMpakView* mpak) {
    const BlasSet fresh = { .as   = (VkAccelerationStructureKHR*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(VkAccelerationStructureKHR)),
                            .bda  = (uint64_t*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(uint64_t)),
                            .bufs = (BdaBuffer*)calloc(MALPHAS_RT_MAX_BLAS, sizeof(BdaBuffer)) };
    const BlasSet live = swap_blas_set(r, fresh);
    const int32_t rc = fresh.as && fresh.bda && fresh.bufs ? build_mesh_blas(r, meshes, infos, mpak) : -1;
    const BlasSet made = swap_blas_set(r, live);
    if (rc == 0) {
        malphas_vk_rt_destroy_blas(r);
        (void)swap_blas_set(r, made);
    }
    const BlasSet* gone = rc == 0 ? &live : &made;
    free(gone->as);
    free(gone->bda);
    free(gone->bufs);
    return rc;
}

#endif /* MALPHAS_VK_MESH_BLAS_H */
