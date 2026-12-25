#ifndef MALPHAS_VK_MESH_UPLOAD_H
#define MALPHAS_VK_MESH_UPLOAD_H

/* Internal mesh pool upload included only by pal/vk_mesh.c. */

static int32_t upload_mesh_pool(
    MalphasVkRenderer*     r,
    const TempMesh*        meshes,
    uint32_t               mesh_count,
    const GpuMaterial32*   mats,
    uint32_t               mat_count,
    const MalphasMpakView* mpak
) {
    if (!r || !meshes || mesh_count == 0u || mesh_count > MAX_MESH_ASSETS || !r->mesh_vcounts) return -1;

    uint32_t* v_offsets = (uint32_t*)calloc(mesh_count, sizeof(uint32_t));
    uint32_t* i_offsets = (uint32_t*)calloc(mesh_count, sizeof(uint32_t));
    if (!v_offsets || !i_offsets) { free(v_offsets); free(i_offsets); return -2; }
    uint64_t total_verts = 0u;
    uint64_t total_indices = 0u;
    for (uint32_t i = 0u; i < mesh_count; ++i) {
        v_offsets[i] = (uint32_t)total_verts;
        i_offsets[i] = (uint32_t)total_indices;
        /* Align per-mesh vertex & index starts to 16 elements (192B pos, 512B attr, 64B idx) */
        total_verts   += ((uint64_t)meshes[i].vcount + 15u) & ~15ULL;
        total_indices += ((uint64_t)meshes[i].icount + 15u) & ~15ULL;
    }
    /* Aliased .mpak entries can pass every per-mesh limit and still exceed the 32-bit offsets. */
    if (total_verts > UINT32_MAX || total_indices > UINT32_MAX) {
        free(v_offsets);
        free(i_offsets);
        return -5;
    }

    const VkFlags ssbo       = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags rt_in      = r->rt_enabled ? VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR : 0u;
    const VkFlags v_usage    = ssbo | rt_in;
    const VkFlags idx_usage  = ssbo | VK_BUFFER_USAGE_INDEX_BUFFER_BIT | rt_in;
    const VkFlags dev_local  = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags host_vis   = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags host_rebar = dev_local | host_vis;

    BdaBuffer n_verts, n_attrs, n_indices, n_bounds, n_mats;
    memset(&n_verts, 0, sizeof(n_verts));
    memset(&n_attrs, 0, sizeof(n_attrs));
    memset(&n_indices, 0, sizeof(n_indices));
    memset(&n_bounds, 0, sizeof(n_bounds));
    memset(&n_mats, 0, sizeof(n_mats));

    const VkDeviceSize v_bytes = (VkDeviceSize)total_verts * 12ULL;
    const VkDeviceSize a_bytes = (VkDeviceSize)total_verts * sizeof(GpuVertexAttr32);
    const VkDeviceSize i_bytes = (VkDeviceSize)total_indices * sizeof(uint32_t);
    const VkDeviceSize b_bytes = (VkDeviceSize)MAX_MESH_ASSETS * sizeof(GpuMeshBounds32);
    const VkDeviceSize m_bytes = (VkDeviceSize)MALPHAS_MAX_GPU_MATERIALS * (sizeof(GpuMaterial32) + sizeof(GpuMaterialTexInfo16) + sizeof(uint32_t));

    if (malphas_vk_create_bda_buffer_ex(r, v_bytes, v_usage, host_rebar, host_vis, 1u, &n_verts) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, a_bytes, ssbo, host_rebar, host_vis, 1u, &n_attrs) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, i_bytes, idx_usage, host_rebar, host_vis, 1u, &n_indices) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, b_bytes, ssbo, host_rebar, host_vis, 1u, &n_bounds) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, m_bytes, ssbo, host_rebar, host_vis, 1u, &n_mats) != 0) {
        malphas_vk_destroy_bda_buffer(r, &n_verts);
        malphas_vk_destroy_bda_buffer(r, &n_attrs);
        malphas_vk_destroy_bda_buffer(r, &n_indices);
        malphas_vk_destroy_bda_buffer(r, &n_bounds);
        malphas_vk_destroy_bda_buffer(r, &n_mats);
        free(v_offsets);
        free(i_offsets);
        return -2;
    }

    memset(n_verts.mapped, 0, (size_t)v_bytes);
    memset(n_attrs.mapped, 0, (size_t)a_bytes);
    memset(n_indices.mapped, 0, (size_t)i_bytes);
    memset(n_bounds.mapped, 0, (size_t)b_bytes);

    GpuMeshBounds32* dst_bounds = (GpuMeshBounds32*)n_bounds.mapped;
    for (uint32_t i = 0u; i < mesh_count; ++i) {
        memcpy((uint8_t*)n_verts.mapped + (size_t)v_offsets[i] * 12u,
               meshes[i].pos, (size_t)meshes[i].vcount * 12u);
        memcpy((uint8_t*)n_attrs.mapped + (size_t)v_offsets[i] * sizeof(GpuVertexAttr32),
               meshes[i].attr, (size_t)meshes[i].vcount * sizeof(GpuVertexAttr32));
        memcpy((uint8_t*)n_indices.mapped + (size_t)i_offsets[i] * sizeof(uint32_t),
               meshes[i].idx, (size_t)meshes[i].icount * sizeof(uint32_t));
        dst_bounds[i] = meshes[i].bounds;
    }

    GpuMaterial32* dst_mats = (GpuMaterial32*)n_mats.mapped;
    const uint32_t def_n = malphas_default_pbr_materials(dst_mats, MALPHAS_MAX_GPU_MATERIALS);
    uint32_t final_mats = def_n;
    if (mats && mat_count > 0u) {
        const uint32_t copy_n = mat_count < MALPHAS_MAX_GPU_MATERIALS ? mat_count : MALPHAS_MAX_GPU_MATERIALS;
        memcpy(dst_mats, mats, (size_t)copy_n * sizeof(GpuMaterial32));
        final_mats = copy_n > def_n ? copy_n : def_n;
    }
    for (uint32_t i = final_mats; i < MALPHAS_MAX_GPU_MATERIALS; ++i) {
        dst_mats[i] = dst_mats[i % (final_mats > 0u ? final_mats : 1u)];
    }

    if (malphas_vk_tex_check_mpak(mpak, final_mats) != 0) {
        malphas_vk_destroy_bda_buffer(r, &n_verts);
        malphas_vk_destroy_bda_buffer(r, &n_attrs);
        malphas_vk_destroy_bda_buffer(r, &n_indices);
        malphas_vk_destroy_bda_buffer(r, &n_bounds);
        malphas_vk_destroy_bda_buffer(r, &n_mats);
        free(v_offsets);
        free(i_offsets);
        return -5;
    }

    if (r->device && r->device_wait_idle && r->buf_verts.buf) {
        r->device_wait_idle(r->device);
    }
    malphas_vk_mesh_pool_destroy(r);

    GpuMaterialTexInfo16* dst_tex = (GpuMaterialTexInfo16*)((uint8_t*)n_mats.mapped + (size_t)MALPHAS_MAX_GPU_MATERIALS * sizeof(GpuMaterial32));
    uint32_t* emission = (uint32_t*)(dst_tex + MALPHAS_MAX_GPU_MATERIALS);
    if (malphas_vk_tex_load_from_mpak(r, mpak, final_mats, dst_tex, emission) < 0) {
        malphas_vk_tex_destroy_all(r);
        malphas_vk_destroy_bda_buffer(r, &n_verts);
        malphas_vk_destroy_bda_buffer(r, &n_attrs);
        malphas_vk_destroy_bda_buffer(r, &n_indices);
        malphas_vk_destroy_bda_buffer(r, &n_bounds);
        malphas_vk_destroy_bda_buffer(r, &n_mats);
        free(v_offsets);
        free(i_offsets);
        return -5;
    }

    r->buf_verts       = n_verts;
    r->buf_attrs       = n_attrs;
    r->buf_indices     = n_indices;
    r->buf_mesh_bounds = n_bounds;
    r->buf_materials   = n_mats;
    r->mesh_count      = mesh_count;
    r->material_count  = final_mats;

    GpuMeshAsset* assets = (GpuMeshAsset*)r->buf_mesh_assets.mapped;
    for (uint32_t i = 0u; i < MAX_MESH_ASSETS; ++i) {
        const uint32_t src = (i < mesh_count) ? i : 0u;
        assets[i].vertex_pos_bda     = r->buf_verts.bda + (VkDeviceAddress)v_offsets[src] * 12ULL;
        assets[i].vertex_attr_bda    = r->buf_attrs.bda + (VkDeviceAddress)v_offsets[src] * (VkDeviceAddress)sizeof(GpuVertexAttr32);
        assets[i].index_bda          = r->buf_indices.bda + (VkDeviceAddress)i_offsets[src] * 4ULL;
        assets[i].volume_bda         = 0ULL;
        assets[i].meshlet_bounds_bda = r->buf_mesh_bounds.bda + (VkDeviceAddress)src * (VkDeviceAddress)sizeof(GpuMeshBounds32);
        assets[i].index_count        = meshes[src].icount;
        assets[i].meshlet_count      = meshes[src].meshlet_count;
        r->mesh_vcounts[i]           = meshes[src].vcount;
        if (r->mesh_bounds) r->mesh_bounds[i] = meshes[src].bounds;
        if (r->mesh_alpha_mask) {
            const uint32_t mi = meshes[src].mat_index;
            const uint32_t midx = (mi > 0u && final_mats > 0u) ? ((mi - 1u) % final_mats) : 0u;
            uint8_t mf = 0u;
            if ((dst_tex[midx].flags & MALPHAS_MAT_FLAG_ALPHA_MASK) != 0u)  mf |= 1u;
            if ((dst_tex[midx].flags & MALPHAS_MAT_FORWARD) != 0u) mf |= 2u;
            r->mesh_alpha_mask[i] = mf;
        }
    }
    free(v_offsets);
    free(i_offsets);
    if (r->rt_enabled && malphas_vk_rt_rebuild_blas(r) != 0)
        fprintf(stderr, "error: BLAS build failed; ray queries see no mesh geometry\n");
    return 0;
}

#endif /* MALPHAS_VK_MESH_UPLOAD_H */
