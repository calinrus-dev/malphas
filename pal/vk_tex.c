#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_tex.h"
#include <stdio.h>
#include <string.h>

/* =========================================================================
 * Part 1: Pure C11 MTEX0001 Mipmapped Texture Parser (Cross-Platform)
 * ========================================================================= */

int32_t malphas_mtex_parse(const uint8_t* data, size_t size, MalphasMtexView* out) {
    if (!data || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (size < sizeof(MtexHeaderC)) return -4;

    MtexHeaderC h;
    memcpy(&h, data, sizeof(h));
    if (h.magic != MALPHAS_MTEX_MAGIC_U64) return -2;
    if (h.version != MALPHAS_ASSET_VERSION_U32) return -3;
    if (h.width == 0u || h.height == 0u || h.width > MALPHAS_MTEX_MAX_DIM || h.height > MALPHAS_MTEX_MAX_DIM) return -5;
    if (h.mip_count == 0u || h.mip_count > MALPHAS_MTEX_MAX_MIPS) return -5;
    if (h.format != MALPHAS_MTEX_FMT_RGBA8_SRGB && h.format != MALPHAS_MTEX_FMT_RGBA8_UNORM) return -6;

    uint64_t off = 0ULL;
    uint32_t mw = h.width;
    uint32_t mh = h.height;
    for (uint32_t m = 0u; m < h.mip_count; ++m) {
        out->mip_offsets[m] = off;
        out->mip_widths[m]  = mw;
        out->mip_heights[m] = mh;
        off += (uint64_t)mw * (uint64_t)mh * 4ULL;
        mw = mw > 1u ? (mw >> 1u) : 1u;
        mh = mh > 1u ? (mh >> 1u) : 1u;
    }

    if (h.data_size < off || sizeof(MtexHeaderC) + (size_t)off > size) return -4;
    out->header   = h;
    out->mip_data = data + sizeof(MtexHeaderC);
    return 0;
}

/* =========================================================================
 * Part 2: Vulkan 1.3 TLSF Mipmapped Upload + Global Bindless Registration
 * ========================================================================= */

#if !defined(_WIN32) && !defined(__APPLE__) && !defined(__ANDROID__) && !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"

void malphas_vk_tex_destroy_all(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    for (uint32_t i = 0u; i < r->pbr_tex_count; ++i) {
        if (r->pbr_tex_slots[i] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_texture(r, r->pbr_tex_slots[i]);
            r->pbr_tex_slots[i] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (r->pbr_tex_views[i]) {
            r->destroy_image_view(r->device, r->pbr_tex_views[i], NULL);
            r->pbr_tex_views[i] = 0;
        }
        if (r->pbr_tex_images[i]) {
            r->destroy_image(r->device, r->pbr_tex_images[i], NULL);
            r->pbr_tex_images[i] = 0;
        }
        if (r->pbr_tex_allocs[i].size > 0ULL) {
            malphas_vram_free(&r->vram, &r->pbr_tex_allocs[i]);
            memset(&r->pbr_tex_allocs[i], 0, sizeof(r->pbr_tex_allocs[i]));
        }
    }
    r->pbr_tex_count = 0u;
}

static uint32_t upload_single_mtex(MalphasVkRenderer* r, const MalphasMtexView* tv) {
    if (!r || !tv || r->pbr_tex_count >= MALPHAS_MAX_PBR_TEXTURES) return MALPHAS_BINDLESS_INVALID_SLOT;

    const int32_t vk_fmt = (tv->header.format == MALPHAS_MTEX_FMT_RGBA8_SRGB)
        ? VK_FORMAT_R8G8B8A8_SRGB : VK_FORMAT_R8G8B8A8_UNORM;
    const VkFlags usage  = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;

    VkImage          img   = 0;
    MalphasVramAlloc alloc;
    memset(&alloc, 0, sizeof(alloc));
    VkImageView      view  = 0;

    if (malphas_vk_create_image_2d_mips(
            r, tv->header.width, tv->header.height, tv->header.mip_count,
            vk_fmt, usage, VK_IMAGE_ASPECT_COLOR_BIT, &img, &alloc, &view) != 0) {
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }

    BdaBuffer staging;
    memset(&staging, 0, sizeof(staging));
    const VkFlags host_vis = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    if (malphas_vk_create_bda_buffer_ex(
            r, tv->header.data_size, VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
            host_vis, host_vis, 1u, &staging) != 0) {
        r->destroy_image_view(r->device, view, NULL);
        r->destroy_image(r->device, img, NULL);
        malphas_vram_free(&r->vram, &alloc);
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }
    memcpy(staging.mapped, tv->mip_data, (size_t)tv->header.data_size);

    /* One-shot synchronous upload using frame slot 0 command buffer (called only on pool load) */
    VkCommandBuffer cb = r->cmd_buf[0];
    if (r->device_wait_idle) r->device_wait_idle(r->device);
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->begin_cmd_buf(cb, &cbbi);

    VkImageMemoryBarrier2 b;
    malphas_vk_fill_image_barrier2(
        &b, img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
    );
    b.subresourceRange.levelCount = tv->header.mip_count;
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b };
    r->cmd_barrier2(cb, &dep);

    VkBufferImageCopy copies[MALPHAS_MTEX_MAX_MIPS];
    memset(copies, 0, sizeof(copies));
    for (uint32_t m = 0u; m < tv->header.mip_count; ++m) {
        copies[m].bufferOffset                    = tv->mip_offsets[m];
        copies[m].imageSubresource.aspectMask     = VK_IMAGE_ASPECT_COLOR_BIT;
        copies[m].imageSubresource.mipLevel       = m;
        copies[m].imageSubresource.layerCount     = 1u;
        copies[m].imageExtent.width               = tv->mip_widths[m];
        copies[m].imageExtent.height              = tv->mip_heights[m];
        copies[m].imageExtent.depth               = 1u;
    }
    r->cmd_copy_buf_to_img(cb, staging.buf, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, tv->header.mip_count, copies);

    malphas_vk_fill_image_barrier2(
        &b, img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    b.subresourceRange.levelCount = tv->header.mip_count;
    r->cmd_barrier2(cb, &dep);
    r->end_cmd_buf(cb);

    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType              = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1u;
    si.pCommandBuffers    = &cb;
    r->queue_submit(r->queue, 1u, &si, 0);
    r->device_wait_idle(r->device);
    malphas_vk_destroy_bda_buffer(r, &staging);

    const uint32_t slot = malphas_vk_bindless_register_texture(r, view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        r->destroy_image_view(r->device, view, NULL);
        r->destroy_image(r->device, img, NULL);
        malphas_vram_free(&r->vram, &alloc);
        return MALPHAS_BINDLESS_INVALID_SLOT;
    }

    const uint32_t idx = r->pbr_tex_count++;
    r->pbr_tex_images[idx] = img;
    r->pbr_tex_allocs[idx] = alloc;
    r->pbr_tex_views[idx]  = view;
    r->pbr_tex_slots[idx]  = slot;
    return slot;
}

int32_t malphas_vk_tex_load_from_mpak(
    MalphasVkRenderer*    r,
    const MalphasMpakView* mpak,
    uint32_t              material_count,
    GpuMaterialTexInfo16* out_tex_info
) {
    if (!out_tex_info) return -1;
    for (uint32_t i = 0u; i < MALPHAS_MAX_GPU_MATERIALS; ++i) {
        out_tex_info[i].albedo_slot  = MALPHAS_BINDLESS_INVALID_SLOT;
        out_tex_info[i].nrm_arm_slot = MALPHAS_BINDLESS_INVALID_SLOT;
        out_tex_info[i].uv_scale     = 2.0f;
        out_tex_info[i].flags        = 0u;
    }
    if (!r || !mpak || !r->device) return 0;

    malphas_vk_tex_destroy_all(r);
    uint32_t loaded_cnt = 0u;
    const uint32_t n = material_count < MALPHAS_MAX_GPU_MATERIALS ? material_count : MALPHAS_MAX_GPU_MATERIALS;
    for (uint32_t m = 0u; m < n; ++m) {
        char path[64];
        MalphasMpakSlice sl;
        MalphasMtexView  tv;

        snprintf(path, sizeof(path), "tex/%u_albedo.mtex", m);
        if (malphas_mpak_find_path(mpak, path, &sl) == 0 &&
            malphas_mtex_parse(sl.data, (size_t)sl.size, &tv) == 0) {
            uint32_t slot = upload_single_mtex(r, &tv);
            if (slot != MALPHAS_BINDLESS_INVALID_SLOT) {
                out_tex_info[m].albedo_slot = slot;
                out_tex_info[m].uv_scale    = (tv.header.flags & 1u) ? 2.0f : 1.0f;
                out_tex_info[m].flags |= 1u;
                loaded_cnt++;
            }
        }

        snprintf(path, sizeof(path), "tex/%u_nrm_arm.mtex", m);
        if (malphas_mpak_find_path(mpak, path, &sl) == 0 &&
            malphas_mtex_parse(sl.data, (size_t)sl.size, &tv) == 0) {
            uint32_t slot = upload_single_mtex(r, &tv);
            if (slot != MALPHAS_BINDLESS_INVALID_SLOT) {
                out_tex_info[m].nrm_arm_slot = slot;
                if ((out_tex_info[m].flags & 1u) == 0u) {
                    out_tex_info[m].uv_scale = (tv.header.flags & 1u) ? 2.0f : 1.0f;
                }
                out_tex_info[m].flags |= 2u;
                loaded_cnt++;
            }
        }
    }
    if (n >= 6u) {
        for (uint32_t m = n; m < MALPHAS_MAX_GPU_MATERIALS; ++m) {
            out_tex_info[m] = out_tex_info[m % n];
        }
    }
    if (loaded_cnt > 0u) {
        fprintf(stderr, "BINDLESS PBR | uploaded %u mipmapped .mtex textures across %u materials\n", loaded_cnt, n);
    }
    return (int32_t)loaded_cnt;
}

typedef struct UiBlurPushGPU {
    uint32_t src_slot;
    uint32_t dst_slot;
    uint32_t width;
    uint32_t height;
    float    radius_px;
    uint32_t pad0;
} UiBlurPushGPU;
MALPHAS_STATIC_ASSERT(sizeof(UiBlurPushGPU) == 24, "UiBlurPushGPU must be 24 bytes");

void malphas_vk_ui_backdrop_destroy(struct MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->ui_blur_src_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_src_view) {
        malphas_vk_bindless_free_texture(r, r->ui_blur_src_slot);
    }
    if (r->ui_blur_dst_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_dst_view) {
        malphas_vk_bindless_free_texture(r, r->ui_blur_dst_tex_slot);
    }
    if (r->ui_blur_dst_img_slot != MALPHAS_BINDLESS_INVALID_SLOT && r->ui_blur_dst_view) {
        malphas_vk_bindless_free_storage_image(r, r->ui_blur_dst_img_slot);
    }
    r->ui_blur_src_slot     = MALPHAS_BINDLESS_INVALID_SLOT;
    r->ui_blur_dst_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    r->ui_blur_dst_img_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    if (r->ui_blur_src_view) { r->destroy_image_view(r->device, r->ui_blur_src_view, NULL); r->ui_blur_src_view = 0; }
    if (r->ui_blur_src_img)  { r->destroy_image(r->device, r->ui_blur_src_img, NULL); r->ui_blur_src_img = 0; }
    malphas_vram_free(&r->vram, &r->ui_blur_src_alloc);
    if (r->ui_blur_dst_view) { r->destroy_image_view(r->device, r->ui_blur_dst_view, NULL); r->ui_blur_dst_view = 0; }
    if (r->ui_blur_dst_img)  { r->destroy_image(r->device, r->ui_blur_dst_img, NULL); r->ui_blur_dst_img = 0; }
    malphas_vram_free(&r->vram, &r->ui_blur_dst_alloc);
    r->ui_blur_w = 0u;
    r->ui_blur_h = 0u;
}

int32_t malphas_vk_ui_backdrop_create(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) {
    if (!r || fb_w == 0u || fb_h == 0u) return -1;
    malphas_vk_ui_backdrop_destroy(r);
    uint32_t bw = fb_w / 4u; if (bw < 64u) bw = 64u;
    uint32_t bh = fb_h / 4u; if (bh < 64u) bh = 64u;
    if (malphas_vk_create_image_2d(
            r, bw, bh, VK_FORMAT_R8G8B8A8_UNORM,
            VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->ui_blur_src_img, &r->ui_blur_src_alloc, &r->ui_blur_src_view) != 0) {
        return -1;
    }
    if (malphas_vk_create_image_2d(
            r, bw, bh, VK_FORMAT_R8G8B8A8_UNORM,
            VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->ui_blur_dst_img, &r->ui_blur_dst_alloc, &r->ui_blur_dst_view) != 0) {
        malphas_vk_ui_backdrop_destroy(r);
        return -2;
    }
    r->ui_blur_src_slot     = malphas_vk_bindless_register_texture(r, r->ui_blur_src_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    r->ui_blur_dst_tex_slot = malphas_vk_bindless_register_texture(r, r->ui_blur_dst_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    r->ui_blur_dst_img_slot = malphas_vk_bindless_register_storage_image(r, r->ui_blur_dst_view);
    if (r->ui_blur_src_slot == MALPHAS_BINDLESS_INVALID_SLOT ||
        r->ui_blur_dst_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT ||
        r->ui_blur_dst_img_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_ui_backdrop_destroy(r);
        return -3;
    }
    r->ui_blur_w = bw;
    r->ui_blur_h = bh;
    return 0;
}

uint32_t malphas_vk_ui_backdrop_record(struct MalphasVkRenderer* r, void* cb_ptr, uint64_t swap_image) {
    VkCommandBuffer cb = (VkCommandBuffer)cb_ptr;
    if (!r || !cb || !swap_image || !r->swap_can_transfer_src || !r->cmd_blit_img ||
        !r->ui_blur_pipe || !r->ui_blur_src_img || !r->ui_blur_dst_img ||
        r->ui_blur_w == 0u || r->ui_blur_h == 0u) {
        return UINT32_MAX;
    }

    VkImageMemoryBarrier2 b0[2];
    malphas_vk_fill_image_barrier2(
        &b0[0], (VkImage)swap_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
        VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b0[1], r->ui_blur_src_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
    );
    VkDependencyInfo d0 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 2u, b0 };
    r->cmd_barrier2(cb, &d0);

    VkImageBlit bl;
    memset(&bl, 0, sizeof(bl));
    bl.srcSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    bl.srcSubresource.layerCount = 1u;
    bl.srcOffsets[1].x = (int32_t)r->width;
    bl.srcOffsets[1].y = (int32_t)r->height;
    bl.srcOffsets[1].z = 1;
    bl.dstSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    bl.dstSubresource.layerCount = 1u;
    bl.dstOffsets[1].x = (int32_t)r->ui_blur_w;
    bl.dstOffsets[1].y = (int32_t)r->ui_blur_h;
    bl.dstOffsets[1].z = 1;
    r->cmd_blit_img(cb, (VkImage)swap_image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                    r->ui_blur_src_img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &bl, VK_FILTER_LINEAR);

    VkImageMemoryBarrier2 b1[3];
    malphas_vk_fill_image_barrier2(
        &b1[0], (VkImage)swap_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b1[1], r->ui_blur_src_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b1[2], r->ui_blur_dst_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL
    );
    VkDependencyInfo d1 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 3u, b1 };
    r->cmd_barrier2(cb, &d1);

    UiBlurPushGPU bpc = { r->ui_blur_src_slot, r->ui_blur_dst_img_slot, r->ui_blur_w, r->ui_blur_h, 2.2f, 0u };
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->ui_blur_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->ui_blur_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->ui_blur_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(bpc), &bpc);
    r->cmd_dispatch(cb, (r->ui_blur_w + 7u) / 8u, (r->ui_blur_h + 7u) / 8u, 1u);

    VkImageMemoryBarrier2 b2;
    malphas_vk_fill_image_barrier2(
        &b2, r->ui_blur_dst_img, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    VkDependencyInfo d2 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b2 };
    r->cmd_barrier2(cb, &d2);
    return r->ui_blur_dst_tex_slot;
}

#else

int32_t malphas_vk_tex_load_from_mpak(
    struct MalphasVkRenderer* r,
    const MalphasMpakView*    mpak,
    uint32_t                  material_count,
    GpuMaterialTexInfo16*     out_tex_info
) {
    (void)r; (void)mpak; (void)material_count;
    if (out_tex_info) {
        for (uint32_t i = 0u; i < MALPHAS_MAX_GPU_MATERIALS; ++i) {
            out_tex_info[i].albedo_slot  = UINT32_MAX;
            out_tex_info[i].nrm_arm_slot = UINT32_MAX;
            out_tex_info[i].uv_scale     = 2.0f;
            out_tex_info[i].flags        = 0u;
        }
    }
    return 0;
}

void malphas_vk_tex_destroy_all(struct MalphasVkRenderer* r) { (void)r; }
int32_t  malphas_vk_ui_backdrop_create(struct MalphasVkRenderer* r, uint32_t fb_w, uint32_t fb_h) { (void)r; (void)fb_w; (void)fb_h; return 0; }
void     malphas_vk_ui_backdrop_destroy(struct MalphasVkRenderer* r) { (void)r; }
uint32_t malphas_vk_ui_backdrop_record(struct MalphasVkRenderer* r, void* cb_ptr, uint64_t swap_image) { (void)r; (void)cb_ptr; (void)swap_image; return UINT32_MAX; }

#endif /* !_WIN32 && !__APPLE__ && !__ANDROID__ && !MALPHAS_RG_STANDALONE */
