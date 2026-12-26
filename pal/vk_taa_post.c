#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_taa_post.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <stdlib.h>
#include <string.h>

struct MalphasVkTaaPost {
    VkPipelineLayout gfx_layout;
    VkPipelineLayout comp_layout;
    VkPipeline       taa_pipe;
    VkPipeline       bloom_down_pipe;
    VkPipeline       bloom_up_pipe;
    VkPipeline       exp_hist_pipe;
    VkPipeline       exp_adapt_pipe;
    VkPipeline       vol_pipe;

    int32_t          hdr_format;
    VkImage          taa_img[2];
    MalphasVramAlloc taa_alloc[2];
    VkImageView      taa_view[2];
    uint32_t         taa_tex_slot[2];
    uint32_t         taa_layout[2];
    uint32_t         taa_init;

    VkImage          bloom_img[MALPHAS_BLOOM_MIPS];
    MalphasVramAlloc bloom_alloc[MALPHAS_BLOOM_MIPS];
    VkImageView      bloom_view[MALPHAS_BLOOM_MIPS];
    uint32_t         bloom_tex_slot[MALPHAS_BLOOM_MIPS];
    uint32_t         bloom_layout[MALPHAS_BLOOM_MIPS];
    uint32_t         bloom_w[MALPHAS_BLOOM_MIPS];
    uint32_t         bloom_h[MALPHAS_BLOOM_MIPS];

    VkImage          vol_img[2];
    MalphasVramAlloc vol_alloc[2];
    VkImageView      vol_view[2];
    uint32_t         vol_storage_slot[2];
    uint32_t         vol_tex_slot[2];
    uint32_t         vol_layout[2];
    uint32_t         vol_w;
    uint32_t         vol_h;
    uint32_t         vol_init;
    double           vol_seconds; /* moves the fog */

    BdaBuffer        buf_auto_exposure;
    uint32_t         exp_cleared;
};

static struct MalphasVkTaaPost* taa_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->taa_post) {
        r->taa_post = (struct MalphasVkTaaPost*)calloc(1u, sizeof(struct MalphasVkTaaPost));
        if (r->taa_post) {
            r->taa_post->hdr_format = VK_FORMAT_B10G11R11_UFLOAT_PACK32;
            for (uint32_t i = 0u; i < 2u; ++i) {
                r->taa_post->taa_tex_slot[i]     = MALPHAS_BINDLESS_INVALID_SLOT;
                r->taa_post->vol_storage_slot[i] = MALPHAS_BINDLESS_INVALID_SLOT;
                r->taa_post->vol_tex_slot[i]     = MALPHAS_BINDLESS_INVALID_SLOT;
            }
            for (uint32_t m = 0u; m < MALPHAS_BLOOM_MIPS; ++m) {
                r->taa_post->bloom_tex_slot[m] = MALPHAS_BINDLESS_INVALID_SLOT;
            }
        }
    }
    return r->taa_post;
}

static void taa_fill_push_base(
    const MalphasVkRenderer*       r,
    const FramePushConstants128GPU* pc,
    const MalphasFrameState*       frame,
    uint32_t                       vp_x,
    uint32_t                       vp_y,
    uint32_t                       vp_w,
    uint32_t                       vp_h,
    TaaPostPush128GPU*             out
) {
    memset(out, 0, sizeof(*out));
    out->bda_camera         = pc->bda_camera;
    out->bda_sirius_globals = pc->bda_sirius_globals;
    out->bda_auto_exposure  = r->taa_post ? r->taa_post->buf_auto_exposure.bda : 0ULL;
    out->bda_sdf_clipmap    = malphas_vk_sirius_sdf_bda(r);
    out->vp_xy_packed       = (vp_x & 0xFFFFu) | ((vp_y & 0xFFFFu) << 16u);
    out->vp_wh_packed       = (vp_w & 0xFFFFu) | ((vp_h & 0xFFFFu) << 16u);
    out->src_tex_slot       = MALPHAS_BINDLESS_INVALID_SLOT;
    out->aux_tex_slot       = MALPHAS_BINDLESS_INVALID_SLOT;
    out->motion_tex_slot    = malphas_vk_post_motion_slot(r);
    out->depth_tex_slot     = r->depth_bindless_slot;
    out->dst_img_slot       = MALPHAS_BINDLESS_INVALID_SLOT;
    out->frame_index        = pc->frame_index;
    out->fb_width           = r->width;
    out->fb_height          = r->height;
    out->flags              = (r->rt_enabled ? 1u : 0u) | (r->outdoor_sky ? 2u : 0u);
    out->sun_dir[0]         = pc->sun_dir[0];
    out->sun_dir[1]         = pc->sun_dir[1];
    out->sun_dir[2]         = pc->sun_dir[2];
    out->dt_seconds         = (frame && frame->dt_seconds > 0.0005f) ? frame->dt_seconds : 0.016f;
}

static void taa_image_barrier(
    MalphasVkRenderer* r,
    VkCommandBuffer    cb,
    VkImage            img,
    VkFlags64          src_stage,
    VkFlags64          src_access,
    VkFlags64          dst_stage,
    VkFlags64          dst_access,
    uint32_t           old_layout,
    uint32_t           new_layout
) {
    VkImageMemoryBarrier2 b;
    malphas_vk_fill_image_barrier2(
        &b, img, VK_IMAGE_ASPECT_COLOR_BIT,
        src_stage, src_access, dst_stage, dst_access,
        old_layout, new_layout
    );
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b };
    r->cmd_barrier2(cb, &dep);
}

void malphas_vk_taa_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->taa_post || !r->device) return;
    struct MalphasVkTaaPost* tp = r->taa_post;

    for (uint32_t k = 0u; k < 2u; ++k) {
        if (tp->taa_tex_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_texture(r, tp->taa_tex_slot[k]);
            tp->taa_tex_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (tp->taa_view[k]) { r->destroy_image_view(r->device, tp->taa_view[k], NULL); tp->taa_view[k] = 0; }
        if (tp->taa_img[k])  { r->destroy_image(r->device, tp->taa_img[k], NULL); tp->taa_img[k] = 0; }
        if (tp->taa_alloc[k].size > 0ULL) {
            malphas_vram_free(&r->vram, &tp->taa_alloc[k]);
            memset(&tp->taa_alloc[k], 0, sizeof(tp->taa_alloc[k]));
        }
        tp->taa_layout[k] = VK_IMAGE_LAYOUT_UNDEFINED;

        if (tp->vol_storage_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, tp->vol_storage_slot[k]);
            tp->vol_storage_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (tp->vol_tex_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_texture(r, tp->vol_tex_slot[k]);
            tp->vol_tex_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (tp->vol_view[k]) { r->destroy_image_view(r->device, tp->vol_view[k], NULL); tp->vol_view[k] = 0; }
        if (tp->vol_img[k])  { r->destroy_image(r->device, tp->vol_img[k], NULL); tp->vol_img[k] = 0; }
        if (tp->vol_alloc[k].size > 0ULL) {
            malphas_vram_free(&r->vram, &tp->vol_alloc[k]);
            memset(&tp->vol_alloc[k], 0, sizeof(tp->vol_alloc[k]));
        }
        tp->vol_layout[k] = VK_IMAGE_LAYOUT_UNDEFINED;
    }

    for (uint32_t m = 0u; m < MALPHAS_BLOOM_MIPS; ++m) {
        if (tp->bloom_tex_slot[m] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_texture(r, tp->bloom_tex_slot[m]);
            tp->bloom_tex_slot[m] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (tp->bloom_view[m]) { r->destroy_image_view(r->device, tp->bloom_view[m], NULL); tp->bloom_view[m] = 0; }
        if (tp->bloom_img[m])  { r->destroy_image(r->device, tp->bloom_img[m], NULL); tp->bloom_img[m] = 0; }
        if (tp->bloom_alloc[m].size > 0ULL) {
            malphas_vram_free(&r->vram, &tp->bloom_alloc[m]);
            memset(&tp->bloom_alloc[m], 0, sizeof(tp->bloom_alloc[m]));
        }
        tp->bloom_layout[m] = VK_IMAGE_LAYOUT_UNDEFINED;
        tp->bloom_w[m] = 0u;
        tp->bloom_h[m] = 0u;
    }

    tp->vol_w    = 0u;
    tp->vol_h    = 0u;
    tp->taa_init = 0u;
    tp->vol_init = 0u;
}

int32_t malphas_vk_taa_resize(MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || !r->device || fb_w == 0u || fb_h == 0u) return -1;
    struct MalphasVkTaaPost* tp = taa_ensure(r);
    if (!tp) return -2;

    malphas_vk_taa_destroy_screen(r);

    tp->hdr_format = malphas_vk_post_hdr_format(r);
    if (tp->hdr_format != VK_FORMAT_B10G11R11_UFLOAT_PACK32 && tp->hdr_format != VK_FORMAT_R16G16B16A16_SFLOAT) {
        tp->hdr_format = VK_FORMAT_B10G11R11_UFLOAT_PACK32;
    }

    const VkFlags col_usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (malphas_vk_create_image_2d(
                r, fb_w, fb_h, tp->hdr_format, col_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &tp->taa_img[k], &tp->taa_alloc[k], &tp->taa_view[k]) != 0) {
            malphas_vk_taa_destroy_screen(r);
            return -3;
        }
        tp->taa_tex_slot[k] = malphas_vk_bindless_register_texture(
            r, tp->taa_view[k], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        if (tp->taa_tex_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_taa_destroy_screen(r);
            return -4;
        }
        tp->taa_layout[k] = VK_IMAGE_LAYOUT_UNDEFINED;
    }

    uint32_t bw = (fb_w + 1u) >> 1u;
    uint32_t bh = (fb_h + 1u) >> 1u;
    for (uint32_t m = 0u; m < MALPHAS_BLOOM_MIPS; ++m) {
        if (bw < 1u) bw = 1u;
        if (bh < 1u) bh = 1u;
        tp->bloom_w[m] = bw;
        tp->bloom_h[m] = bh;
        if (malphas_vk_create_image_2d(
                r, bw, bh, tp->hdr_format, col_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &tp->bloom_img[m], &tp->bloom_alloc[m], &tp->bloom_view[m]) != 0) {
            malphas_vk_taa_destroy_screen(r);
            return -5;
        }
        tp->bloom_tex_slot[m] = malphas_vk_bindless_register_texture(
            r, tp->bloom_view[m], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        if (tp->bloom_tex_slot[m] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_taa_destroy_screen(r);
            return -6;
        }
        tp->bloom_layout[m] = VK_IMAGE_LAYOUT_UNDEFINED;
        bw = (bw + 1u) >> 1u;
        bh = (bh + 1u) >> 1u;
    }

    const uint32_t vw = (fb_w + 3u) >> 2u;
    const uint32_t vh = (fb_h + 3u) >> 2u;
    const VkFlags vol_usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (malphas_vk_create_image_2d(
                r, vw > 0u ? vw : 1u, vh > 0u ? vh : 1u, VK_FORMAT_R16G16B16A16_SFLOAT,
                vol_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &tp->vol_img[k], &tp->vol_alloc[k], &tp->vol_view[k]) != 0) {
            malphas_vk_taa_destroy_screen(r);
            return -7;
        }
        tp->vol_storage_slot[k] = malphas_vk_bindless_register_storage_image(r, tp->vol_view[k]);
        tp->vol_tex_slot[k] = malphas_vk_bindless_register_texture(
            r, tp->vol_view[k], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        if (tp->vol_storage_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT ||
            tp->vol_tex_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_taa_destroy_screen(r);
            return -8;
        }
        tp->vol_layout[k] = VK_IMAGE_LAYOUT_UNDEFINED;
    }
    tp->vol_w = vw > 0u ? vw : 1u;
    tp->vol_h = vh > 0u ? vh : 1u;

    if (!tp->buf_auto_exposure.buf) {
        const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        if (malphas_vk_create_bda_buffer_ex(
                r, sizeof(AutoExposureStateGPU), ssbo_clr, dev_local, dev_local, 0u,
                &tp->buf_auto_exposure) != 0) {
            malphas_vk_taa_destroy_screen(r);
            return -9;
        }
        tp->exp_cleared = 0u;
    }

    return 0;
}

int32_t malphas_vk_taa_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;
    struct MalphasVkTaaPost* tp = taa_ensure(r);
    if (!tp) return -2;

    VkPushConstantRange pcr_gfx = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u };
    VkPushConstantRange pcr_cmp = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };

    VkPipelineLayoutCreateInfo pl_gfx;
    memset(&pl_gfx, 0, sizeof(pl_gfx));
    pl_gfx.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_gfx.setLayoutCount         = 1u;
    pl_gfx.pSetLayouts            = &r->desc_layout;
    pl_gfx.pushConstantRangeCount = 1u;
    pl_gfx.pPushConstantRanges    = &pcr_gfx;

    VkPipelineLayoutCreateInfo pl_cmp = pl_gfx;
    pl_cmp.pPushConstantRanges = &pcr_cmp;

    if (r->create_pipe_layout(r->device, &pl_gfx, NULL, &tp->gfx_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_cmp, NULL, &tp->comp_layout) != VK_SUCCESS) {
        return -3;
    }

    const int32_t hdr_fmt = malphas_vk_post_hdr_format(r);
    VkShaderModule taa_vs  = malphas_vk_load_spv_module(r, shader_dir, "taa.vert.spv");
    VkShaderModule taa_fs  = malphas_vk_load_spv_module(r, shader_dir, "taa.frag.spv");
    VkShaderModule blm_vs  = malphas_vk_load_spv_module(r, shader_dir, "bloom.vert.spv");
    VkShaderModule blm_dn  = malphas_vk_load_spv_module(r, shader_dir, "bloom_down.frag.spv");
    VkShaderModule blm_up  = malphas_vk_load_spv_module(r, shader_dir, "bloom_up.frag.spv");
    VkShaderModule exp_h   = malphas_vk_load_spv_module(r, shader_dir, "exposure_hist.comp.spv");
    VkShaderModule exp_a   = malphas_vk_load_spv_module(r, shader_dir, "exposure_adapt.comp.spv");
    VkShaderModule vol_cs  = r->rt_enabled
        ? malphas_vk_load_spv_module(r, shader_dir, "volumetrics_rt.comp.spv") : 0;
    if (!vol_cs && r->shader_int8) vol_cs = malphas_vk_load_spv_module(r, shader_dir, "volumetrics.comp.spv");

    int32_t ok = 0;
    if (taa_vs && taa_fs) {
        if (malphas_vk_build_gfx_pipeline(r, taa_vs, taa_fs, tp->gfx_layout, hdr_fmt, 0, 0u, 0u, &tp->taa_pipe) != 0) ok = -4;
    }
    if (ok == 0 && blm_vs && blm_dn && blm_up) {
        if (malphas_vk_build_gfx_pipeline(r, blm_vs, blm_dn, tp->gfx_layout, hdr_fmt, 0, 0u, 0u, &tp->bloom_down_pipe) != 0) ok = -5;
        if (ok == 0 && malphas_vk_build_gfx_pipeline(r, blm_vs, blm_up, tp->gfx_layout, hdr_fmt, 0, 0u, 2u, &tp->bloom_up_pipe) != 0) ok = -6;
    }

    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType       = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.pName = "main";
    cpci.layout      = tp->comp_layout;

    if (ok == 0 && exp_h) {
        cpci.stage.module = exp_h;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &tp->exp_hist_pipe) != VK_SUCCESS) ok = -7;
    }
    if (ok == 0 && exp_a) {
        cpci.stage.module = exp_a;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &tp->exp_adapt_pipe) != VK_SUCCESS) ok = -8;
    }
    if (ok == 0 && vol_cs) {
        cpci.stage.module = vol_cs;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &tp->vol_pipe) != VK_SUCCESS) ok = -9;
    }

    if (taa_vs) r->destroy_shader_module(r->device, taa_vs, NULL);
    if (taa_fs) r->destroy_shader_module(r->device, taa_fs, NULL);
    if (blm_vs) r->destroy_shader_module(r->device, blm_vs, NULL);
    if (blm_dn) r->destroy_shader_module(r->device, blm_dn, NULL);
    if (blm_up) r->destroy_shader_module(r->device, blm_up, NULL);
    if (exp_h)  r->destroy_shader_module(r->device, exp_h, NULL);
    if (exp_a)  r->destroy_shader_module(r->device, exp_a, NULL);
    if (vol_cs) r->destroy_shader_module(r->device, vol_cs, NULL);
    return ok;
}

void malphas_vk_taa_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->taa_post || !r->device) return;
    struct MalphasVkTaaPost* tp = r->taa_post;
    if (tp->taa_pipe)        { r->destroy_pipe(r->device, tp->taa_pipe, NULL); tp->taa_pipe = 0; }
    if (tp->bloom_down_pipe) { r->destroy_pipe(r->device, tp->bloom_down_pipe, NULL); tp->bloom_down_pipe = 0; }
    if (tp->bloom_up_pipe)   { r->destroy_pipe(r->device, tp->bloom_up_pipe, NULL); tp->bloom_up_pipe = 0; }
    if (tp->exp_hist_pipe)   { r->destroy_pipe(r->device, tp->exp_hist_pipe, NULL); tp->exp_hist_pipe = 0; }
    if (tp->exp_adapt_pipe)  { r->destroy_pipe(r->device, tp->exp_adapt_pipe, NULL); tp->exp_adapt_pipe = 0; }
    if (tp->vol_pipe)        { r->destroy_pipe(r->device, tp->vol_pipe, NULL); tp->vol_pipe = 0; }
    if (tp->gfx_layout)      { r->destroy_pipe_layout(r->device, tp->gfx_layout, NULL); tp->gfx_layout = 0; }
    if (tp->comp_layout)     { r->destroy_pipe_layout(r->device, tp->comp_layout, NULL); tp->comp_layout = 0; }
}

void malphas_vk_taa_destroy(MalphasVkRenderer* r) {
    if (!r || !r->taa_post) return;
    malphas_vk_taa_destroy_screen(r);
    malphas_vk_taa_destroy_pipelines(r);
    malphas_vk_destroy_bda_buffer(r, &r->taa_post->buf_auto_exposure);
    free(r->taa_post);
    r->taa_post = NULL;
}

uint32_t malphas_vk_taa_is_ready(const MalphasVkRenderer* r) {
    return (r && r->taa_post && r->taa_post->taa_pipe && r->taa_post->taa_img[0] && r->taa_post->taa_img[1]) ? 1u : 0u;
}

uint32_t malphas_vk_taa_out_slot(const MalphasVkRenderer* r, uint64_t frame_index) {
    if (!malphas_vk_taa_is_ready(r)) return MALPHAS_BINDLESS_INVALID_SLOT;
    return r->taa_post->taa_tex_slot[(uint32_t)(frame_index & 1ULL)];
}

uint32_t malphas_vk_taa_history_slot(const MalphasVkRenderer* r, uint64_t frame_index) {
    if (!malphas_vk_taa_is_ready(r)) return malphas_vk_post_raw_hdr_slot(r);
    const uint32_t prev = (uint32_t)(frame_index & 1ULL) ^ 1u;
    if (r->taa_post->taa_layout[prev] == VK_IMAGE_LAYOUT_UNDEFINED) return MALPHAS_BINDLESS_INVALID_SLOT;
    return r->taa_post->taa_tex_slot[prev];
}

uint32_t malphas_vk_taa_bloom_slot(const MalphasVkRenderer* r) {
    if (!r || !r->taa_post || !r->taa_post->bloom_down_pipe || !r->taa_post->bloom_up_pipe) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }
    return r->taa_post->bloom_tex_slot[0];
}

uint32_t malphas_vk_taa_vol_slot(const MalphasVkRenderer* r, uint64_t frame_index) {
    if (!r || !r->taa_post || !r->taa_post->vol_pipe) return MALPHAS_BINDLESS_INVALID_SLOT;
    return r->taa_post->vol_tex_slot[(uint32_t)(frame_index & 1ULL)];
}

uint64_t malphas_vk_taa_exposure_bda(const MalphasVkRenderer* r) {
    if (!r || !r->taa_post || !r->taa_post->exp_hist_pipe || !r->taa_post->exp_adapt_pipe) return 0ULL;
    return r->taa_post->buf_auto_exposure.bda;
}

void malphas_vk_taa_record_volumetrics(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 vp_x,
    uint32_t                 vp_y,
    uint32_t                 vp_w,
    uint32_t                 vp_h
) {
    if (!r || !r->taa_post || !r->taa_post->vol_pipe || !cb_ptr || !pc_128) return;
    struct MalphasVkTaaPost* tp = r->taa_post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    const uint32_t curr = pc->frame_index & 1u;
    const uint32_t prev = curr ^ 1u;
    const uint32_t old_lay = tp->vol_layout[curr];
    taa_image_barrier(
        r, cb, tp->vol_img[curr],
        (old_lay == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
            ? (VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT)
            : VK_PIPELINE_STAGE_2_NONE,
        VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        old_lay, VK_IMAGE_LAYOUT_GENERAL
    );

    TaaPostPush128GPU tpc;
    taa_fill_push_base(r, pc, frame, vp_x, vp_y, vp_w, vp_h, &tpc);
    tpc.bda_inst_meta   = pc->bda_inst_meta;
    tpc.bda_mesh_assets = pc->bda_mesh_assets;
    tpc.dst_wh_packed = (tp->vol_w & 0xFFFFu) | ((tp->vol_h & 0xFFFFu) << 16u);
    tpc.src_tex_slot  = tp->vol_tex_slot[prev];
    tpc.dst_img_slot  = tp->vol_storage_slot[curr];
    tpc.flags        |= (tp->vol_init ? 4u : 0u);
    tpc.param0        = 0.0062f; /* default outdoor volumetric density */
    tpc.param1        = 0.72f;   /* Henyey-Greenstein g */
    tpc.dt_seconds    = (float)tp->vol_seconds;
    tp->vol_seconds  += (double)frame->dt_seconds;

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, tp->vol_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, tp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, tp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &tpc);
    r->cmd_dispatch(cb, (tp->vol_w + 7u) / 8u, (tp->vol_h + 7u) / 8u, 1u);

    tp->vol_layout[curr] = VK_IMAGE_LAYOUT_GENERAL;
    tp->vol_init = 1u;
}

void malphas_vk_taa_record_taa(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 vp_x,
    uint32_t                 vp_y,
    uint32_t                 vp_w,
    uint32_t                 vp_h
) {
    if (!malphas_vk_taa_is_ready(r) || !cb_ptr || !pc_128) return;
    struct MalphasVkTaaPost* tp = r->taa_post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    const uint32_t curr = pc->frame_index & 1u;
    const uint32_t prev = curr ^ 1u;
    const uint32_t old_lay = tp->taa_layout[curr];

    if (tp->vol_layout[curr] == VK_IMAGE_LAYOUT_GENERAL) {
        taa_image_barrier(
            r, cb, tp->vol_img[curr],
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
            VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        tp->vol_layout[curr] = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    }
    taa_image_barrier(
        r, cb, tp->taa_img[curr],
        (old_lay == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
            ? (VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT)
            : VK_PIPELINE_STAGE_2_NONE,
        VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        old_lay, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
    );

    VkRenderingAttachmentInfo att;
    memset(&att, 0, sizeof(att));
    att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    att.imageView   = tp->taa_view[curr];
    att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    att.loadOp      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea.extent.width  = r->width;
    ri.renderArea.extent.height = r->height;
    ri.layerCount               = 1u;
    ri.colorAttachmentCount     = 1u;
    ri.pColorAttachments        = &att;

    TaaPostPush128GPU tpc;
    taa_fill_push_base(r, pc, frame, vp_x, vp_y, vp_w, vp_h, &tpc);
    tpc.src_tex_slot = malphas_vk_post_raw_hdr_slot(r);
    tpc.aux_tex_slot = tp->taa_tex_slot[prev];
    tpc.flags       |= (tp->taa_init ? 4u : 0u);

    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_3d   = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->taa_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->gfx_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, tp->gfx_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &tpc);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);
    r->cmd_end_rendering(cb);

    taa_image_barrier(
        r, cb, tp->taa_img[curr],
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    tp->taa_layout[curr] = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    tp->taa_init = 1u;
}

void malphas_vk_taa_record_bloom(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 vp_x,
    uint32_t                 vp_y,
    uint32_t                 vp_w,
    uint32_t                 vp_h
) {
    if (!r || !r->taa_post || !r->taa_post->bloom_down_pipe || !r->taa_post->bloom_up_pipe || !cb_ptr || !pc_128) return;
    struct MalphasVkTaaPost* tp = r->taa_post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    TaaPostPush128GPU tpc;
    taa_fill_push_base(r, pc, frame, vp_x, vp_y, vp_w, vp_h, &tpc);
    tpc.param0 = 1.25f; /* physical bloom threshold */
    tpc.param1 = 0.65f; /* soft quadratic knee */

    const uint32_t hdr_slot = malphas_vk_taa_is_ready(r)
        ? tp->taa_tex_slot[pc->frame_index & 1u]
        : malphas_vk_post_raw_hdr_slot(r);

    /* Downsample pyramid: HDR -> mip 0 -> mip 1 -> mip 2 -> mip 3 -> mip 4 */
    for (uint32_t m = 0u; m < MALPHAS_BLOOM_MIPS; ++m) {
        const uint32_t old_lay = tp->bloom_layout[m];
        taa_image_barrier(
            r, cb, tp->bloom_img[m],
            (old_lay == VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
                ? VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
            VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
            VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            old_lay, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
        );

        VkRenderingAttachmentInfo att;
        memset(&att, 0, sizeof(att));
        att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
        att.imageView   = tp->bloom_view[m];
        att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        att.loadOp      = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

        VkRenderingInfo ri;
        memset(&ri, 0, sizeof(ri));
        ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
        ri.renderArea.extent.width  = tp->bloom_w[m];
        ri.renderArea.extent.height = tp->bloom_h[m];
        ri.layerCount               = 1u;
        ri.colorAttachmentCount     = 1u;
        ri.pColorAttachments        = &att;

        const uint32_t sw = (m == 0u) ? r->width : tp->bloom_w[m - 1u];
        const uint32_t sh = (m == 0u) ? r->height : tp->bloom_h[m - 1u];
        tpc.src_tex_slot  = (m == 0u) ? hdr_slot : tp->bloom_tex_slot[m - 1u];
        tpc.src_wh_packed = (sw & 0xFFFFu) | ((sh & 0xFFFFu) << 16u);
        tpc.dst_wh_packed = (tp->bloom_w[m] & 0xFFFFu) | ((tp->bloom_h[m] & 0xFFFFu) << 16u);
        tpc.pass_idx      = m;

        VkViewport vp = { 0.0f, 0.0f, (float)tp->bloom_w[m], (float)tp->bloom_h[m], 0.0f, 1.0f };
        VkRect2D   sc = { { 0, 0 }, { tp->bloom_w[m], tp->bloom_h[m] } };
        r->cmd_begin_rendering(cb, &ri);
        r->cmd_set_viewport(cb, 0u, 1u, &vp);
        r->cmd_set_scissor(cb, 0u, 1u, &sc);
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->bloom_down_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->gfx_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, tp->gfx_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &tpc);
        r->cmd_draw(cb, 3u, 1u, 0u, 0u);
        r->cmd_end_rendering(cb);

        taa_image_barrier(
            r, cb, tp->bloom_img[m],
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        tp->bloom_layout[m] = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    }

    /* Additive tent upsample: mip 4 -> 3 -> 2 -> 1 -> 0 */
    for (int32_t m = (int32_t)MALPHAS_BLOOM_MIPS - 2; m >= 0; --m) {
        const uint32_t um = (uint32_t)m;
        taa_image_barrier(
            r, cb, tp->bloom_img[um],
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
            VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
        );

        VkRenderingAttachmentInfo att;
        memset(&att, 0, sizeof(att));
        att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
        att.imageView   = tp->bloom_view[um];
        att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        att.loadOp      = VK_ATTACHMENT_LOAD_OP_LOAD;
        att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

        VkRenderingInfo ri;
        memset(&ri, 0, sizeof(ri));
        ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
        ri.renderArea.extent.width  = tp->bloom_w[um];
        ri.renderArea.extent.height = tp->bloom_h[um];
        ri.layerCount               = 1u;
        ri.colorAttachmentCount     = 1u;
        ri.pColorAttachments        = &att;

        tpc.src_tex_slot  = tp->bloom_tex_slot[um + 1u];
        tpc.src_wh_packed = (tp->bloom_w[um + 1u] & 0xFFFFu) | ((tp->bloom_h[um + 1u] & 0xFFFFu) << 16u);
        tpc.dst_wh_packed = (tp->bloom_w[um] & 0xFFFFu) | ((tp->bloom_h[um] & 0xFFFFu) << 16u);
        tpc.pass_idx      = um;

        VkViewport vp = { 0.0f, 0.0f, (float)tp->bloom_w[um], (float)tp->bloom_h[um], 0.0f, 1.0f };
        VkRect2D   sc = { { 0, 0 }, { tp->bloom_w[um], tp->bloom_h[um] } };
        r->cmd_begin_rendering(cb, &ri);
        r->cmd_set_viewport(cb, 0u, 1u, &vp);
        r->cmd_set_scissor(cb, 0u, 1u, &sc);
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->bloom_up_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, tp->gfx_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, tp->gfx_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &tpc);
        r->cmd_draw(cb, 3u, 1u, 0u, 0u);
        r->cmd_end_rendering(cb);

        taa_image_barrier(
            r, cb, tp->bloom_img[um],
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        tp->bloom_layout[um] = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    }
}

void malphas_vk_taa_record_exposure(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 vp_x,
    uint32_t                 vp_y,
    uint32_t                 vp_w,
    uint32_t                 vp_h
) {
    if (!r || !r->taa_post || !r->taa_post->exp_hist_pipe || !r->taa_post->exp_adapt_pipe || !cb_ptr || !pc_128) return;
    struct MalphasVkTaaPost* tp = r->taa_post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    if (!tp->exp_cleared && tp->buf_auto_exposure.buf) {
        r->cmd_fill_buffer(cb, tp->buf_auto_exposure.buf, 0ULL, VK_WHOLE_SIZE, 0u);
        VkMemoryBarrier2 mb = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep);
        tp->exp_cleared = 1u;
    }

    TaaPostPush128GPU tpc;
    taa_fill_push_base(r, pc, frame, vp_x, vp_y, vp_w, vp_h, &tpc);
    tpc.src_tex_slot = malphas_vk_taa_is_ready(r)
        ? tp->taa_tex_slot[pc->frame_index & 1u]
        : malphas_vk_post_raw_hdr_slot(r);

    const uint32_t gw = (((vp_w + 3u) >> 2u) + 15u) / 16u;
    const uint32_t gh = (((vp_h + 3u) >> 2u) + 15u) / 16u;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, tp->exp_hist_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, tp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, tp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &tpc);
    r->cmd_dispatch(cb, gw > 0u ? gw : 1u, gh > 0u ? gh : 1u, 1u);

    VkMemoryBarrier2 mb_mid = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkDependencyInfo dep_mid = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_mid, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_mid);

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, tp->exp_adapt_pipe);
    r->cmd_push_constants(cb, tp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &tpc);
    r->cmd_dispatch(cb, 1u, 1u, 1u);

    VkMemoryBarrier2 mb_frag = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
    };
    VkDependencyInfo dep_frag = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_frag, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_frag);
}

#else

typedef int malphas_vk_taa_post_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
