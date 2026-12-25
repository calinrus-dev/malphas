#ifndef MALPHAS_VK_SIRIUS_SCREEN_H
#define MALPHAS_VK_SIRIUS_SCREEN_H

/* Internal half-resolution reservoir, moment and GI image lifetime included only by pal/vk_sirius.c. */

void malphas_vk_sirius_destroy_screen(MalphasVkRenderer* r) {
    if (!r || !r->sirius || !r->device) return;
    struct MalphasVkSirius* s = r->sirius;
    for (uint32_t k = 0u; k < 2u; ++k) {
        if (s->gi_storage_slot[k] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, s->gi_storage_slot[k]);
            s->gi_storage_slot[k] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (s->gi_view[k]) { r->destroy_image_view(r->device, s->gi_view[k], NULL); s->gi_view[k] = 0; }
        if (s->gi_img[k])  { r->destroy_image(r->device, s->gi_img[k], NULL); s->gi_img[k] = 0; }
        if (s->gi_alloc[k].size > 0ULL) {
            malphas_vram_free(&r->vram, &s->gi_alloc[k]);
            memset(&s->gi_alloc[k], 0, sizeof(s->gi_alloc[k]));
        }
        malphas_vk_destroy_bda_buffer(r, &s->buf_reservoirs[k]);
        malphas_vk_destroy_bda_buffer(r, &s->buf_moments[k]);
    }
    if (s->gi_sampled_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, s->gi_sampled_slot);
        s->gi_sampled_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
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
    const VkDeviceSize mom_bytes = (VkDeviceSize)hw * (VkDeviceSize)hh * 8ULL;

    for (uint32_t k = 0u; k < 2u; ++k) {
        if (malphas_vk_create_bda_buffer_ex(r, res_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_reservoirs[k]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, mom_bytes, ssbo_clr, dev_local, dev_local, 0u, &s->buf_moments[k]) != 0) {
            malphas_vk_sirius_destroy_screen(r);
            return -3;
        }
        const VkFlags img_usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
        if (malphas_vk_create_image_2d(
                r, hw, hh, VK_FORMAT_R16G16B16A16_SFLOAT, img_usage, VK_IMAGE_ASPECT_COLOR_BIT,
                &s->gi_img[k], &s->gi_alloc[k], &s->gi_view[k]) != 0) {
            malphas_vk_sirius_destroy_screen(r);
            return -4;
        }
        s->gi_storage_slot[k] = malphas_vk_bindless_register_storage_image(r, s->gi_view[k]);
        if (s->gi_storage_slot[k] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_sirius_destroy_screen(r);
            return -5;
        }
    }

    s->gi_sampled_slot = malphas_vk_bindless_register_texture(r, s->gi_view[0], VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (s->gi_sampled_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_sirius_destroy_screen(r);
        return -5;
    }
    s->half_w = hw;
    s->half_h = hh;
    s->gi_initialized = 0u;
    return 0;
}

#endif /* MALPHAS_VK_SIRIUS_SCREEN_H */
