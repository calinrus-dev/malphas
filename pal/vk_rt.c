#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_rt.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t align_up_u64(uint64_t v, uint64_t a) {
    return (v + (a - 1ULL)) & ~(a - 1ULL);
}

int32_t malphas_vk_rt_load_dispatch(MalphasVkRenderer* r, PFN_vkGetDeviceProcAddr gdpa) {
    if (!r || !r->device || !gdpa || !r->rt_enabled) return 0;
    r->create_as      = (PFN_vkCreateAccelerationStructureKHR)gdpa(r->device, "vkCreateAccelerationStructureKHR");
    r->destroy_as     = (PFN_vkDestroyAccelerationStructureKHR)gdpa(r->device, "vkDestroyAccelerationStructureKHR");
    r->get_as_sizes   = (PFN_vkGetAccelerationStructureBuildSizesKHR)gdpa(r->device, "vkGetAccelerationStructureBuildSizesKHR");
    r->get_as_bda     = (PFN_vkGetAccelerationStructureDeviceAddressKHR)gdpa(r->device, "vkGetAccelerationStructureDeviceAddressKHR");
    r->cmd_build_as   = (PFN_vkCmdBuildAccelerationStructuresKHR)gdpa(r->device, "vkCmdBuildAccelerationStructuresKHR");
    if (!r->create_as || !r->destroy_as || !r->get_as_sizes || !r->get_as_bda || !r->cmd_build_as) {
        r->rt_enabled = 0u;
        return -1;
    }
    return 0;
}

int32_t malphas_vk_rt_create_pipeline(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir || !r->rt_enabled) return 0;

    VkPushConstantRange pcr = {
        VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(TlasBuildPushConstantsGPU)
    };
    VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    plci.pushConstantRangeCount = 1u;
    plci.pPushConstantRanges    = &pcr;
    if (r->create_pipe_layout(r->device, &plci, NULL, &r->rt_tlas_inst_layout) != VK_SUCCESS) {
        return -1;
    }

    VkShaderModule cs = malphas_vk_load_spv_module(r, shader_dir, "rt_tlas_instances.comp.spv");
    if (!cs) {
        r->rt_enabled = 0u;
        return 0;
    }

    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.module = cs;
    cpci.stage.pName  = "main";
    cpci.layout       = r->rt_tlas_inst_layout;
    int32_t rc = (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->rt_tlas_inst_pipe) == VK_SUCCESS) ? 0 : -2;
    r->destroy_shader_module(r->device, cs, NULL);
    return rc;
}

void malphas_vk_rt_destroy_pipeline(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->rt_tlas_inst_pipe)   { r->destroy_pipe(r->device, r->rt_tlas_inst_pipe, NULL); r->rt_tlas_inst_pipe = 0; }
    if (r->rt_tlas_inst_layout) { r->destroy_pipe_layout(r->device, r->rt_tlas_inst_layout, NULL); r->rt_tlas_inst_layout = 0; }
    r->rt_tlas_built = 0u; /* the shaders reloaded after this may write other rows */
}

void malphas_vk_rt_destroy_blas(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->destroy_as && r->rt_blas && r->rt_blas_bda && r->buf_rt_blas) {
        for (uint32_t i = 0u; i < MALPHAS_RT_MAX_BLAS; ++i) { /* the posed rows lie past rt_blas_count */
            if (r->rt_blas[i]) {
                r->destroy_as(r->device, r->rt_blas[i], NULL);
                r->rt_blas[i] = 0;
            }
            r->rt_blas_bda[i] = 0ULL;
            malphas_vk_destroy_bda_buffer(r, &r->buf_rt_blas[i]);
        }
    }
    r->rt_blas_count = 0u;
    r->rt_tlas_built = 0u;
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_blas_table);
    if (r->rt_omm) { r->omm.vkDestroyMicromapEXT(r->device, r->rt_omm, NULL); r->rt_omm = 0; }
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_omm);
}

void malphas_vk_rt_destroy(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->rt_tlas && r->destroy_as) {
        r->destroy_as(r->device, r->rt_tlas, NULL);
        r->rt_tlas = 0;
    }
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_scratch);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_instances);
    r->rt_tlas_capacity = 0u;
    r->rt_tlas_instances = 0u;
    malphas_vk_rt_destroy_blas(r);
    malphas_vk_rt_destroy_pipeline(r);
}

static uint32_t blas_geometry_flags(const MalphasVkRenderer* r, uint32_t mesh) {
    return (r->mesh_alpha_mask && r->mesh_alpha_mask[mesh]) ? 0u : VK_GEOMETRY_OPAQUE_BIT_KHR;
}

static void blas_describe(
    const MalphasVkRenderer* r, const GpuMeshAsset* asset, uint32_t vertex_count, uint32_t mesh,
    VkAccelerationStructureGeometryKHR* geo, VkAccelerationStructureBuildGeometryInfoKHR* bgi
) {
    memset(geo, 0, sizeof(*geo));
    geo->sType                                       = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR;
    geo->geometryType                                = VK_GEOMETRY_TYPE_TRIANGLES_KHR;
    geo->flags                                       = blas_geometry_flags(r, mesh);
    geo->geometry.triangles.sType                    = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_TRIANGLES_DATA_KHR;
    geo->geometry.triangles.vertexFormat             = VK_FORMAT_R32G32B32_SFLOAT;
    geo->geometry.triangles.vertexData.deviceAddress = asset->vertex_pos_bda;
    geo->geometry.triangles.vertexStride             = 12ULL;
    geo->geometry.triangles.maxVertex                = vertex_count - 1u;
    geo->geometry.triangles.indexType                = VK_INDEX_TYPE_UINT32;
    geo->geometry.triangles.indexData.deviceAddress  = asset->index_bda;
    memset(bgi, 0, sizeof(*bgi));
    bgi->sType         = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR;
    bgi->type          = VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
    bgi->flags         = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                         VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR;
    bgi->mode          = VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    bgi->geometryCount = 1u;
    bgi->pGeometries   = geo;
}

/* Creates the structure that `bgi` builds, and adds its scratch bytes to `scratch`. */
static int32_t blas_create(
    MalphasVkRenderer* r, VkAccelerationStructureBuildGeometryInfoKHR* bgi, uint32_t triangles,
    VkAccelerationStructureKHR* as, uint64_t* bda, BdaBuffer* buf, uint64_t* scratch
) {
    const VkFlags dev_loc = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    VkAccelerationStructureBuildSizesInfoKHR sz;
    memset(&sz, 0, sizeof(sz));
    sz.sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR;
    r->get_as_sizes(r->device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, bgi, &triangles, &sz);
    const uint64_t bytes = align_up_u64(sz.accelerationStructureSize, 256ULL);
    if (malphas_vk_create_bda_buffer_ex(r, bytes, VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR, dev_loc, dev_loc, 0u, buf) != 0) return -3;

    VkAccelerationStructureCreateInfoKHR asci;
    memset(&asci, 0, sizeof(asci));
    asci.sType  = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR;
    asci.buffer = buf->buf;
    asci.size   = bytes;
    asci.type   = VK_ACCELERATION_STRUCTURE_TYPE_BOTTOM_LEVEL_KHR;
    if (r->create_as(r->device, &asci, NULL, as) != VK_SUCCESS) {
        *as = 0; /* undefined after an error, and the caller destroys what it finds */
        return -4;
    }

    const VkAccelerationStructureDeviceAddressInfoKHR info = {
        .sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_DEVICE_ADDRESS_INFO_KHR, .accelerationStructure = *as
    };
    *bda = r->get_as_bda(r->device, &info);
    bgi->dstAccelerationStructure  = *as;
    bgi->scratchData.deviceAddress = *scratch; /* an offset until the scratch buffer exists */
    *scratch = align_up_u64(*scratch + sz.buildScratchSize, 256ULL);
    return 0;
}

#define OMM_LEVELS (MALPHAS_OMM_MAX_LEVEL + 1u)

/* Build inputs of the shared micromap. They stay alive until the queue is idle. */
typedef struct OmmBuild {
    BdaBuffer              input;
    BdaBuffer              scratch;
    VkMicromapUsageEXT*    usage; /* OMM_LEVELS per mesh */
    VkAccelerationStructureTrianglesOpacityMicromapEXT* geometry;
    VkMicromapUsageEXT     totals[OMM_LEVELS];
    VkMicromapBuildInfoEXT info;
} OmmBuild;

static void omm_build_free(MalphasVkRenderer* r, OmmBuild* b) {
    malphas_vk_destroy_bda_buffer(r, &b->input);
    malphas_vk_destroy_bda_buffer(r, &b->scratch);
    free(b->usage);
    free(b->geometry);
    memset(b, 0, sizeof(*b));
}

/* Creates the micromap of r->rt_omm_set. Without one the BLASes are built with the shader test alone. */
static int omm_build_prepare(MalphasVkRenderer* r, uint32_t mesh_count, OmmBuild* b) {
    const MalphasOmmSet* set = r->rt_omm_set;
    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;
    memset(b, 0, sizeof(*b));
    if (!set) return 0;
    const VkFlags dev_loc  = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    /* Both micromap inputs start on 256 bytes. The extra 256 bytes make up for the alignment of the buffer. */
    const uint64_t data_off = align_up_u64((uint64_t)set->triangle_count * sizeof(VkMicromapTriangleEXT), 256ULL);
    const uint64_t prim_off = align_up_u64(data_off + set->data_bytes, 256ULL);
    int32_t* index = (int32_t*)malloc((size_t)set->triangle_count * sizeof(*index));
    b->usage    = (VkMicromapUsageEXT*)calloc((size_t)mesh_count * OMM_LEVELS, sizeof(*b->usage));
    b->geometry = (VkAccelerationStructureTrianglesOpacityMicromapEXT*)calloc(mesh_count, sizeof(*b->geometry));
    if (!index || !b->usage || !b->geometry ||
        malphas_vk_create_bda_buffer_ex(
            r, 256ULL + prim_off + (uint64_t)set->prim_count * sizeof(int32_t),
            VK_BUFFER_USAGE_MICROMAP_BUILD_INPUT_READ_ONLY_BIT_EXT | VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR,
            dev_loc | host_vis, host_vis, 1u, &b->input) != 0) goto fail;

    const VkDeviceAddress base = align_up_u64(b->input.bda, 256ULL);
    uint8_t* mapped = (uint8_t*)b->input.mapped + (base - b->input.bda);
    VkMicromapTriangleEXT* tris = (VkMicromapTriangleEXT*)mapped;
    int32_t* prims = (int32_t*)(mapped + prim_off);
    int32_t mixed = 0;
    for (uint32_t l = 0u; l < OMM_LEVELS; ++l) {
        b->totals[l].subdivisionLevel = l;
        b->totals[l].format = VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT;
    }
    for (uint32_t i = 0u; i < set->triangle_count; ++i) {
        const MalphasOmmTriangle* t = &set->triangles[i];
        index[i] = t->index;
        if (t->index != MALPHAS_OMM_MIXED) continue;
        const VkMicromapTriangleEXT tri = { t->data_offset, (uint16_t)t->level, VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT };
        tris[mixed] = tri;
        index[i] = mixed++;
        ++b->totals[t->level].count;
    }
    if (mixed == 0) goto fail;
    memcpy(mapped + data_off, set->data, set->data_bytes);
    for (uint32_t i = 0u; i < set->prim_count; ++i) prims[i] = index[set->prims[i]];

    b->info.sType = VK_STRUCTURE_TYPE_MICROMAP_BUILD_INFO_EXT;
    b->info.type  = VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT;
    b->info.flags = VK_BUILD_MICROMAP_PREFER_FAST_TRACE_BIT_EXT;
    b->info.mode  = VK_BUILD_MICROMAP_MODE_BUILD_EXT;
    b->info.usageCountsCount = OMM_LEVELS;
    b->info.pUsageCounts     = b->totals;
    b->info.data.deviceAddress          = base + data_off;
    b->info.triangleArray.deviceAddress = base;
    b->info.triangleArrayStride         = sizeof(VkMicromapTriangleEXT);
    VkMicromapBuildSizesInfoEXT sizes;
    memset(&sizes, 0, sizeof(sizes));
    sizes.sType = VK_STRUCTURE_TYPE_MICROMAP_BUILD_SIZES_INFO_EXT;
    r->omm.vkGetMicromapBuildSizesEXT(r->device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &b->info, &sizes);
    VkMicromapCreateInfoEXT mci;
    memset(&mci, 0, sizeof(mci));
    mci.sType = VK_STRUCTURE_TYPE_MICROMAP_CREATE_INFO_EXT;
    mci.size  = sizes.micromapSize;
    mci.type  = VK_MICROMAP_TYPE_OPACITY_MICROMAP_EXT;
    if (malphas_vk_create_bda_buffer_ex(r, sizes.micromapSize, VK_BUFFER_USAGE_MICROMAP_STORAGE_BIT_EXT,
                                        dev_loc, dev_loc, 0u, &r->buf_rt_omm) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sizes.buildScratchSize + 256ULL, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                                        dev_loc, dev_loc, 0u, &b->scratch) != 0) goto fail;
    mci.buffer = r->buf_rt_omm.buf;
    if (r->omm.vkCreateMicromapEXT(r->device, &mci, NULL, &r->rt_omm) != VK_SUCCESS) { r->rt_omm = 0; goto fail; }
    b->info.dstMicromap = r->rt_omm;
    b->info.scratchData.deviceAddress = align_up_u64(b->scratch.bda, 256ULL);

    for (uint32_t m = 0u; m < mesh_count; ++m) {
        if (!set->mesh_first[m]) continue;
        const uint32_t first = set->mesh_first[m] - 1u;
        VkMicromapUsageEXT* usage = &b->usage[(size_t)m * OMM_LEVELS];
        for (uint32_t l = 0u; l < OMM_LEVELS; ++l) {
            usage[l].subdivisionLevel = l;
            usage[l].format = VK_OPACITY_MICROMAP_FORMAT_4_STATE_EXT;
        }
        for (uint32_t p = first; p < first + assets[m].index_count / 3u; ++p) {
            const MalphasOmmTriangle* t = &set->triangles[set->prims[p]];
            if (t->index == MALPHAS_OMM_MIXED) ++usage[t->level].count;
        }
        b->geometry[m].sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_TRIANGLES_OPACITY_MICROMAP_EXT;
        b->geometry[m].indexType = VK_INDEX_TYPE_UINT32;
        b->geometry[m].indexBuffer.deviceAddress = base + prim_off + (uint64_t)first * sizeof(int32_t);
        b->geometry[m].indexStride = sizeof(int32_t);
        b->geometry[m].usageCountsCount = OMM_LEVELS;
        b->geometry[m].pUsageCounts = usage;
        b->geometry[m].micromap = r->rt_omm;
    }
    free(index);
    fprintf(stderr, "VK_RT OMM | %u masked triangles share %d micromap entries (%.2f KiB)\n",
            set->prim_count, mixed, (double)sizes.micromapSize / 1024.0);
    return 1;

fail:
    free(index);
    omm_build_free(r, b);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_omm);
    return 0;
}

static void omm_build_record(MalphasVkRenderer* r, VkCommandBuffer cb, const OmmBuild* b) {
    r->omm.vkCmdBuildMicromapsEXT(cb, 1u, &b->info);
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_MICROMAP_BUILD_BIT_EXT, VK_ACCESS_2_MICROMAP_WRITE_BIT_EXT,
        VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR, VK_ACCESS_2_MICROMAP_READ_BIT_EXT
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

int32_t malphas_vk_rt_rebuild_blas(MalphasVkRenderer* r) {
    if (!r || !r->device || !r->rt_enabled || !r->create_as || r->mesh_count == 0u ||
        !r->rt_blas || !r->rt_blas_bda || !r->buf_rt_blas || !r->mesh_vcounts) return 0;
    if (r->device_wait_idle) r->device_wait_idle(r->device);
    malphas_vk_rt_destroy_blas(r);

    const uint32_t n = r->mesh_count < MALPHAS_RT_MAX_BLAS ? r->mesh_count : MALPHAS_RT_MAX_BLAS;
    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;
    if (!assets) return -1;
    /* The TLAS is created before any BLAS can fail: the shaders always have it bound, and a failure
     * leaves rt_blas_count at 0, so the next TLAS build replaces the stale one with inactive instances. */
    if (malphas_vk_rt_ensure_tlas(r, MALPHAS_RT_MAX_TLAS_INSTANCES) != 0) return -7;

    const VkFlags ssbo     = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags dev_loc  = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

    VkAccelerationStructureGeometryKHR*          geos = (VkAccelerationStructureGeometryKHR*)calloc(n, sizeof(*geos));
    VkAccelerationStructureBuildGeometryInfoKHR* bgi  = (VkAccelerationStructureBuildGeometryInfoKHR*)calloc(n, sizeof(*bgi));
    VkAccelerationStructureBuildRangeInfoKHR*    ranges = (VkAccelerationStructureBuildRangeInfoKHR*)calloc(n, sizeof(*ranges));
    const VkAccelerationStructureBuildRangeInfoKHR** p_ranges =
        (const VkAccelerationStructureBuildRangeInfoKHR**)calloc(n, sizeof(*p_ranges));
    if (!geos || !bgi || !ranges || !p_ranges) {
        free(geos); free(bgi); free(ranges); free(p_ranges);
        return -1;
    }
    OmmBuild omm;
    const int use_omm = omm_build_prepare(r, n, &omm);
    uint64_t total_scratch = 0ULL;
    uint64_t total_blas_bytes = 0ULL;
    int32_t  err = 0;

    for (uint32_t i = 0u; i < n; ++i) {
        const uint32_t tri_cnt = assets[i].index_count / 3u;
        const uint32_t v_cnt   = r->mesh_vcounts[i];
        if (tri_cnt == 0u || v_cnt == 0u) { err = -2; break; }

        blas_describe(r, &assets[i], v_cnt, i, &geos[i], &bgi[i]);
        if (use_omm && omm.geometry[i].micromap) geos[i].geometry.triangles.pNext = &omm.geometry[i];
        r->rt_blas_count = i + 1u;
        err = blas_create(r, &bgi[i], tri_cnt, &r->rt_blas[i], &r->rt_blas_bda[i], &r->buf_rt_blas[i], &total_scratch);
        if (err != 0) break;
        total_blas_bytes += r->buf_rt_blas[i].size;

        ranges[i].primitiveCount  = tri_cnt;
        ranges[i].primitiveOffset = 0u;
        ranges[i].firstVertex     = 0u;
        ranges[i].transformOffset = 0u;
        p_ranges[i]               = &ranges[i];
    }

    if (err != 0) {
        omm_build_free(r, &omm);
        free(geos); free(bgi); free(ranges); free(p_ranges);
        malphas_vk_rt_destroy_blas(r);
        return err;
    }

    BdaBuffer scratch;
    memset(&scratch, 0, sizeof(scratch));
    const uint64_t scratch_alloc = total_scratch > 256ULL ? total_scratch : 256ULL;
    if (malphas_vk_create_bda_buffer_ex(r, scratch_alloc, ssbo, dev_loc, dev_loc, 0u, &scratch) != 0) {
        omm_build_free(r, &omm);
        free(geos); free(bgi); free(ranges); free(p_ranges);
        malphas_vk_rt_destroy_blas(r);
        return -5;
    }
    for (uint32_t i = 0u; i < n; ++i) {
        bgi[i].scratchData.deviceAddress += scratch.bda;
    }

    /* One-shot synchronous GPU BLAS build for all loaded meshes */
    VkCommandBuffer cb = r->cmd_buf[0];
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->begin_cmd_buf(cb, &cbbi);
    if (use_omm) omm_build_record(r, cb, &omm);
    r->cmd_build_as(cb, n, bgi, p_ranges);
    r->end_cmd_buf(cb);

    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType              = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1u;
    si.pCommandBuffers    = &cb;
    r->queue_submit(r->queue, 1u, &si, 0);
    r->device_wait_idle(r->device);
    malphas_vk_destroy_bda_buffer(r, &scratch);
    omm_build_free(r, &omm);
    free(geos); free(bgi); free(ranges); free(p_ranges);

    /* Upload 64-entry BLAS BDA lookup table for GPU-driven TLAS instance assembly */
    if (malphas_vk_create_bda_buffer_ex(
            r, (VkDeviceSize)MALPHAS_RT_MAX_BLAS * sizeof(uint64_t), ssbo,
            dev_loc | host_vis, host_vis, 1u, &r->buf_rt_blas_table) != 0) {
        malphas_vk_rt_destroy_blas(r);
        return -6;
    }
    uint64_t* dst = (uint64_t*)r->buf_rt_blas_table.mapped;
    for (uint32_t i = 0u; i < MALPHAS_RT_MAX_BLAS; ++i) {
        dst[i] = (i < n) ? r->rt_blas_bda[i] : r->rt_blas_bda[0];
    }

    fprintf(stderr, "VK_RT BLAS | built %u hardware BLASes (%.2f KiB TLSF VRAM) + TLAS cap=%u\n",
            n, (double)total_blas_bytes / 1024.0, r->rt_tlas_capacity);
    return 0;
}

/* Records the builds of new posed meshes. The caller owns what was created, and the scratch until the queue is idle. */
int32_t malphas_vk_rt_build_posed(MalphasVkRenderer* r, VkCommandBuffer cb, PosedBlas* blas, uint32_t count, BdaBuffer* scratch) {
    VkAccelerationStructureGeometryKHR              geos[MALPHAS_SKIN_MAX_INSTANCES];
    VkAccelerationStructureBuildGeometryInfoKHR     builds[MALPHAS_SKIN_MAX_INSTANCES];
    VkAccelerationStructureBuildRangeInfoKHR        ranges[MALPHAS_SKIN_MAX_INSTANCES];
    const VkAccelerationStructureBuildRangeInfoKHR* p_ranges[MALPHAS_SKIN_MAX_INSTANCES];
    const VkFlags dev_loc = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    uint64_t bytes = 0ULL;
    for (uint32_t i = 0u; i < count; ++i) {
        PosedBlas* b = &blas[i];
        ranges[i]   = (VkAccelerationStructureBuildRangeInfoKHR){ b->asset.index_count / 3u, 0u, 0u, 0u };
        p_ranges[i] = &ranges[i];
        blas_describe(r, &b->asset, b->vertex_count, b->source_mesh, &geos[i], &builds[i]);
        if (blas_create(r, &builds[i], ranges[i].primitiveCount, &b->as, &b->bda, &b->buf, &bytes) != 0) return -2;
    }
    if (malphas_vk_create_bda_buffer_ex(r, bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, dev_loc, dev_loc, 0u, scratch) != 0) return -2;
    for (uint32_t i = 0u; i < count; ++i) builds[i].scratchData.deviceAddress += scratch->bda;
    r->cmd_build_as(cb, count, builds, p_ranges);
    return 0;
}

/* Puts `blas` in the row of a posed mesh and hands back what was there. No frame may be in flight. */
void malphas_vk_rt_swap_posed(MalphasVkRenderer* r, uint32_t mesh, PosedBlas* blas) {
    const PosedBlas next = *blas;
    blas->as  = r->rt_blas[mesh];
    blas->bda = r->rt_blas_bda[mesh];
    blas->buf = r->buf_rt_blas[mesh];
    r->rt_blas[mesh]     = next.as;
    r->rt_blas_bda[mesh] = next.bda;
    r->buf_rt_blas[mesh] = next.buf;
    ((uint64_t*)r->buf_rt_blas_table.mapped)[mesh] = next.bda ? next.bda : r->rt_blas_bda[0];
    r->rt_tlas_built = 0u;
}

void malphas_vk_rt_destroy_posed(MalphasVkRenderer* r, PosedBlas* blas) {
    if (blas->as) r->destroy_as(r->device, blas->as, NULL);
    malphas_vk_destroy_bda_buffer(r, &blas->buf);
}

#define BLAS_REFIT_BATCH 16u

typedef struct BlasRefits {
    VkAccelerationStructureGeometryKHR          geos[BLAS_REFIT_BATCH];
    VkAccelerationStructureBuildGeometryInfoKHR builds[BLAS_REFIT_BATCH];
    VkAccelerationStructureBuildRangeInfoKHR    ranges[BLAS_REFIT_BATCH];
    uint32_t                                    count;
    uint64_t                                    scratch;
} BlasRefits;

static void blas_refits_flush(MalphasVkRenderer* r, VkCommandBuffer cb, BlasRefits* b) {
    if (b->count == 0u) return;
    const VkAccelerationStructureBuildRangeInfoKHR* p_ranges[BLAS_REFIT_BATCH];
    for (uint32_t i = 0u; i < b->count; ++i) p_ranges[i] = &b->ranges[i];
    r->cmd_build_as(cb, b->count, b->builds, p_ranges);
    r->rt_blas_refitted = 1u;
    b->count   = 0u;
    b->scratch = 0ULL;

    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR,
        VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
        VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
        VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR | VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

/* The refits of a batch run side by side in slices of the TLAS scratch buffer. */
void malphas_vk_rt_refit_blases(MalphasVkRenderer* r, VkCommandBuffer cb, const uint32_t* meshes, uint32_t count) {
    if (!r || !cb || !r->rt_enabled || !r->cmd_build_as || !r->get_as_sizes ||
        !r->rt_blas || !r->buf_mesh_assets.mapped || !r->buf_rt_tlas_scratch.bda) {
        return;
    }
    const GpuMeshAsset* assets = (const GpuMeshAsset*)r->buf_mesh_assets.mapped;
    BlasRefits b;
    b.count   = 0u;
    b.scratch = 0ULL;
    for (uint32_t i = 0u; i < count; ++i) {
        const uint32_t mesh = meshes[i];
        if (!r->rt_blas[mesh]) continue;
        const GpuMeshAsset asset = assets[mesh]; /* uncached in device-local memory */
        const uint32_t tri_cnt = asset.index_count / 3u;
        const uint32_t v_cnt   = (r->mesh_vcounts && r->mesh_vcounts[mesh] > 0u) ? r->mesh_vcounts[mesh] : 1u;
        if (tri_cnt == 0u || asset.vertex_pos_bda == 0ULL || asset.index_bda == 0ULL) continue;
        if (b.count == BLAS_REFIT_BATCH) blas_refits_flush(r, cb, &b);

        VkAccelerationStructureGeometryKHR* geo = &b.geos[b.count];
        VkAccelerationStructureBuildGeometryInfoKHR bgi;
        blas_describe(r, &asset, v_cnt, mesh, geo, &bgi);
        bgi.mode                     = VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR;
        bgi.srcAccelerationStructure = r->rt_blas[mesh];
        bgi.dstAccelerationStructure = r->rt_blas[mesh];

        VkAccelerationStructureBuildSizesInfoKHR sz;
        memset(&sz, 0, sizeof(sz));
        sz.sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR;
        r->get_as_sizes(r->device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &bgi, &tri_cnt, &sz);
        if (sz.updateScratchSize > r->buf_rt_tlas_scratch.size) continue;
        if (b.scratch + sz.updateScratchSize > r->buf_rt_tlas_scratch.size) {
            const VkAccelerationStructureGeometryKHR kept = *geo;
            blas_refits_flush(r, cb, &b);
            b.geos[0]       = kept;
            bgi.pGeometries = &b.geos[0];
        }
        bgi.scratchData.deviceAddress = r->buf_rt_tlas_scratch.bda + b.scratch;
        b.scratch = align_up_u64(b.scratch + sz.updateScratchSize, 256ULL);

        const VkAccelerationStructureBuildRangeInfoKHR range = { tri_cnt, 0u, 0u, 0u };
        b.builds[b.count]   = bgi;
        b.ranges[b.count++] = range;
    }
    blas_refits_flush(r, cb, &b);
}

int32_t malphas_vk_rt_ensure_tlas(MalphasVkRenderer* r, uint32_t max_instances) {
    if (!r || !r->device || !r->rt_enabled || !r->create_as) return 0;
    if (max_instances < 64u) max_instances = 64u;
    if (max_instances > MALPHAS_RT_MAX_TLAS_INSTANCES) max_instances = MALPHAS_RT_MAX_TLAS_INSTANCES;
    if (r->rt_tlas && r->rt_tlas_capacity >= max_instances) return 0;

    if (r->device_wait_idle) r->device_wait_idle(r->device);
    if (r->rt_tlas) { r->destroy_as(r->device, r->rt_tlas, NULL); r->rt_tlas = 0; }
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_scratch);
    malphas_vk_destroy_bda_buffer(r, &r->buf_rt_tlas_instances);
    r->rt_tlas_capacity = 0u;
    r->rt_tlas_instances = 0u;
    r->rt_tlas_built = 0u;
    r->rt_tlas_updates = 0u;

    const VkFlags dev_loc  = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags ssbo     = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags inst_use = ssbo | VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR;
    const VkFlags as_store = VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_STORAGE_BIT_KHR;

    if (malphas_vk_create_bda_buffer_ex(
            r, (VkDeviceSize)max_instances * 64ULL, inst_use, dev_loc, dev_loc, 0u, &r->buf_rt_tlas_instances) != 0) {
        return -1;
    }

    VkAccelerationStructureGeometryKHR geo;
    memset(&geo, 0, sizeof(geo));
    geo.sType                           = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR;
    geo.geometryType                    = VK_GEOMETRY_TYPE_INSTANCES_KHR;
    geo.flags                           = VK_GEOMETRY_OPAQUE_BIT_KHR;
    geo.geometry.instances.sType        = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR;
    geo.geometry.instances.data.deviceAddress = r->buf_rt_tlas_instances.bda;

    VkAccelerationStructureBuildGeometryInfoKHR bgi;
    memset(&bgi, 0, sizeof(bgi));
    bgi.sType         = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR;
    bgi.type          = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
    bgi.flags         = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                        VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR;
    bgi.mode          = VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    bgi.geometryCount = 1u;
    bgi.pGeometries   = &geo;

    VkAccelerationStructureBuildSizesInfoKHR sz;
    memset(&sz, 0, sizeof(sz));
    sz.sType = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_SIZES_INFO_KHR;
    r->get_as_sizes(r->device, VK_ACCELERATION_STRUCTURE_BUILD_TYPE_DEVICE_KHR, &bgi, &max_instances, &sz);

    const uint64_t tlas_bytes    = align_up_u64(sz.accelerationStructureSize, 256ULL);
    const uint64_t scratch_bytes = align_up_u64(sz.buildScratchSize > sz.updateScratchSize ? sz.buildScratchSize : sz.updateScratchSize, 256ULL);
    if (malphas_vk_create_bda_buffer_ex(r, tlas_bytes, as_store, dev_loc, dev_loc, 0u, &r->buf_rt_tlas) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, scratch_bytes > 256ULL ? scratch_bytes : 256ULL, ssbo, dev_loc, dev_loc, 0u, &r->buf_rt_tlas_scratch) != 0) {
        return -2;
    }

    VkAccelerationStructureCreateInfoKHR asci;
    memset(&asci, 0, sizeof(asci));
    asci.sType  = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_CREATE_INFO_KHR;
    asci.buffer = r->buf_rt_tlas.buf;
    asci.offset = 0ULL;
    asci.size   = tlas_bytes;
    asci.type   = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
    if (r->create_as(r->device, &asci, NULL, &r->rt_tlas) != VK_SUCCESS) {
        return -3;
    }
    r->rt_tlas_capacity = max_instances;

    /* Bind TLAS into global descriptor set binding 5 (g_tlas) */
    VkWriteDescriptorSetAccelerationStructureKHR wdas;
    memset(&wdas, 0, sizeof(wdas));
    wdas.sType                      = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR;
    wdas.accelerationStructureCount = 1u;
    wdas.pAccelerationStructures    = &r->rt_tlas;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.pNext           = &wdas;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 5u;
    wds.dstArrayElement = 0u;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_ACCELERATION_STRUCTURE_KHR;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
    return 0;
}

/* An update keeps the tree of the last full build, so trace cost can grow while instances move. The tree
 * is rebuilt this many frames after its first update, even if the scene has come to rest by then. */
#define TLAS_MAX_UPDATES 64u

/* Whether the instance rows and the TLAS still hold the previous frame. A command buffer that was never
 * submitted wrote neither. */
static uint32_t tlas_holds_previous(const MalphasVkRenderer* r, uint32_t fi, uint32_t cnt) {
    return r->rt_tlas_built == cnt && r->rt_tlas_slot != fi && r->frame_submitted[r->rt_tlas_slot];
}

/* Boxes of the instances that moved. The scatter emits two per packet. */
static uint32_t instance_boxes(const MalphasVkRenderer* r, uint32_t fi) {
    return ((const SiriusGlobalsGPU*)r->buf_sirius_globals[fi].mapped)->dirty_aabb_count - r->voxel_boxes[fi];
}

/* Whether over 1/64 of the slots changed that were at rest in the previous frame. They may have spawned or
 * jumped anywhere, and the old tree would trace them slowly. */
static uint32_t tlas_layout_changed(const MalphasVkRenderer* r, uint32_t fi, uint32_t cnt) {
    const uint32_t boxes = instance_boxes(r, fi);
    return boxes > cnt / 32u && boxes - cnt / 32u > instance_boxes(r, fi ^ 1u);
}

void malphas_vk_rt_record_tlas_build(MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t active_instances) {
    if (!r || !r->rt_enabled || !r->rt_tlas || !r->rt_tlas_inst_pipe) return;
    uint32_t cnt = active_instances;
    if (cnt == 0u) cnt = 1u;
    if (cnt > r->rt_tlas_capacity) cnt = r->rt_tlas_capacity;

    /* Only the scatter and the swarm write the tables behind the rows. */
    const uint32_t fi      = cb == r->cmd_buf[1] ? 1u : 0u;
    const uint32_t held    = tlas_holds_previous(r, fi, cnt);
    const uint32_t rows    = !held || (r->swarm_count > 0u && r->swarm_base_slot < cnt) ||
                             instance_boxes(r, fi) > 0u;
    const uint32_t changed = rows || r->rt_blas_refitted;
    const uint32_t age     = (changed || r->rt_tlas_updates > 0u) ? r->rt_tlas_updates + 1u : 0u;
    const uint32_t update  = held && age <= TLAS_MAX_UPDATES && !tlas_layout_changed(r, fi, cnt);
    r->rt_tlas_slot      = fi;
    r->rt_tlas_instances = cnt;
    if (update && !changed) {
        r->rt_tlas_updates = age;
        return;
    }

    if (rows) {
        /* Step 1: Assemble VkAccelerationStructureInstanceKHR[cnt] directly on GPU from scene BDA tables */
        TlasBuildPushConstantsGPU pc;
        pc.bda_inst_xform     = r->buf_inst_xform.bda;
        pc.bda_inst_meta      = r->buf_inst_meta.bda;
        pc.bda_blas_table     = r->buf_rt_blas_table.bda;
        pc.bda_tlas_instances = r->buf_rt_tlas_instances.bda;
        pc.instance_count     = cnt;
        pc.mesh_count         = r->rt_blas_count ? MALPHAS_RT_MAX_BLAS : 0u; /* every row of the table holds a BLAS */
        pc.pad0               = 0u;
        pc.pad1               = 0u;

        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->rt_tlas_inst_pipe);
        r->cmd_push_constants(cb, r->rt_tlas_inst_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(pc), &pc);
        r->cmd_dispatch(cb, (cnt + 63u) / 64u, 1u, 1u);

        VkMemoryBarrier2 mb_inst = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR, VK_ACCESS_2_SHADER_READ_BIT
        };
        VkDependencyInfo dep_inst = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_inst, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep_inst);
    }

    /* Step 2: Hardware GPU TLAS build (fast for <= 4096 instances: ~15-30 us on RTX 3070 Ti) */
    VkAccelerationStructureGeometryKHR geo;
    memset(&geo, 0, sizeof(geo));
    geo.sType                           = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_KHR;
    geo.geometryType                    = VK_GEOMETRY_TYPE_INSTANCES_KHR;
    geo.flags                           = VK_GEOMETRY_OPAQUE_BIT_KHR;
    geo.geometry.instances.sType        = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_GEOMETRY_INSTANCES_DATA_KHR;
    geo.geometry.instances.data.deviceAddress = r->buf_rt_tlas_instances.bda;

    VkAccelerationStructureBuildGeometryInfoKHR bgi;
    memset(&bgi, 0, sizeof(bgi));
    bgi.sType                    = VK_STRUCTURE_TYPE_ACCELERATION_STRUCTURE_BUILD_GEOMETRY_INFO_KHR;
    bgi.type                     = VK_ACCELERATION_STRUCTURE_TYPE_TOP_LEVEL_KHR;
    bgi.flags                    = VK_BUILD_ACCELERATION_STRUCTURE_PREFER_FAST_TRACE_BIT_KHR |
                                   VK_BUILD_ACCELERATION_STRUCTURE_ALLOW_UPDATE_BIT_KHR;
    bgi.mode                     = update ? VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR
                                          : VK_BUILD_ACCELERATION_STRUCTURE_MODE_BUILD_KHR;
    bgi.srcAccelerationStructure = update ? r->rt_tlas : 0;
    bgi.dstAccelerationStructure = r->rt_tlas;
    bgi.geometryCount            = 1u;
    bgi.pGeometries              = &geo;
    bgi.scratchData.deviceAddress = r->buf_rt_tlas_scratch.bda;

    VkAccelerationStructureBuildRangeInfoKHR rng = { cnt, 0u, 0u, 0u };
    const VkAccelerationStructureBuildRangeInfoKHR* p_rng = &rng;
    r->cmd_build_as(cb, 1u, &bgi, &p_rng);

    VkMemoryBarrier2 mb_rd = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR, VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
        VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR
    };
    VkDependencyInfo dep_rd = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_rd, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_rd);
    r->rt_tlas_built    = cnt;
    r->rt_tlas_updates  = update ? age : 0u;
    r->rt_blas_refitted = 0u;
}

#else

int32_t malphas_vk_rt_load_dispatch(struct MalphasVkRenderer* r, PFN_vkVoidFunction (VK_CALL *gdpa)(VkDevice, const char*)) { (void)r; (void)gdpa; return 0; }
int32_t malphas_vk_rt_create_pipeline(struct MalphasVkRenderer* r, const char* shader_dir) { (void)r; (void)shader_dir; return 0; }
void    malphas_vk_rt_destroy_pipeline(struct MalphasVkRenderer* r) { (void)r; }
int32_t malphas_vk_rt_rebuild_blas(struct MalphasVkRenderer* r) { (void)r; return 0; }
int32_t malphas_vk_rt_ensure_tlas(struct MalphasVkRenderer* r, uint32_t max_instances) { (void)r; (void)max_instances; return 0; }
void    malphas_vk_rt_record_tlas_build(struct MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t active_instances) { (void)r; (void)cb; (void)active_instances; }
void    malphas_vk_rt_destroy_blas(struct MalphasVkRenderer* r) { (void)r; }
void    malphas_vk_rt_destroy(struct MalphasVkRenderer* r) { (void)r; }

#endif /* !MALPHAS_RG_STANDALONE */
