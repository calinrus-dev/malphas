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

#endif /* !_WIN32 && !__APPLE__ && !__ANDROID__ && !MALPHAS_RG_STANDALONE */
