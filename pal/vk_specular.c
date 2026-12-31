#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_specular.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include "vk_alpha_sort.h"
#include <stdlib.h>
#include <string.h>

typedef struct ForwardInstance {
    uint32_t inst_idx;
    uint32_t transmission;
} ForwardInstance;

typedef struct MeshDrawRange {
    uint32_t first_index;
    uint32_t index_count;
} MeshDrawRange;

struct MalphasVkSpecular {
    VkPipelineLayout comp_layout;
    VkPipelineLayout alpha_layout;
    VkPipeline       shadow_trace_pipe;
    VkPipeline       shadow_filter_pipe;
    VkPipeline       spec_trace_pipe;
    VkPipeline       spec_denoise_pipe;
    VkPipeline       alpha_pipe;

    BdaBuffer        buf_shadow_ao[2];
    BdaBuffer        buf_shadow_ao_out;

    VkImage          spec_img[2];
    MalphasVramAlloc spec_alloc[2];
    VkImageView      spec_view[2];
    uint32_t         spec_storage_slot[2];
    uint32_t         spec_sampled_slot;
    uint32_t         refract_sampled_slot;

    uint32_t         half_w;
    uint32_t         half_h;
    uint32_t         shadow_init;
    uint32_t         spec_init;

    /* Host copies for the forward pass, which would otherwise read uncached mappings every frame. */
    ForwardInstance* forward; /* packed instances that blend or transmit, NULL until the first use */
    uint32_t         forward_count;
    MeshDrawRange    ranges[MAX_MESH_ASSETS]; /* index_count is zero until the first use */
    SurfaceDraw      surfaces[SURFACE_CAPACITY]; /* only the entries drawn this frame */
    AlphaSortItem    sorted[SURFACE_CAPACITY];   /* back to front, for the entries above */
};

static struct MalphasVkSpecular* spec_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->specular) {
        r->specular = (struct MalphasVkSpecular*)calloc(1u, sizeof(struct MalphasVkSpecular));
        if (r->specular) {
            r->specular->spec_storage_slot[0] = MALPHAS_BINDLESS_INVALID_SLOT;
            r->specular->spec_storage_slot[1] = MALPHAS_BINDLESS_INVALID_SLOT;
            r->specular->spec_sampled_slot    = MALPHAS_BINDLESS_INVALID_SLOT;
            r->specular->refract_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
        }
    }
    return r->specular;
}

static void spec_compute_barrier(MalphasVkRenderer* r, VkCommandBuffer cb) {
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_TRANSFER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

void malphas_vk_spec_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->specular || !r->device) return;
    struct MalphasVkSpecular* sp = r->specular;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (sp->spec_storage_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, sp->spec_storage_slot[k]);
            sp->spec_storage_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (sp->spec_view[k]) { r->destroy_image_view(r->device, sp->spec_view[k], NULL); sp->spec_view[k] = 0; }
        if (sp->spec_img[k])  { r->destroy_image(r->device, sp->spec_img[k], NULL); sp->spec_img[k] = 0; }
        if (sp->spec_alloc[k].size > 0ULL) {
            malphas_vram_free(&r->vram, &sp->spec_alloc[k]);
            memset(&sp->spec_alloc[k], 0, sizeof(sp->spec_alloc[k]));
        }
        malphas_vk_destroy_bda_buffer(r, &sp->buf_shadow_ao[k]);
    }
    if (sp->spec_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, sp->spec_sampled_slot);
        sp->spec_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (sp->refract_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, sp->refract_sampled_slot);
        sp->refract_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    malphas_vk_destroy_bda_buffer(r, &sp->buf_shadow_ao_out);
    sp->half_w      = 0u;
    sp->half_h      = 0u;
    sp->shadow_init = 0u;
    sp->spec_init   = 0u;
}

int32_t malphas_vk_spec_resize(MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || !r->device || fb_w == 0u || fb_h == 0u) return -1;
    struct MalphasVkSpecular* sp = spec_ensure(r);
    if (!sp) return -2;

    malphas_vk_spec_destroy_screen(r);

    const uint32_t hw = (fb_w + 1u) >> 1u;
    const uint32_t hh = (fb_h + 1u) >> 1u;
    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkDeviceSize sao_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 4ULL;

    if (malphas_vk_create_bda_buffer_ex(r, sao_bytes, ssbo_clr, dev_local, dev_local, 0u, &sp->buf_shadow_ao[0]) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sao_bytes, ssbo_clr, dev_local, dev_local, 0u, &sp->buf_shadow_ao[1]) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, sao_bytes, ssbo_clr, dev_local, dev_local, 0u, &sp->buf_shadow_ao_out) != 0) {
        malphas_vk_spec_destroy_screen(r);
        return -3;
    }

    const VkFlags img_usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (malphas_vk_create_image_2d(
                r, hw, hh, VK_FORMAT_R16G16B16A16_SFLOAT, img_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &sp->spec_img[k], &sp->spec_alloc[k], &sp->spec_view[k]) != 0) {
            malphas_vk_spec_destroy_screen(r);
            return -4;
        }
        sp->spec_storage_slot[k] = malphas_vk_bindless_register_storage_image(r, sp->spec_view[k]);
        if (sp->spec_storage_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_spec_destroy_screen(r);
            return -5;
        }
    }
    sp->spec_sampled_slot = malphas_vk_bindless_register_texture(r, sp->spec_view[0], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    sp->refract_sampled_slot = malphas_vk_bindless_register_texture(r, sp->spec_view[1], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (sp->spec_sampled_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_spec_destroy_screen(r);
        return -6;
    }

    sp->half_w      = hw;
    sp->half_h      = hh;
    sp->shadow_init = 0u;
    sp->spec_init   = 0u;
    return 0;
}

int32_t malphas_vk_spec_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;
    struct MalphasVkSpecular* sp = spec_ensure(r);
    if (!sp) return -2;

    VkPushConstantRange pcr_cmp = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };
    VkPushConstantRange pcr_gfx = { VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u };

    VkPipelineLayoutCreateInfo pl_cmp;
    memset(&pl_cmp, 0, sizeof(pl_cmp));
    pl_cmp.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_cmp.setLayoutCount         = 1u;
    pl_cmp.pSetLayouts            = &r->desc_layout;
    pl_cmp.pushConstantRangeCount = 1u;
    pl_cmp.pPushConstantRanges    = &pcr_cmp;

    VkPipelineLayoutCreateInfo pl_gfx = pl_cmp;
    pl_gfx.pPushConstantRanges = &pcr_gfx;

    if (r->create_pipe_layout(r->device, &pl_cmp, NULL, &sp->comp_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_gfx, NULL, &sp->alpha_layout) != VK_SUCCESS) {
        return -3;
    }

    VkShaderModule st_cs = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "shadow_ao_rt.comp.spv") : 0;
    if (!st_cs) st_cs = malphas_vk_load_spv_module(r, shader_dir, "shadow_ao.comp.spv");
    VkShaderModule sf_cs = malphas_vk_load_spv_module(r, shader_dir, "shadow_ao_filter.comp.spv");

    VkShaderModule rt_cs = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "specular_rt.comp.spv") : 0;
    if (!rt_cs) rt_cs = malphas_vk_load_spv_module(r, shader_dir, "specular_ssr.comp.spv");
    VkShaderModule rd_cs = malphas_vk_load_spv_module(r, shader_dir, "specular_denoise.comp.spv");

    VkShaderModule fa_vs = malphas_vk_load_spv_module(r, shader_dir, "forward_alpha.vert.spv");
    VkShaderModule fa_fs = malphas_vk_load_spv_module(r, shader_dir, "forward_alpha.frag.spv");

    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType       = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.pName = "main";
    cpci.layout      = sp->comp_layout;

    if (st_cs) { cpci.stage.module = st_cs; (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &sp->shadow_trace_pipe); }
    if (sf_cs) { cpci.stage.module = sf_cs; (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &sp->shadow_filter_pipe); }
    if (rt_cs) { cpci.stage.module = rt_cs; (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &sp->spec_trace_pipe); }
    if (rd_cs) { cpci.stage.module = rd_cs; (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &sp->spec_denoise_pipe); }
    if (fa_vs && fa_fs) {
        const int32_t hdr_fmt = malphas_vk_post_is_ready(r) ? malphas_vk_post_hdr_format(r) : r->swap_format;
        (void)malphas_vk_build_gfx_pipeline(r, fa_vs, fa_fs, sp->alpha_layout, hdr_fmt, VK_FORMAT_D32_SFLOAT, 2u, 1u, &sp->alpha_pipe);
    }

    if (st_cs) r->destroy_shader_module(r->device, st_cs, NULL);
    if (sf_cs) r->destroy_shader_module(r->device, sf_cs, NULL);
    if (rt_cs) r->destroy_shader_module(r->device, rt_cs, NULL);
    if (rd_cs) r->destroy_shader_module(r->device, rd_cs, NULL);
    if (fa_vs) r->destroy_shader_module(r->device, fa_vs, NULL);
    if (fa_fs) r->destroy_shader_module(r->device, fa_fs, NULL);
    return 0;
}

void malphas_vk_spec_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->specular || !r->device) return;
    struct MalphasVkSpecular* sp = r->specular;
    if (sp->shadow_trace_pipe)  { r->destroy_pipe(r->device, sp->shadow_trace_pipe, NULL);  sp->shadow_trace_pipe = 0; }
    if (sp->shadow_filter_pipe) { r->destroy_pipe(r->device, sp->shadow_filter_pipe, NULL); sp->shadow_filter_pipe = 0; }
    if (sp->spec_trace_pipe)    { r->destroy_pipe(r->device, sp->spec_trace_pipe, NULL);    sp->spec_trace_pipe = 0; }
    if (sp->spec_denoise_pipe)  { r->destroy_pipe(r->device, sp->spec_denoise_pipe, NULL);  sp->spec_denoise_pipe = 0; }
    if (sp->alpha_pipe)         { r->destroy_pipe(r->device, sp->alpha_pipe, NULL);         sp->alpha_pipe = 0; }
    if (sp->comp_layout)        { r->destroy_pipe_layout(r->device, sp->comp_layout, NULL); sp->comp_layout = 0; }
    if (sp->alpha_layout)       { r->destroy_pipe_layout(r->device, sp->alpha_layout, NULL); sp->alpha_layout = 0; }
}

void malphas_vk_spec_destroy(MalphasVkRenderer* r) {
    if (!r || !r->specular) return;
    malphas_vk_spec_destroy_screen(r);
    malphas_vk_spec_destroy_pipelines(r);
    malphas_vk_spec_forget_pool(r);
    free(r->specular);
    r->specular = NULL;
}

uint32_t malphas_vk_spec_is_ready(const MalphasVkRenderer* r) {
    return (r && r->specular && r->specular->shadow_trace_pipe && r->specular->shadow_filter_pipe &&
            r->specular->spec_trace_pipe && r->specular->spec_denoise_pipe && r->specular->spec_img[0]) ? 1u : 0u;
}

uint64_t malphas_vk_spec_shadow_hist_bda(const MalphasVkRenderer* r, uint64_t frame_index) {
    if (!r || !r->specular || !r->specular->shadow_trace_pipe) return 0ULL;
    return r->specular->buf_shadow_ao[(uint32_t)(frame_index & 1ULL)].bda;
}

uint64_t malphas_vk_spec_shadow_out_bda(const MalphasVkRenderer* r) {
    if (!r || !r->specular || !r->specular->shadow_filter_pipe) return 0ULL;
    return r->specular->buf_shadow_ao_out.bda;
}

uint32_t malphas_vk_spec_tex_slot(const MalphasVkRenderer* r) {
    if (!r || !r->specular || !r->specular->spec_trace_pipe || !r->specular->spec_denoise_pipe) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }
    return r->specular->spec_sampled_slot;
}

static void fill_spec_push(
    const MalphasVkRenderer*        r,
    const struct MalphasVkSpecular* sp,
    const FramePushConstants128GPU* pc,
    const MalphasFrameState*        frame,
    SpecularPush128GPU*             out
) {
    memset(out, 0, sizeof(*out));
    const uint32_t vp_x = frame->vp_w > 0u ? frame->vp_x : 0u;
    const uint32_t vp_y = frame->vp_h > 0u ? frame->vp_y : 0u;
    const uint32_t vp_w = frame->vp_w > 0u ? frame->vp_w : r->width;
    const uint32_t vp_h = frame->vp_h > 0u ? frame->vp_h : r->height;
    out->bda_camera         = pc->bda_camera;
    out->bda_instances      = pc->bda_instances;
    out->bda_inst_meta      = pc->bda_inst_meta;
    out->bda_light_guides   = pc->bda_light_guides;
    out->bda_mesh_assets    = pc->bda_mesh_assets;
    out->bda_sdf_clipmap    = malphas_vk_sirius_sdf_bda(r);
    out->bda_sirius_globals = pc->bda_sirius_globals;
    out->vp_xy_packed       = (vp_x & 0xFFFFu) | ((vp_y & 0xFFFFu) << 16u);
    out->vp_wh_packed       = (vp_w & 0xFFFFu) | ((vp_h & 0xFFFFu) << 16u);
    out->half_wh_packed     = (sp->half_w & 0xFFFFu) | ((sp->half_h & 0xFFFFu) << 16u);
    out->frame_index        = (uint32_t)frame->frame_index;
    out->hiz_tex_slot       = r->hiz_tex_slot;
    out->sun_dir[0]         = pc->sun_dir[0];
    out->sun_dir[1]         = pc->sun_dir[1];
    out->sun_dir[2]         = pc->sun_dir[2];
    out->fb_width           = r->width;
    out->fb_height          = r->height;
}

void malphas_vk_spec_record_shadow_trace(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame
) {
    if (!r || !r->specular || !r->specular->shadow_trace_pipe || !r->specular->shadow_filter_pipe || !cb_ptr || !pc_128 || !frame) return;
    struct MalphasVkSpecular* sp = r->specular;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    if (!sp->shadow_init) {
        r->cmd_fill_buffer(cb, sp->buf_shadow_ao[0].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, sp->buf_shadow_ao[1].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, sp->buf_shadow_ao_out.buf, 0ULL, VK_WHOLE_SIZE, 0u);
        spec_compute_barrier(r, cb);
    }

    const uint32_t curr = (uint32_t)(frame->frame_index & 1ULL);
    const uint32_t prev = curr ^ 1u;
    const uint32_t wg_x = (sp->half_w + 7u) / 8u;
    const uint32_t wg_y = (sp->half_h + 7u) / 8u;

    SpecularPush128GPU push;
    fill_spec_push(r, sp, pc, frame, &push);
    push.bda_aux0 = sp->buf_shadow_ao[curr].bda;
    /* Keep prev history address valid on frame 0 (zero-filled above); bit 2 of flags disables temporal reuse. */
    push.bda_aux1 = sp->buf_shadow_ao[prev].bda;
    push.flags    = (r->rt_enabled ? 1u : 0u) | (r->outdoor_sky ? 2u : 0u) | (sp->shadow_init ? 4u : 0u);

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->shadow_trace_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, sp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &push);
    r->cmd_dispatch(cb, wg_x, wg_y, 1u);
    sp->shadow_init = 1u;
}

void malphas_vk_spec_record_shadow_filter(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame
) {
    if (!r || !r->specular || !r->specular->shadow_filter_pipe || !cb_ptr || !pc_128 || !frame) return;
    struct MalphasVkSpecular* sp = r->specular;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;

    SpecularPush128GPU push;
    fill_spec_push(r, sp, (const FramePushConstants128GPU*)pc_128, frame, &push);
    push.bda_aux0 = sp->buf_shadow_ao[(uint32_t)(frame->frame_index & 1ULL)].bda;
    push.bda_aux1 = sp->buf_shadow_ao_out.bda;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->shadow_filter_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, sp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &push);
    r->cmd_dispatch(cb, (sp->half_w + 7u) / 8u, (sp->half_h + 7u) / 8u, 1u);
}

void malphas_vk_spec_record_specular_trace(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame
) {
    if (!r || !r->specular || !r->specular->spec_trace_pipe || !r->specular->spec_denoise_pipe ||
        !r->specular->spec_img[0] || !r->specular->spec_img[1] || !cb_ptr || !pc_128 || !frame) return;
    struct MalphasVkSpecular* sp = r->specular;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;

    /* Transition spec_img[0] & spec_img[1] -> GENERAL */
    VkImageMemoryBarrier2 ib[2];
    malphas_vk_fill_image_barrier2(
        &ib[0], sp->spec_img[0], VK_IMAGE_ASPECT_COLOR_BIT,
        sp->spec_init ? VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
        sp->spec_init ? VK_ACCESS_2_SHADER_SAMPLED_READ_BIT : VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        sp->spec_init ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
        VK_IMAGE_LAYOUT_GENERAL
    );
    malphas_vk_fill_image_barrier2(
        &ib[1], sp->spec_img[1], VK_IMAGE_ASPECT_COLOR_BIT,
        sp->spec_init ? VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
        sp->spec_init ? VK_ACCESS_2_SHADER_STORAGE_READ_BIT : VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        sp->spec_init ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_UNDEFINED,
        VK_IMAGE_LAYOUT_GENERAL
    );
    VkDependencyInfo dep0 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, ib };
    r->cmd_barrier2(cb, &dep0);

    const uint32_t wg_x = (sp->half_w + 7u) / 8u;
    const uint32_t wg_y = (sp->half_h + 7u) / 8u;

    /* Trace pass: reads prior frame's denoised spec_img[0] (temporal history) -> writes raw+EMA into spec_img[1] */
    SpecularPush128GPU push;
    fill_spec_push(r, sp, pc, frame, &push);
    push.bda_aux0     = malphas_vk_sirius_light_tiles_bda(r);
    push.src_img_slot = sp->spec_storage_slot[0];
    push.dst_img_slot = sp->spec_storage_slot[1];
    push.history_tex_slot = malphas_vk_taa_history_slot(r, frame->frame_index);
    push.flags        = (r->rt_enabled ? 1u : 0u) | (r->outdoor_sky ? 2u : 0u) | (sp->spec_init ? 4u : 0u);

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->spec_trace_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, sp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &push);
    r->cmd_dispatch(cb, wg_x, wg_y, 1u);
}

void malphas_vk_spec_record_specular_denoise(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    const void*              pc_128,
    const MalphasFrameState* frame
) {
    if (!r || !r->specular || !r->specular->spec_denoise_pipe || !r->specular->spec_img[0] ||
        !r->specular->spec_img[1] || !cb_ptr || !pc_128 || !frame) return;
    struct MalphasVkSpecular* sp = r->specular;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;

    /* 2-pass roughness-adaptive À-Trous filter:
     * Pass 0 (step=1): spec_img[1] -> spec_img[0]
     * Pass 1 (step=2): spec_img[0] -> spec_img[1] -> Wait: finalize into spec_img[0] so spec_sampled_slot == spec_view[0]!
     * Do Pass 0 (step=2): spec_img[1] -> spec_img[0], OR single strong pass + 2nd pass into [0]:
     * Trace -> spec_img[1] -> Denoise(step=1: [1]->[0])? Let's trace -> [1], wait if 1 pass -> [0], or 2 passes if trace writes [0] (no temporal conflict if trace reads [0] into [1], then pass0 [1]->[0] step=1, pass1? wait if pass1 writes [1] then sampled_slot would alternate).
     * Even cleaner: Trace writes [1] (reading temporal history from [0]), Denoise step=1 reads [1] -> writes [0] (1-pass 5x5 B-spline bilateral!). Wait: 1-pass 5x5 at 540p is 25 taps in shared/L1 cache, zero extra barrier, AND keeps spec_img[0] as the exact denoised temporal history + sampled texture! */
    SpecularPush128GPU push;
    fill_spec_push(r, sp, (const FramePushConstants128GPU*)pc_128, frame, &push);
    push.bda_aux0     = malphas_vk_sirius_light_tiles_bda(r);
    push.src_img_slot = sp->spec_storage_slot[1];
    push.dst_img_slot = sp->spec_storage_slot[0];
    push.flags        = (r->rt_enabled ? 1u : 0u) | (r->outdoor_sky ? 2u : 0u) | (sp->spec_init ? 4u : 0u) | (1u << 8u);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->spec_denoise_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sp->comp_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, sp->comp_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &push);
    r->cmd_dispatch(cb, (sp->half_w + 7u) / 8u, (sp->half_h + 7u) / 8u, 1u);

    /* Transition spec_img[0] -> SHADER_READ_ONLY_OPTIMAL for ResolveOpaque */
    VkImageMemoryBarrier2 ib_ro;
    malphas_vk_fill_image_barrier2(
        &ib_ro, sp->spec_img[0], VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    VkDependencyInfo dep_ro = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ib_ro };
    r->cmd_barrier2(cb, &dep_ro);
    sp->spec_init = 1u;
}

void malphas_vk_spec_forget_pool(MalphasVkRenderer* r) {
    struct MalphasVkSpecular* sp = r->specular;
    if (!sp) return;
    free(sp->forward);
    sp->forward = NULL;
    sp->forward_count = 0u;
    memset(sp->ranges, 0, sizeof(sp->ranges));
}

static void gather_forward_instances(MalphasVkRenderer* r, struct MalphasVkSpecular* sp) {
    sp->forward = (ForwardInstance*)malloc((size_t)r->pak_inst_count * sizeof(ForwardInstance));
    sp->forward_count = 0u;
    if (!sp->forward || r->material_count == 0u || r->material_count > MALPHAS_MAX_GPU_MATERIALS || !r->mesh_alpha_mask) return;
    const GpuMaterialTexInfo16* tinfos = (const GpuMaterialTexInfo16*)(
        (const uint8_t*)r->buf_materials.mapped + (size_t)MALPHAS_MAX_GPU_MATERIALS * sizeof(GpuMaterial32));
    for (uint32_t i = 0u; i < r->pak_inst_count; ++i) {
        const MinstRecord64* rec = &r->pak_insts[i];
        const uint32_t mid   = (rec->mesh_id < r->mesh_count) ? rec->mesh_id : 0u;
        const uint32_t flags = rec->material_id > 0u ? tinfos[(rec->material_id - 1u) % r->material_count].flags : 0u;
        if (!(r->mesh_alpha_mask[mid] & 2u) && !(flags & MALPHAS_MAT_FORWARD)) continue;
        sp->forward[sp->forward_count++] = (ForwardInstance){ i, flags & MALPHAS_MAT_FLAG_TRANSMISSION };
    }
}

static MeshDrawRange mesh_draw_range(const MalphasVkRenderer* r, struct MalphasVkSpecular* sp, uint32_t mesh) {
    MeshDrawRange* range = &sp->ranges[mesh];
    if (range->index_count == 0u || mesh >= FIRST_POSED_MESH) { /* a list of skinned instances changes those rows */
        const GpuMeshAsset* m = &((const GpuMeshAsset*)r->buf_mesh_assets.mapped)[mesh];
        const uint64_t index_bda = m->index_bda;
        if (index_bda >= r->buf_indices.bda) {
            range->first_index = (uint32_t)((index_bda - r->buf_indices.bda) >> 2u);
            range->index_count = m->index_count;
        }
    }
    return *range;
}

void malphas_vk_spec_record_forward_alpha(
    MalphasVkRenderer* r,
    void*              cb_ptr,
    const void*        pc_128,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || !r->specular || !r->specular->alpha_pipe || !r->cmd_draw_indexed ||
        !cb_ptr || !pc_128 ||
        !r->buf_mesh_assets.mapped || !r->buf_materials.mapped || !r->buf_indices.buf) {
        return;
    }
    VkImageView hdr_view = malphas_vk_post_hdr_view(r);
    if (!hdr_view || !r->depth_view || !r->depth_image) return;

    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;
    const uint32_t fi = (uint32_t)(pc->frame_index & 1u);
    float cam_x = 0.0f, cam_y = 2.0f, cam_z = 5.0f;
    if (r->buf_camera[fi].mapped) {
        const CameraDataGPU* cam = (const CameraDataGPU*)r->buf_camera[fi].mapped;
        cam_x = cam->cam_local_m[0]; cam_y = cam->cam_local_m[1]; cam_z = cam->cam_local_m[2];
    }

    const SiriusGlobalsGPU* scene = (const SiriusGlobalsGPU*)r->buf_sirius_globals[fi].mapped;
    const InstanceSurfaces* surfaces = NULL;
    struct MalphasVkSpecular* sp = r->specular;
    AlphaSortItem* items = sp->sorted;
    if (r->pak_inst_count && r->pak_insts) {
        items = (AlphaSortItem*)(r->pak_insts + r->pak_inst_count);
    } else if (scene && (scene->flags & SCENE_HAS_SURFACES)) {
        surfaces = (const InstanceSurfaces*)(scene + 1);
    } else return;
    uint32_t n_alpha = 0u;
    uint32_t needs_refraction = 0u;
    if (!surfaces) {
        if (!sp->forward) gather_forward_instances(r, sp);
        for (uint32_t k = 0u; k < sp->forward_count && sp->forward[k].inst_idx < r->pak_insts_seeded; ++k) {
            const float* world = r->pak_insts[sp->forward[k].inst_idx].world;
            const float dx = world[3] - cam_x, dy = world[7] - cam_y, dz = world[11] - cam_z;
            needs_refraction |= sp->forward[k].transmission;
            items[n_alpha].inst_idx  = sp->forward[k].inst_idx;
            items[n_alpha++].dist_sq = dx * dx + dy * dy + dz * dz;
        }
    } else {
        const uint32_t inst_cap = scene->pad[3];
        uint32_t mask[SURFACE_CAPACITY / 32u];
        memcpy(mask, surfaces->mask, sizeof(mask));
        for (uint32_t w = 0u; w < SURFACE_CAPACITY / 32u; ++w) {
            uint32_t i = w * 32u;
            for (uint32_t bits = mask[w]; bits; bits >>= 1u, ++i) {
                if (!(bits & 1u)) continue;
                const SurfaceDraw draw = surfaces->draws[i];
                if (!(draw.flags & MALPHAS_MAT_FORWARD) || draw.slot >= inst_cap) continue;
                needs_refraction |= draw.flags & MALPHAS_MAT_FLAG_TRANSMISSION;
                sp->surfaces[i] = draw;
                const float dx = draw.x - cam_x, dy = draw.y - cam_y, dz = draw.z - cam_z;
                items[n_alpha].inst_idx = i;
                items[n_alpha++].dist_sq = dx * dx + dy * dy + dz * dz;
            }
        }
    }
    if (n_alpha == 0u) return;

    malphas_alpha_sort(items, n_alpha);

    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    VkImage hdr_img = malphas_vk_post_hdr_image(r);
    uint32_t refract_slot = MALPHAS_BINDLESS_INVALID_SLOT;

    /* Copy resolved opaque HDR scene -> half-res spec_img[1] for screen-space glass refraction (0 extra VRAM) */
    if (needs_refraction && hdr_img && sp->spec_img[1] && sp->refract_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->cmd_blit_img) {
        VkImageMemoryBarrier2 pre[2];
        malphas_vk_fill_image_barrier2(&pre[0], hdr_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
            VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
        malphas_vk_fill_image_barrier2(&pre[1], sp->spec_img[1], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            sp->spec_init ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
        VkDependencyInfo dep_pre = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, pre };
        r->cmd_barrier2(cb, &dep_pre);

        VkImageBlit blit;
        memset(&blit, 0, sizeof(blit));
        blit.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT; blit.srcSubresource.layerCount = 1u;
        blit.srcOffsets[1].x = (int32_t)r->width; blit.srcOffsets[1].y = (int32_t)r->height; blit.srcOffsets[1].z = 1;
        blit.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT; blit.dstSubresource.layerCount = 1u;
        blit.dstOffsets[1].x = (int32_t)sp->half_w; blit.dstOffsets[1].y = (int32_t)sp->half_h; blit.dstOffsets[1].z = 1;
        r->cmd_blit_img(cb, hdr_img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                        sp->spec_img[1], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &blit, VK_FILTER_LINEAR);

        VkImageMemoryBarrier2 post[2];
        malphas_vk_fill_image_barrier2(&post[0], hdr_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
        malphas_vk_fill_image_barrier2(&post[1], sp->spec_img[1], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
        VkDependencyInfo dep_post = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, post };
        r->cmd_barrier2(cb, &dep_post);
        refract_slot = sp->refract_sampled_slot;
    }

    /* Depth image -> DEPTH_STENCIL_READ_ONLY_OPTIMAL for read-only depth testing */
    VkImageMemoryBarrier2 db;
    malphas_vk_fill_image_barrier2(
        &db, r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT,
        VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL
    );
    VkDependencyInfo dep_d = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &db };
    r->cmd_barrier2(cb, &dep_d);

    VkRenderingAttachmentInfo color_att;
    memset(&color_att, 0, sizeof(color_att));
    color_att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    color_att.imageView   = hdr_view;
    color_att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    color_att.loadOp      = VK_ATTACHMENT_LOAD_OP_LOAD;
    color_att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingAttachmentInfo depth_att;
    memset(&depth_att, 0, sizeof(depth_att));
    depth_att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    depth_att.imageView   = r->depth_view;
    depth_att.imageLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL;
    depth_att.loadOp      = VK_ATTACHMENT_LOAD_OP_LOAD;
    depth_att.storeOp     = VK_ATTACHMENT_STORE_OP_NONE;

    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea.offset.x  = (int32_t)vp_x;
    ri.renderArea.offset.y  = (int32_t)vp_y;
    ri.renderArea.extent.width  = vp_w;
    ri.renderArea.extent.height = vp_h;
    ri.layerCount           = 1u;
    ri.colorAttachmentCount = 1u;
    ri.pColorAttachments    = &color_att;
    ri.pDepthAttachment     = &depth_att;

    VkViewport vp = { (float)vp_x, (float)vp_y, (float)vp_w, (float)vp_h, 0.0f, 1.0f };
    VkRect2D   sc = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };

    FramePushConstants128GPU pc_local = *pc;
    pc_local.pad[2] = refract_slot;

    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, &vp);
    r->cmd_set_scissor(cb, 0u, 1u, &sc);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, sp->alpha_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, sp->alpha_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, sp->alpha_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc_local);
    r->cmd_bind_index_buf(cb, r->buf_indices.buf, 0ULL, VK_INDEX_TYPE_UINT32);

    for (uint32_t k = 0u; k < n_alpha; ++k) {
        const uint32_t id = items[k].inst_idx;
        const uint32_t mesh = surfaces ? sp->surfaces[id].mesh : r->pak_insts[id].mesh_id;
        const uint32_t slot = surfaces ? sp->surfaces[id].slot : id;
        const MeshDrawRange range = mesh_draw_range(r, sp, mesh < MAX_MESH_ASSETS ? mesh : 0u);
        if (range.index_count) r->cmd_draw_indexed(cb, range.index_count, 1u, range.first_index, 0, slot);
    }
    r->cmd_end_rendering(cb);

    /* Later passes sample depth in the layout that the graph tracks. */
    VkImageMemoryBarrier2 back[2];
    uint32_t n_back = 1u;
    malphas_vk_fill_image_barrier2(&back[0], r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT,
        VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (refract_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_fill_image_barrier2(&back[n_back++], sp->spec_img[1], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_IMAGE_LAYOUT_GENERAL);
    }
    VkDependencyInfo dep_back = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, n_back, back };
    r->cmd_barrier2(cb, &dep_back);
}

#else

typedef int malphas_vk_specular_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
