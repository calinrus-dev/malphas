#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_sirius.h"

#if !defined(__APPLE__) && !defined(__ANDROID__) && !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <stdlib.h>
#include <string.h>

#ifndef VK_FORMAT_R16G16B16A16_SFLOAT
  #define VK_FORMAT_R16G16B16A16_SFLOAT 97
#endif

struct MalphasVkSirius {
    VkPipelineLayout sdf_layout;
    VkPipelineLayout restir_layout;
    VkPipelineLayout denoise_layout;
    VkPipeline       sdf_pipe;
    VkPipeline       restir_pipe_on;
    VkPipeline       restir_pipe_off;
    VkPipeline       denoise_pipe;

    BdaBuffer        buf_sdf_clipmap;
    uint32_t         sdf_initialized;
    uint32_t         sdf_slice_cursor;

    BdaBuffer        buf_reservoirs[2];
    BdaBuffer        buf_moments;
    VkImage          gi_img;
    MalphasVramAlloc gi_alloc;
    VkImageView      gi_view;
    uint32_t         gi_storage_slot;
    uint32_t         gi_sampled_slot;
    uint32_t         gi_initialized;
    uint32_t         half_w;
    uint32_t         half_h;
};

static struct MalphasVkSirius* sirius_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->sirius_p3) {
        r->sirius_p3 = (struct MalphasVkSirius*)calloc(1u, sizeof(struct MalphasVkSirius));
        if (r->sirius_p3) {
            r->sirius_p3->gi_storage_slot = MALPHAS_BINDLESS_INVALID_SLOT;
            r->sirius_p3->gi_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
        }
    }
    return r->sirius_p3;
}

void malphas_vk_sirius_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->sirius_p3 || !r->device) return;
    struct MalphasVkSirius* s = r->sirius_p3;
    if (s->gi_storage_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_storage_image(r, s->gi_storage_slot);
        s->gi_storage_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (s->gi_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, s->gi_sampled_slot);
        s->gi_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (s->gi_view) { r->destroy_image_view(r->device, s->gi_view, NULL); s->gi_view = 0; }
    if (s->gi_img)  { r->destroy_image(r->device, s->gi_img, NULL); s->gi_img = 0; }
    if (s->gi_alloc.size > 0ULL) {
        malphas_vram_free(&r->vram, &s->gi_alloc);
        memset(&s->gi_alloc, 0, sizeof(s->gi_alloc));
    }
    malphas_vk_destroy_bda_buffer(r, &s->buf_reservoirs[0]);
    malphas_vk_destroy_bda_buffer(r, &s->buf_reservoirs[1]);
    malphas_vk_destroy_bda_buffer(r, &s->buf_moments);
    s->gi_initialized = 0u;
    s->half_w = 0u;
    s->half_h = 0u;
}

int32_t malphas_vk_sirius_resize(MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || !r->device || fb_w == 0u || fb_h == 0u) return -1;
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return -2;

    malphas_vk_sirius_destroy_screen(r);

    const uint32_t hw = (fb_w + 1u) >> 1u;
    const uint32_t hh = (fb_h + 1u) >> 1u;
    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkDeviceSize res_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 32ULL;
    const VkDeviceSize mom_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 16ULL;

    if (malphas_vk_create_bda_buffer_ex(r, res_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_reservoirs[0]) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, res_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_reservoirs[1]) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, mom_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_moments) != 0) {
        malphas_vk_sirius_destroy_screen(r);
        return -3;
    }

    const VkFlags img_usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    if (malphas_vk_create_image_2d(
            r, hw, hh, VK_FORMAT_R16G16B16A16_SFLOAT, img_usage, VK_IMAGE_ASPECT_COLOR_BIT,
            &s->gi_img, &s->gi_alloc, &s->gi_view) != 0) {
        malphas_vk_sirius_destroy_screen(r);
        return -4;
    }

    s->gi_storage_slot = malphas_vk_bindless_register_storage_image(r, s->gi_view);
    s->gi_sampled_slot = malphas_vk_bindless_register_texture(r, s->gi_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (s->gi_storage_slot == MALPHAS_BINDLESS_INVALID_SLOT || s->gi_sampled_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_sirius_destroy_screen(r);
        return -5;
    }
    s->half_w = hw;
    s->half_h = hh;
    s->gi_initialized = 0u;
    return 0;
}

int32_t malphas_vk_sirius_create_pipelines(MalphasVkRenderer* r, const MalphasVkCaps* caps, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;
    struct MalphasVkSirius* s = sirius_ensure(r);
    if (!s) return -2;

    /* Allocate 6.0 MiB Tier 0 128^3 x 3 Global SDF Clipmap when HW RT is unavailable or forced */
    if ((r->rt_enabled == 0u || getenv("MALPHAS_FORCE_SDF_CLIPMAP") != NULL) && s->buf_sdf_clipmap.buf == 0) {
        const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        (void)malphas_vk_create_bda_buffer_ex(
            r, MALPHAS_SDF_CLIPMAP_BYTES, ssbo_clr, dev_local, dev_local, 0u, &s->buf_sdf_clipmap
        );
        s->sdf_initialized  = 0u;
        s->sdf_slice_cursor = 0u;
    }

    VkPushConstantRange pcr64  = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 64u };
    VkPushConstantRange pcr128 = { VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u };

    VkPipelineLayoutCreateInfo pl_sdf;
    memset(&pl_sdf, 0, sizeof(pl_sdf));
    pl_sdf.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_sdf.pushConstantRangeCount = 1u;
    pl_sdf.pPushConstantRanges    = &pcr64;

    VkPipelineLayoutCreateInfo pl_res;
    memset(&pl_res, 0, sizeof(pl_res));
    pl_res.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    pl_res.setLayoutCount         = 1u;
    pl_res.pSetLayouts            = &r->desc_layout;
    pl_res.pushConstantRangeCount = 1u;
    pl_res.pPushConstantRanges    = &pcr128;

    VkPipelineLayoutCreateInfo pl_den = pl_res;
    pl_den.pPushConstantRanges = &pcr64;

    if (r->create_pipe_layout(r->device, &pl_sdf, NULL, &s->sdf_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_res, NULL, &s->restir_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_den, NULL, &s->denoise_layout) != VK_SUCCESS) {
        return -3;
    }

    VkShaderModule sdf_cs = malphas_vk_load_spv_module(r, shader_dir, "sdf_clipmap.comp.spv");
    VkShaderModule rst_cs = r->rt_enabled ? malphas_vk_load_spv_module(r, shader_dir, "sirius_restir_rt.comp.spv") : 0;
    if (!rst_cs) rst_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_restir.comp.spv");
    VkShaderModule den_cs = malphas_vk_load_spv_module(r, shader_dir, "sirius_denoise.comp.spv");

    const VkSpecializationMapEntry spec_entries[2] = {
        { 0u, 0u, sizeof(uint32_t) },
        { 1u, sizeof(uint32_t), sizeof(uint32_t) },
    };
    const uint32_t spec_on[2]  = { caps ? caps->hw_ray_query : 0u, 1u };
    const uint32_t spec_off[2] = { caps ? caps->hw_ray_query : 0u, 0u };
    VkSpecializationInfo si_on  = { 2u, 0u, spec_entries, sizeof(spec_on),  spec_on };
    VkSpecializationInfo si_off = { 2u, 0u, spec_entries, sizeof(spec_off), spec_off };

    VkComputePipelineCreateInfo cpci;
    memset(&cpci, 0, sizeof(cpci));
    cpci.sType       = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
    cpci.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    cpci.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    cpci.stage.pName = "main";

    if (sdf_cs) {
        cpci.stage.module = sdf_cs; cpci.layout = s->sdf_layout; cpci.stage.pSpecializationInfo = NULL;
        (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->sdf_pipe);
    }
    if (rst_cs) {
        cpci.stage.module = rst_cs; cpci.layout = s->restir_layout;
        cpci.stage.pSpecializationInfo = &si_on;
        (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->restir_pipe_on);
        cpci.stage.pSpecializationInfo = &si_off;
        (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->restir_pipe_off);
    }
    if (den_cs) {
        cpci.stage.module = den_cs; cpci.layout = s->denoise_layout; cpci.stage.pSpecializationInfo = NULL;
        (void)r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &s->denoise_pipe);
    }

    if (sdf_cs) r->destroy_shader_module(r->device, sdf_cs, NULL);
    if (rst_cs) r->destroy_shader_module(r->device, rst_cs, NULL);
    if (den_cs) r->destroy_shader_module(r->device, den_cs, NULL);
    return 0;
}

void malphas_vk_sirius_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->sirius_p3 || !r->device) return;
    struct MalphasVkSirius* s = r->sirius_p3;
    if (s->sdf_pipe)        { r->destroy_pipe(r->device, s->sdf_pipe, NULL);        s->sdf_pipe = 0; }
    if (s->restir_pipe_on)  { r->destroy_pipe(r->device, s->restir_pipe_on, NULL);  s->restir_pipe_on = 0; }
    if (s->restir_pipe_off) { r->destroy_pipe(r->device, s->restir_pipe_off, NULL); s->restir_pipe_off = 0; }
    if (s->denoise_pipe)    { r->destroy_pipe(r->device, s->denoise_pipe, NULL);    s->denoise_pipe = 0; }
    if (s->sdf_layout)      { r->destroy_pipe_layout(r->device, s->sdf_layout, NULL);     s->sdf_layout = 0; }
    if (s->restir_layout)   { r->destroy_pipe_layout(r->device, s->restir_layout, NULL);  s->restir_layout = 0; }
    if (s->denoise_layout)  { r->destroy_pipe_layout(r->device, s->denoise_layout, NULL); s->denoise_layout = 0; }
}

void malphas_vk_sirius_destroy(MalphasVkRenderer* r) {
    if (!r || !r->sirius_p3) return;
    malphas_vk_sirius_destroy_screen(r);
    malphas_vk_sirius_destroy_pipelines(r);
    malphas_vk_destroy_bda_buffer(r, &r->sirius_p3->buf_sdf_clipmap);
    free(r->sirius_p3);
    r->sirius_p3 = NULL;
}

uint64_t malphas_vk_sirius_sdf_bda(const MalphasVkRenderer* r) {
    return (r && r->sirius_p3) ? r->sirius_p3->buf_sdf_clipmap.bda : 0ULL;
}

uint32_t malphas_vk_sirius_denoised_slot(const MalphasVkRenderer* r) {
    if (!r || !r->sirius_p3 || !r->sirius_p3->restir_pipe_on || !r->sirius_p3->denoise_pipe) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }
    return r->sirius_p3->gi_sampled_slot;
}

static void emit_compute_mem_barrier(MalphasVkRenderer* r, VkCommandBuffer cb) {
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

void malphas_vk_sirius_record_passes(
    MalphasVkRenderer*       r,
    void*                    cb_ptr,
    uint32_t                 fi,
    const void*              pc_128,
    const MalphasFrameState* frame,
    uint32_t                 dirty_count,
    uint32_t                 draw_instances,
    uint32_t                 p_sir_inv,
    uint32_t                 p_sir_upd
) {
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    MalphasRgPlan* rg  = &r->rg_plan;
    const FramePushConstants128GPU* pc = (const FramePushConstants128GPU*)pc_128;
    struct MalphasVkSirius* s = r->sirius_p3;

    /* Pass 7: Sirius Compute Stage 1 — Closed-Loop Soft Invalidation + Optional Tier 0 SDF Clipmap */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_sir_inv);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_inv].ts_begin, 0u);
    if (dirty_count > 0u && frame->sirius_guiding_enabled != 0u) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_invalidate_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, pc);
        r->cmd_dispatch(cb, (GUIDE_BUFFER_CAP + 63u) / 64u, 1u, 1u);
    }
    if (s && s->sdf_pipe && s->buf_sdf_clipmap.bda != 0ULL) {
        const uint32_t slices = s->sdf_initialized ? 16u : MALPHAS_SDF_CLIPMAP_DIM;
        SdfUpdatePush64GPU sp;
        memset(&sp, 0, sizeof(sp));
        sp.bda_sdf_clipmap  = s->buf_sdf_clipmap.bda;
        sp.bda_instances    = r->buf_inst_xform.bda;
        sp.bda_inst_meta    = r->buf_inst_meta.bda;
        sp.bda_mesh_assets  = r->buf_mesh_assets.bda;
        sp.base_voxel_size  = 0.125f;
        sp.active_instances = draw_instances;
        sp.slice_start      = s->sdf_initialized ? s->sdf_slice_cursor : 0u;
        sp.slice_count      = slices;
        sp.frame_index      = (uint32_t)frame->frame_index;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->sdf_pipe);
        r->cmd_push_constants(cb, s->sdf_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(sp), &sp);
        r->cmd_dispatch(cb, 4u, 16u, slices * 3u);
        s->sdf_initialized  = 1u;
        s->sdf_slice_cursor = (s->sdf_slice_cursor + slices) & 127u;
        emit_compute_mem_barrier(r, cb);
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_inv].ts_end, 1u);

    /* Pass 8: Sirius World Cache Update + Half-Res ReSTIR PT + Spatiotemporal Denoiser */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_sir_upd);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_upd].ts_begin, 0u);

    VkPipeline sir_pipe = (frame->sirius_guiding_enabled != 0u) ? r->sirius_pipe_on : r->sirius_pipe_off;
    uint32_t probe_inst = draw_instances > 4096u ? 4096u : draw_instances;
    uint32_t guide_wg   = (probe_inst * 6u + 1536u + 63u) / 64u;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sir_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, pc);
    r->cmd_dispatch(cb, guide_wg, 1u, 1u);

    if (s && s->restir_pipe_on && s->denoise_pipe && s->gi_img && s->half_w > 0u && s->half_h > 0u) {
        if (!s->gi_initialized) {
            r->cmd_fill_buffer(cb, s->buf_reservoirs[0].buf, 0ULL, VK_WHOLE_SIZE, 0u);
            r->cmd_fill_buffer(cb, s->buf_reservoirs[1].buf, 0ULL, VK_WHOLE_SIZE, 0u);
            r->cmd_fill_buffer(cb, s->buf_moments.buf,       0ULL, VK_WHOLE_SIZE, 0u);
        }
        emit_compute_mem_barrier(r, cb);

        const uint32_t vp_x = frame->vp_w > 0u ? frame->vp_x : 0u;
        const uint32_t vp_y = frame->vp_h > 0u ? frame->vp_y : 0u;
        const uint32_t vp_w = frame->vp_w > 0u ? frame->vp_w : r->width;
        const uint32_t vp_h = frame->vp_h > 0u ? frame->vp_h : r->height;
        const uint32_t curr_slot = (uint32_t)(frame->frame_index & 1ULL);
        const uint32_t prev_slot = curr_slot ^ 1u;

        SiriusRestirPush128GPU rp;
        memset(&rp, 0, sizeof(rp));
        rp.bda_camera         = pc->bda_camera;
        rp.bda_instances      = pc->bda_instances;
        rp.bda_inst_meta      = pc->bda_inst_meta;
        rp.bda_light_guides   = pc->bda_light_guides;
        rp.bda_mesh_assets    = pc->bda_mesh_assets;
        rp.bda_sdf_clipmap    = s->buf_sdf_clipmap.bda;
        rp.bda_sirius_globals = pc->bda_sirius_globals;
        rp.bda_res_curr       = s->buf_reservoirs[curr_slot].bda;
        rp.bda_res_prev       = s->gi_initialized ? s->buf_reservoirs[prev_slot].bda : 0ULL;
        rp.vp_xy_packed       = (vp_x & 0xFFFFu) | ((vp_y & 0xFFFFu) << 16u);
        rp.vp_wh_packed       = (vp_w & 0xFFFFu) | ((vp_h & 0xFFFFu) << 16u);
        rp.half_wh_packed     = (s->half_w & 0xFFFFu) | ((s->half_h & 0xFFFFu) << 16u);
        rp.frame_index        = (uint32_t)frame->frame_index;
        rp.bucket_mask        = pc->light_guide_bucket_mask;
        rp.sun_dir[0]         = pc->sun_dir[0];
        rp.sun_dir[1]         = pc->sun_dir[1];
        rp.sun_dir[2]         = pc->sun_dir[2];
        rp.flags              = frame->sirius_guiding_enabled ? 1u : 0u;
        rp.fb_width           = r->width;
        rp.fb_height          = r->height;

        VkPipeline rp_pipe = (frame->sirius_guiding_enabled != 0u) ? s->restir_pipe_on : s->restir_pipe_off;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, rp_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->restir_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, s->restir_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(rp), &rp);
        r->cmd_dispatch(cb, (s->half_w + 7u) / 8u, (s->half_h + 7u) / 8u, 1u);

        /* Transition gi_img -> GENERAL + wait for ReSTIR reservoir writes */
        VkImageMemoryBarrier2 ib_gen;
        malphas_vk_fill_image_barrier2(
            &ib_gen, s->gi_img, VK_IMAGE_ASPECT_COLOR_BIT,
            s->gi_initialized ? VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
            s->gi_initialized ? VK_ACCESS_2_SHADER_SAMPLED_READ_BIT : VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            s->gi_initialized ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED,
            VK_IMAGE_LAYOUT_GENERAL
        );
        VkMemoryBarrier2 mb_rd = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
        };
        VkDependencyInfo dep_d = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_rd, 0u, NULL, 1u, &ib_gen };
        r->cmd_barrier2(cb, &dep_d);

        SiriusDenoisePush64GPU dp;
        memset(&dp, 0, sizeof(dp));
        dp.bda_res_curr = s->buf_reservoirs[curr_slot].bda;
        dp.bda_moments  = s->buf_moments.bda;
        dp.half_w       = s->half_w;
        dp.half_h       = s->half_h;
        dp.frame_index  = s->gi_initialized ? (uint32_t)frame->frame_index : 0u;
        dp.dst_img_slot = s->gi_storage_slot;
        dp.step_size    = 2u;
        dp.flags        = frame->sirius_guiding_enabled ? 1u : 0u;

        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->denoise_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, s->denoise_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, s->denoise_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(dp), &dp);
        r->cmd_dispatch(cb, (s->half_w + 7u) / 8u, (s->half_h + 7u) / 8u, 1u);

        /* Transition denoised GI image -> SHADER_READ_ONLY_OPTIMAL for fs_resolve */
        VkImageMemoryBarrier2 ib_ro;
        malphas_vk_fill_image_barrier2(
            &ib_ro, s->gi_img, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        VkDependencyInfo dep_ro = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ib_ro };
        r->cmd_barrier2(cb, &dep_ro);
        s->gi_initialized = 1u;
    }

    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_sir_upd].ts_end, 1u);
}

#else

typedef int malphas_vk_sirius_nonempty_tu;

#endif /* !__APPLE__ && !__ANDROID__ && !MALPHAS_RG_STANDALONE */
