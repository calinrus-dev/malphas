#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <string.h>

#define HIZ_MIPS_PER_DISPATCH 6u /* shaders/hiz_build.slang */
MALPHAS_STATIC_ASSERT(MALPHAS_BINDLESS_MAX_STORAGE_IMAGES <= 64u, "Hi-Z push constants pack storage slots in 6 bits");

static uint32_t hiz_mip_extent(uint32_t extent, uint32_t mip) {
    return (extent >> mip) > 0u ? extent >> mip : 1u;
}

static uint32_t prev_pow2_u32(uint32_t v) {
    if (v <= 1u) return 1u;
    uint32_t p = 1u;
    while ((p << 1u) <= v) p <<= 1u;
    return p;
}

void malphas_vk_hiz_destroy(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->hiz_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, r->hiz_tex_slot);
        r->hiz_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    for (uint32_t m = 0u; m < MALPHAS_HIZ_MAX_MIPS; ++m) {
        if (r->hiz_mip_slots[m] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, r->hiz_mip_slots[m]);
            r->hiz_mip_slots[m] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (r->hiz_mip_views[m]) {
            r->destroy_image_view(r->device, r->hiz_mip_views[m], NULL);
            r->hiz_mip_views[m] = 0;
        }
    }
    if (r->hiz_view_full) { r->destroy_image_view(r->device, r->hiz_view_full, NULL); r->hiz_view_full = 0; }
    if (r->hiz_image)     { r->destroy_image(r->device, r->hiz_image, NULL); r->hiz_image = 0; }
    malphas_vram_free(&r->vram, &r->hiz_alloc);
    r->hiz_w     = 0u;
    r->hiz_h     = 0u;
    r->hiz_mips  = 0u;
    r->hiz_valid = 0u;
}

int32_t malphas_vk_hiz_create(MalphasVkRenderer* r, uint32_t width, uint32_t height) {
    if (!r || width == 0u || height == 0u) return -1;
    malphas_vk_hiz_destroy(r);

    uint32_t hw = prev_pow2_u32(width > 1u ? width : 1u);
    uint32_t hh = prev_pow2_u32(height > 1u ? height : 1u);
    if (hw > 2048u) hw = 2048u;
    if (hh > 2048u) hh = 2048u;

    uint32_t mips = 1u;
    uint32_t max_d = hw > hh ? hw : hh;
    while ((max_d >> mips) > 0u && mips < MALPHAS_HIZ_MAX_MIPS) ++mips;

    if (malphas_vk_create_image_2d_mips(
            r, hw, hh, mips, VK_FORMAT_R32_SFLOAT,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->hiz_image, &r->hiz_alloc, &r->hiz_view_full) != 0) {
        return -2;
    }

    for (uint32_t m = 0u; m < mips; ++m) {
        VkImageViewCreateInfo vci;
        memset(&vci, 0, sizeof(vci));
        vci.sType                         = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vci.image                         = r->hiz_image;
        vci.viewType                      = VK_IMAGE_VIEW_TYPE_2D;
        vci.format                        = VK_FORMAT_R32_SFLOAT;
        vci.subresourceRange.aspectMask   = VK_IMAGE_ASPECT_COLOR_BIT;
        vci.subresourceRange.baseMipLevel = m;
        vci.subresourceRange.levelCount   = 1u;
        vci.subresourceRange.layerCount   = 1u;
        if (r->create_image_view(r->device, &vci, NULL, &r->hiz_mip_views[m]) != VK_SUCCESS) {
            malphas_vk_hiz_destroy(r);
            return -3;
        }
        r->hiz_mip_slots[m] = malphas_vk_bindless_register_storage_image(r, r->hiz_mip_views[m]);
        if (r->hiz_mip_slots[m] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_hiz_destroy(r);
            return -4;
        }
    }

    r->hiz_tex_slot = malphas_vk_bindless_register_texture(r, r->hiz_view_full, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (r->hiz_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_hiz_destroy(r);
        return -5;
    }
    r->hiz_w     = hw;
    r->hiz_h     = hh;
    r->hiz_mips  = mips;
    r->hiz_valid = 0u;
    return 0;
}

void malphas_vk_hiz_record_build(MalphasVkRenderer* r, VkCommandBuffer cb) {
    if (!r || !r->hiz_image || !r->hiz_build_pipe || r->hiz_mips == 0u ||
        r->depth_bindless_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        return;
    }
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->hiz_build_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->hiz_build_layout, 0u, 1u, &r->desc_set, 0u, NULL);

    /* Each dispatch reduces its source into HIZ_MIPS_PER_DISPATCH mips, 32x32 texels of the first one per group. */
    for (uint32_t m = 0u; m < r->hiz_mips; m += HIZ_MIPS_PER_DISPATCH) {
        HizBuildPushGPU pc;
        memset(&pc, 0, sizeof(pc));
        pc.is_depth_src = m == 0u;
        pc.src_slot     = m == 0u ? r->depth_bindless_slot : r->hiz_mip_slots[m - 1u];
        pc.src_w        = m == 0u ? r->width : hiz_mip_extent(r->hiz_w, m - 1u);
        pc.src_h        = m == 0u ? r->height : hiz_mip_extent(r->hiz_h, m - 1u);
        pc.dst_slot     = r->hiz_mip_slots[m];
        pc.dst_w        = hiz_mip_extent(r->hiz_w, m);
        pc.dst_h        = hiz_mip_extent(r->hiz_h, m);
        for (uint32_t k = 1u; k < HIZ_MIPS_PER_DISPATCH && m + k < r->hiz_mips; ++k) {
            pc.pad0 |= r->hiz_mip_slots[m + k] << (6u * (k - 1u)); /* tail_slots in the shader */
        }
        if (m > 0u) {
            VkMemoryBarrier2 mb = {
                VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
            };
            VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
            r->cmd_barrier2(cb, &dep);
        }
        r->cmd_push_constants(cb, r->hiz_build_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(pc), &pc);
        r->cmd_dispatch(cb, (pc.dst_w + 31u) / 32u, (pc.dst_h + 31u) / 32u, 1u);
    }
}

void malphas_vk_hiz_record_cull(
    MalphasVkRenderer* r,
    VkCommandBuffer    cb,
    uint32_t           fi,
    uint32_t           draw_instances,
    uint32_t           phase,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || draw_instances == 0u) return;
    VkPipeline pipe = (phase == 0u) ? r->cull_hiz_p1_pipe : r->cull_hiz_p2_pipe;
    if (!pipe) return;

    CullHizPushGPU pc;
    memset(&pc, 0, sizeof(pc));
    pc.bda_camera        = r->buf_camera[fi].bda;
    pc.bda_instances     = r->buf_inst_xform.bda;
    pc.bda_inst_meta     = r->buf_inst_meta.bda;
    pc.bda_mesh_assets   = r->buf_mesh_assets.bda;
    pc.bda_indirect_cmds = (phase == 0u) ? r->buf_indirect_p1.bda : r->buf_indirect_p2.bda;
    pc.bda_draw_counts   = r->buf_draw_counts[fi].bda;
    pc.bda_vis_flags     = r->buf_vis_flags.bda;
    pc.instance_count    = draw_instances;
    pc.max_draws         = malphas_vk_effective_max_draws(r, r->instance_capacity);
    pc.hiz_tex_slot      = r->hiz_tex_slot;
    pc.hiz_width         = r->hiz_w;
    pc.hiz_height        = r->hiz_h;
    pc.hiz_mip_count     = r->hiz_mips;
    pc.hiz_valid         = (phase == 0u) ? r->hiz_valid : 1u;
    pc.phase             = phase | (malphas_vk_skin_active_count(r) > 0u ? 2u : 0u); /* CULL_DEFORMED_MESHES */
    pc.vp_x              = vp_x;
    pc.vp_y              = vp_y;
    pc.vp_w              = vp_w;
    pc.vp_h              = vp_h;
    pc.fb_width          = r->width;
    pc.fb_height         = r->height;

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->cull_hiz_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->cull_hiz_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(pc), &pc);
    r->cmd_dispatch(cb, (draw_instances + 63u) / 64u, 1u, 1u);
}
