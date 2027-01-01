#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_post.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include "vk_lut_bank.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

struct MalphasVkPost {
    VkPipelineLayout motion_layout;
    VkPipelineLayout half_gbuf_layout;
    VkPipelineLayout tonemap_layout;
    VkPipeline       motion_pipe;
    VkPipeline       half_gbuf_pipe;
    VkPipeline       tonemap_pipe;

    int32_t          hdr_format;
    VkImage          hdr_img;
    MalphasVramAlloc hdr_alloc;
    VkImageView      hdr_view;
    uint32_t         hdr_tex_slot;

    VkImage          motion_img;
    MalphasVramAlloc motion_alloc;
    VkImageView      motion_view;
    uint32_t         motion_tex_slot;

    BdaBuffer        buf_half_gbuf[2];
    BdaBuffer        buf_frame_ext[FRAMES_IN_FLIGHT];
    MalphasVkLutBank lut_bank;
    uint32_t         half_w;
    uint32_t         half_h;
    uint32_t         gbuf_cleared;

    float            prev_unjit_vp[16];
    float            prev_jitter_ndc[2];
    int32_t          prev_cam_sector[3];
    uint32_t         prev_cam_valid;
};

static float halton_seq(uint32_t idx, uint32_t base) {
    float f = 1.0f;
    float r = 0.0f;
    while (idx > 0u) {
        f /= (float)base;
        r += f * (float)(idx % base);
        idx /= base;
    }
    return r;
}

static struct MalphasVkPost* post_ensure(MalphasVkRenderer* r) {
    if (!r) return NULL;
    if (!r->post) {
        r->post = (struct MalphasVkPost*)calloc(1u, sizeof(struct MalphasVkPost));
        if (r->post) {
            r->post->hdr_format      = VK_FORMAT_B10G11R11_UFLOAT_PACK32;
            r->post->hdr_tex_slot    = MALPHAS_BINDLESS_INVALID_SLOT;
            r->post->motion_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
        }
    }
    return r->post;
}

/* Column-major 4x4 Gauss-Jordan matrix inverse in double precision. */
static int invert_mat4_col_major(const float in_m[16], float out_m[16]) {
    double a[4][8];
    for (int row = 0; row < 4; ++row) {
        for (int col = 0; col < 4; ++col) {
            a[row][col]     = (double)in_m[col * 4 + row];
            a[row][col + 4] = (row == col) ? 1.0 : 0.0;
        }
    }
    for (int col = 0; col < 4; ++col) {
        int piv = col;
        double best = fabs(a[col][col]);
        for (int r = col + 1; r < 4; ++r) {
            double v = fabs(a[r][col]);
            if (v > best) { best = v; piv = r; }
        }
        if (best < 1e-12) return 0;
        if (piv != col) {
            for (int c = 0; c < 8; ++c) {
                double tmp = a[col][c]; a[col][c] = a[piv][c]; a[piv][c] = tmp;
            }
        }
        const double inv_p = 1.0 / a[col][col];
        for (int c = 0; c < 8; ++c) a[col][c] *= inv_p;
        for (int r = 0; r < 4; ++r) {
            if (r == col) continue;
            const double f = a[r][col];
            if (f != 0.0) {
                for (int c = 0; c < 8; ++c) a[r][c] -= f * a[col][c];
            }
        }
    }
    for (int row = 0; row < 4; ++row) {
        for (int col = 0; col < 4; ++col) {
            out_m[col * 4 + row] = (float)a[row][col + 4];
        }
    }
    return 1;
}

void malphas_vk_post_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->post || !r->device) return;
    struct MalphasVkPost* p = r->post;
    if (p->hdr_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, p->hdr_tex_slot);
        p->hdr_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (p->motion_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, p->motion_tex_slot);
        p->motion_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (p->hdr_view)    { r->destroy_image_view(r->device, p->hdr_view, NULL); p->hdr_view = 0; }
    if (p->hdr_img)     { r->destroy_image(r->device, p->hdr_img, NULL); p->hdr_img = 0; }
    if (p->hdr_alloc.size > 0ULL) {
        malphas_vram_free(&r->vram, &p->hdr_alloc);
        memset(&p->hdr_alloc, 0, sizeof(p->hdr_alloc));
    }
    if (p->motion_view) { r->destroy_image_view(r->device, p->motion_view, NULL); p->motion_view = 0; }
    if (p->motion_img)  { r->destroy_image(r->device, p->motion_img, NULL); p->motion_img = 0; }
    if (p->motion_alloc.size > 0ULL) {
        malphas_vram_free(&r->vram, &p->motion_alloc);
        memset(&p->motion_alloc, 0, sizeof(p->motion_alloc));
    }
    malphas_vk_destroy_bda_buffer(r, &p->buf_half_gbuf[0]);
    malphas_vk_destroy_bda_buffer(r, &p->buf_half_gbuf[1]);
    p->half_w         = 0u;
    p->half_h         = 0u;
    p->gbuf_cleared   = 0u;
    p->prev_cam_valid = 0u;
}

int32_t malphas_vk_post_resize(MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || !r->device || fb_w == 0u || fb_h == 0u) return -1;
    struct MalphasVkPost* p = post_ensure(r);
    if (!p) return -2;

    malphas_vk_post_destroy_screen(r);

    const VkFlags hdr_usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                              VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    p->hdr_format = VK_FORMAT_B10G11R11_UFLOAT_PACK32;
    if (malphas_vk_create_image_2d(
            r, fb_w, fb_h, p->hdr_format, hdr_usage, VK_IMAGE_ASPECT_COLOR_BIT,
            &p->hdr_img, &p->hdr_alloc, &p->hdr_view) != 0) {
        p->hdr_format = VK_FORMAT_R16G16B16A16_SFLOAT;
        if (malphas_vk_create_image_2d(
                r, fb_w, fb_h, p->hdr_format, hdr_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &p->hdr_img, &p->hdr_alloc, &p->hdr_view) != 0) {
            malphas_vk_post_destroy_screen(r);
            return -3;
        }
    }

    const VkFlags mot_usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    if (malphas_vk_create_image_2d(
            r, fb_w, fb_h, VK_FORMAT_R16G16_SFLOAT, mot_usage, VK_IMAGE_ASPECT_COLOR_BIT,
            &p->motion_img, &p->motion_alloc, &p->motion_view) != 0) {
        malphas_vk_post_destroy_screen(r);
        return -4;
    }

    p->hdr_tex_slot    = malphas_vk_bindless_register_texture(r, p->hdr_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    p->motion_tex_slot = malphas_vk_bindless_register_texture(r, p->motion_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (p->hdr_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT || p->motion_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_post_destroy_screen(r);
        return -5;
    }

    const uint32_t hw = (fb_w + 1u) >> 1u;
    const uint32_t hh = (fb_h + 1u) >> 1u;
    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkDeviceSize gb_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 4ULL;
    if (malphas_vk_create_bda_buffer_ex(r, gb_bytes, ssbo_clr, dev_local, dev_local, 0u, &p->buf_half_gbuf[0]) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, gb_bytes, ssbo_clr, dev_local, dev_local, 0u, &p->buf_half_gbuf[1]) != 0) {
        malphas_vk_post_destroy_screen(r);
        return -6;
    }

    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkDeviceSize ext_bytes = (VkDeviceSize)(sizeof(FrameExt320GPU) + sizeof(LutBankHeaderGPU));
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        if (!p->buf_frame_ext[i].buf) {
            if (malphas_vk_create_bda_buffer_ex(
                    r, ext_bytes, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
                    host_vis, host_vis, 1u, &p->buf_frame_ext[i]) != 0) {
                malphas_vk_post_destroy_screen(r);
                return -7;
            }
            memset(p->buf_frame_ext[i].mapped, 0, (size_t)ext_bytes);
        }
    }

    p->half_w = hw;
    p->half_h = hh;
    return 0;
}

int32_t malphas_vk_post_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;
    struct MalphasVkPost* p = post_ensure(r);
    if (!p) return -2;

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

    if (r->create_pipe_layout(r->device, &pl_gfx, NULL, &p->motion_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_cmp, NULL, &p->half_gbuf_layout) != VK_SUCCESS ||
        r->create_pipe_layout(r->device, &pl_gfx, NULL, &p->tonemap_layout) != VK_SUCCESS) {
        return -3;
    }

    VkShaderModule mot_vs = malphas_vk_load_spv_module(r, shader_dir, "motion_gbuf.vert.spv");
    VkShaderModule mot_fs = malphas_vk_load_spv_module(r, shader_dir, "motion_gbuf.frag.spv");
    VkShaderModule gb_cs  = malphas_vk_load_spv_module(r, shader_dir, "half_gbuf.comp.spv");
    VkShaderModule tm_vs  = malphas_vk_load_spv_module(r, shader_dir, "tonemap_post.vert.spv");
    VkShaderModule tm_fs  = malphas_vk_load_spv_module(r, shader_dir, "tonemap_post.frag.spv");

    int32_t ok = 0;
    if (mot_vs && mot_fs) {
        if (malphas_vk_build_gfx_pipeline(r, mot_vs, mot_fs, p->motion_layout, VK_FORMAT_R16G16_SFLOAT, 0, 0u, 0u, &p->motion_pipe) != 0) ok = -4;
    }
    if (ok == 0 && tm_vs && tm_fs) {
        if (malphas_vk_build_gfx_pipeline(r, tm_vs, tm_fs, p->tonemap_layout, r->swap_format, 0, 0u, 0u, &p->tonemap_pipe) != 0) ok = -5;
    }
    if (ok == 0 && gb_cs) {
        VkComputePipelineCreateInfo cpci;
        memset(&cpci, 0, sizeof(cpci));
        cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.module = gb_cs;
        cpci.stage.pName  = "main";
        cpci.layout       = p->half_gbuf_layout;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &p->half_gbuf_pipe) != VK_SUCCESS) ok = -6;
    }

    if (mot_vs) r->destroy_shader_module(r->device, mot_vs, NULL);
    if (mot_fs) r->destroy_shader_module(r->device, mot_fs, NULL);
    if (gb_cs)  r->destroy_shader_module(r->device, gb_cs, NULL);
    if (tm_vs)  r->destroy_shader_module(r->device, tm_vs, NULL);
    if (tm_fs)  r->destroy_shader_module(r->device, tm_fs, NULL);
    if (ok == 0) {
        malphas_vk_lut_bank_init(r, &p->lut_bank, shader_dir);
    }
    return ok;
}

void malphas_vk_post_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->post || !r->device) return;
    struct MalphasVkPost* p = r->post;
    if (p->motion_pipe)      { r->destroy_pipe(r->device, p->motion_pipe, NULL); p->motion_pipe = 0; }
    if (p->half_gbuf_pipe)   { r->destroy_pipe(r->device, p->half_gbuf_pipe, NULL); p->half_gbuf_pipe = 0; }
    if (p->tonemap_pipe)     { r->destroy_pipe(r->device, p->tonemap_pipe, NULL); p->tonemap_pipe = 0; }
    if (p->motion_layout)    { r->destroy_pipe_layout(r->device, p->motion_layout, NULL); p->motion_layout = 0; }
    if (p->half_gbuf_layout) { r->destroy_pipe_layout(r->device, p->half_gbuf_layout, NULL); p->half_gbuf_layout = 0; }
    if (p->tonemap_layout)   { r->destroy_pipe_layout(r->device, p->tonemap_layout, NULL); p->tonemap_layout = 0; }
}

void malphas_vk_post_destroy(MalphasVkRenderer* r) {
    if (!r || !r->post) return;
    malphas_vk_post_destroy_screen(r);
    malphas_vk_post_destroy_pipelines(r);
    malphas_vk_lut_bank_destroy(r, &r->post->lut_bank);
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        malphas_vk_destroy_bda_buffer(r, &r->post->buf_frame_ext[i]);
    }
    free(r->post);
    r->post = NULL;
}

int32_t malphas_vk_post_hdr_format(const MalphasVkRenderer* r) {
    if (r && r->post && r->post->hdr_img) return r->post->hdr_format;
    return r ? r->swap_format : VK_FORMAT_B8G8R8A8_UNORM;
}

VkImage     malphas_vk_post_hdr_image(const MalphasVkRenderer* r)    { return (r && r->post) ? r->post->hdr_img : 0; }
VkImageView malphas_vk_post_hdr_view(const MalphasVkRenderer* r)     { return (r && r->post) ? r->post->hdr_view : 0; }
VkImage     malphas_vk_post_motion_image(const MalphasVkRenderer* r) { return (r && r->post) ? r->post->motion_img : 0; }
VkImageView malphas_vk_post_motion_view(const MalphasVkRenderer* r)  { return (r && r->post) ? r->post->motion_view : 0; }
uint32_t    malphas_vk_post_raw_hdr_slot(const MalphasVkRenderer* r) { return (r && r->post) ? r->post->hdr_tex_slot : MALPHAS_BINDLESS_INVALID_SLOT; }
uint32_t    malphas_vk_post_motion_slot(const MalphasVkRenderer* r)  { return (r && r->post) ? r->post->motion_tex_slot : MALPHAS_BINDLESS_INVALID_SLOT; }

uint32_t malphas_vk_post_is_ready(const MalphasVkRenderer* r) {
    return (r && r->post && r->post->hdr_img && r->post->tonemap_pipe) ? 1u : 0u;
}

uint64_t malphas_vk_post_update_frame_ext(
    MalphasVkRenderer* r,
    uint32_t           fi,
    void*              camera_96b,
    uint64_t           frame_index,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || !r->post || !camera_96b || !r->post->buf_frame_ext[fi].mapped) return 0ULL;
    struct MalphasVkPost* p = r->post;
    /* The mapped camera can be uncached memory, so read it once and work on the copy. */
    CameraDataGPU cam_copy;
    memcpy(&cam_copy, camera_96b, sizeof(cam_copy));
    CameraDataGPU* cam = &cam_copy;
    FrameExt320GPU* ext = (FrameExt320GPU*)p->buf_frame_ext[fi].mapped;
    memset(ext, 0, sizeof(*ext));

    memcpy(ext->unjit_view_proj, cam->view_proj, sizeof(ext->unjit_view_proj));
    if (!invert_mat4_col_major(cam->view_proj, ext->inv_unjit_view_proj)) {
        ext->inv_unjit_view_proj[0] = 1.0f; ext->inv_unjit_view_proj[5] = 1.0f;
        ext->inv_unjit_view_proj[10] = 1.0f; ext->inv_unjit_view_proj[15] = 1.0f;
    }

    if (p->prev_cam_valid) {
        memcpy(ext->prev_vp_from_curr_cam, p->prev_unjit_vp, sizeof(ext->prev_vp_from_curr_cam));
        /* Sector-boundary double-precision translation if 1 km world sector changed */
        const double dsx = (double)(cam->cam_sector_km[0] - p->prev_cam_sector[0]) * 1000.0;
        const double dsy = (double)(cam->cam_sector_km[1] - p->prev_cam_sector[1]) * 1000.0;
        const double dsz = (double)(cam->cam_sector_km[2] - p->prev_cam_sector[2]) * 1000.0;
        if (dsx != 0.0 || dsy != 0.0 || dsz != 0.0) {
            for (int row = 0; row < 4; ++row) {
                double c3 = (double)ext->prev_vp_from_curr_cam[12 + row]
                          + dsx * (double)ext->prev_vp_from_curr_cam[0 + row]
                          + dsy * (double)ext->prev_vp_from_curr_cam[4 + row]
                          + dsz * (double)ext->prev_vp_from_curr_cam[8 + row];
                ext->prev_vp_from_curr_cam[12 + row] = (float)c3;
            }
        }
    } else {
        memcpy(ext->prev_vp_from_curr_cam, cam->view_proj, sizeof(ext->prev_vp_from_curr_cam));
    }

    memcpy(p->prev_unjit_vp, cam->view_proj, sizeof(p->prev_unjit_vp));
    p->prev_cam_sector[0] = cam->cam_sector_km[0];
    p->prev_cam_sector[1] = cam->cam_sector_km[1];
    p->prev_cam_sector[2] = cam->cam_sector_km[2];
    p->prev_cam_valid     = 1u;

    const uint32_t taa_active = malphas_vk_taa_is_ready(r);
    float jx = 0.0f;
    float jy = 0.0f;
    if (taa_active && vp_w > 0u && vp_h > 0u) {
        const uint32_t hidx = (uint32_t)(frame_index & 15ULL) + 1u;
        jx = (halton_seq(hidx, 2u) - 0.5f) * (2.0f / (float)vp_w);
        jy = (halton_seq(hidx, 3u) - 0.5f) * (2.0f / (float)vp_h);
        /* Exact Vulkan clip-space sub-pixel translation: row0 += jx*row3, row1 += jy*row3 */
        for (int col = 0; col < 4; ++col) {
            cam->view_proj[col * 4 + 0] += jx * cam->view_proj[col * 4 + 3];
            cam->view_proj[col * 4 + 1] += jy * cam->view_proj[col * 4 + 3];
        }
        memcpy(camera_96b, cam->view_proj, sizeof(cam->view_proj));
    }
    ext->jitter_ndc[0]      = jx;
    ext->jitter_ndc[1]      = jy;
    ext->prev_jitter_ndc[0] = p->prev_jitter_ndc[0];
    ext->prev_jitter_ndc[1] = p->prev_jitter_ndc[1];
    p->prev_jitter_ndc[0]   = jx;
    p->prev_jitter_ndc[1]   = jy;

    const uint32_t curr_slot = (uint32_t)(frame_index & 1ULL);
    const uint32_t prev_slot = curr_slot ^ 1u;
    ext->swap_is_srgb       = r->swap_is_srgb;
    ext->emissive_tri_count = malphas_vk_sirius_emissive_count(r);
    ext->hdr_tex_slot       = taa_active ? malphas_vk_taa_out_slot(r, frame_index) : p->hdr_tex_slot;
    ext->motion_tex_slot    = p->motion_tex_slot;
    ext->spec_tex_slot      = malphas_vk_spec_tex_slot(r);
    ext->vol_tex_slot       = malphas_vk_taa_vol_slot(r, frame_index);
    ext->bloom_tex_slot     = malphas_vk_taa_bloom_slot(r);
    ext->bda_half_gbuf_curr = p->buf_half_gbuf[curr_slot].bda;
    /* Keep prev history address valid on frame 0 (zero-filled before compute) so Lavapipe SIMD cannot fault on 0x0. */
    ext->bda_half_gbuf_prev = p->buf_half_gbuf[prev_slot].bda;
    ext->bda_shadow_ao_hist = malphas_vk_spec_shadow_hist_bda(r, frame_index);
    ext->bda_shadow_ao_scratch = malphas_vk_spec_shadow_out_bda(r);
    ext->bda_solid_nodes    = r->pak_insts_seeded >= r->pak_inst_count ? r->buf_solid_nodes.bda : 0ULL;
    ext->bda_emissive_tris  = malphas_vk_sirius_emissive_bda(r);
    /* A null history makes tonemap_post use only the camera header's exp2(-EV100). */
    ext->bda_auto_exposure  = r->exposure.fixed ? 0ULL : malphas_vk_taa_exposure_bda(r);
    ext->half_w             = p->half_w;
    ext->half_h             = p->half_h;
    ext->pad[0]             = malphas_vk_ibl_tex_slot(r);
    ext->pad[1]             = malphas_vk_ibl_mip_count(r);
    ext->flags              = (p->lut_bank.hdr.flags != 0u) ? 1u : 0u;
    LutBankHeaderGPU bank = p->lut_bank.hdr;
    bank.bda_voxel_grid = malphas_vk_swarm_follow_grid(r, cam->cam_local_m);
    memcpy((uint8_t*)ext + sizeof(FrameExt320GPU), &bank, sizeof(bank));
    return p->buf_frame_ext[fi].bda;
}

void malphas_vk_post_record_motion(
    MalphasVkRenderer* r,
    void*              cb_ptr,
    const void*        pc_128,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || !r->post || !r->post->motion_pipe || !r->post->motion_view || !cb_ptr || !pc_128) return;
    struct MalphasVkPost* p = r->post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;

    VkRenderingAttachmentInfo mot_att;
    memset(&mot_att, 0, sizeof(mot_att));
    mot_att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    mot_att.imageView   = p->motion_view;
    mot_att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    mot_att.loadOp      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    mot_att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea.extent.width  = r->width;
    ri.renderArea.extent.height = r->height;
    ri.layerCount               = 1u;
    ri.colorAttachmentCount     = 1u;
    ri.pColorAttachments        = &mot_att;

    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_3d   = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->motion_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->motion_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, p->motion_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, pc_128);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);
    r->cmd_end_rendering(cb);
}

void malphas_vk_post_record_half_gbuf(
    MalphasVkRenderer* r,
    void*              cb_ptr,
    const void*        pc_128
) {
    if (!r || !r->post || !cb_ptr || !pc_128) return;
    struct MalphasVkPost* p = r->post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;

    if (!p->gbuf_cleared && p->buf_half_gbuf[0].buf && p->buf_half_gbuf[1].buf) {
        r->cmd_fill_buffer(cb, p->buf_half_gbuf[0].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, p->buf_half_gbuf[1].buf, 0ULL, VK_WHOLE_SIZE, 0u);
        VkMemoryBarrier2 mb = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep);
    }

    if (p->half_gbuf_pipe && p->half_w > 0u && p->half_h > 0u) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, p->half_gbuf_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, p->half_gbuf_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, p->half_gbuf_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, pc_128);
        r->cmd_dispatch(cb, (p->half_w + 7u) / 8u, (p->half_h + 7u) / 8u, 1u);
        p->gbuf_cleared = 1u;
    }
}

void malphas_vk_post_record_tonemap(
    MalphasVkRenderer* r,
    void*              cb_ptr,
    uint32_t           img_idx,
    const void*        pc_128,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || !r->post || !r->post->tonemap_pipe || !cb_ptr || !pc_128) return;
    struct MalphasVkPost* p = r->post;
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;

    VkRenderingAttachmentInfo sw_att;
    memset(&sw_att, 0, sizeof(sw_att));
    sw_att.sType                       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    sw_att.imageView                   = r->swap_views[img_idx];
    sw_att.imageLayout                 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    sw_att.loadOp                      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    sw_att.storeOp                     = VK_ATTACHMENT_STORE_OP_STORE;
    sw_att.clearValue.color.float32[0] = r->outdoor_sky ? 0.56f : 0.043f;
    sw_att.clearValue.color.float32[1] = r->outdoor_sky ? 0.74f : 0.047f;
    sw_att.clearValue.color.float32[2] = r->outdoor_sky ? 0.93f : 0.063f;
    sw_att.clearValue.color.float32[3] = 1.00f;

    VkRenderingInfo ri;
    memset(&ri, 0, sizeof(ri));
    ri.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri.renderArea.extent.width  = r->width;
    ri.renderArea.extent.height = r->height;
    ri.layerCount               = 1u;
    ri.colorAttachmentCount     = 1u;
    ri.pColorAttachments        = &sw_att;

    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_3d   = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    r->cmd_begin_rendering(cb, &ri);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->tonemap_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->tonemap_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, p->tonemap_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, pc_128);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);
    r->cmd_end_rendering(cb);
}

#else

typedef int malphas_vk_post_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
