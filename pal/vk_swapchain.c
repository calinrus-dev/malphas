#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int32_t malphas_vk_create_image_2d_mips(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, uint32_t mips, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    *out_img  = 0;
    *out_view = 0;
    memset(out_alloc, 0, sizeof(*out_alloc));
    if (mips == 0u) mips = 1u;

    VkImageCreateInfo ici;
    memset(&ici, 0, sizeof(ici));
    ici.sType         = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ici.imageType     = VK_IMAGE_TYPE_2D;
    ici.format        = fmt;
    ici.extent.width  = w;
    ici.extent.height = h;
    ici.extent.depth  = 1u;
    ici.mipLevels     = mips;
    ici.arrayLayers   = 1u;
    ici.samples       = VK_SAMPLE_COUNT_1_BIT;
    ici.tiling        = VK_IMAGE_TILING_OPTIMAL;
    ici.usage         = usage;
    ici.sharingMode   = VK_SHARING_MODE_EXCLUSIVE;
    ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (r->create_image(r->device, &ici, NULL, out_img) != VK_SUCCESS) return -1;

    VkMemoryRequirements req;
    r->get_img_mem_req(r->device, *out_img, &req);
    uint32_t mtype = malphas_vk_find_mem_type(&r->mem_props, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (mtype == UINT32_MAX) mtype = malphas_vk_find_mem_type(&r->mem_props, req.memoryTypeBits, 0u);
    if (mtype == UINT32_MAX) { r->destroy_image(r->device, *out_img, NULL); *out_img = 0; return -2; }

    if (malphas_vram_alloc(&r->vram, mtype, MALPHAS_VRAM_CLASS_OPTIMAL, req.size, req.alignment, 0u, out_alloc) != 0) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        return -3;
    }
    if (r->bind_img_mem(r->device, *out_img, (VkDeviceMemory)out_alloc->device_memory, out_alloc->offset) != VK_SUCCESS) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        malphas_vram_free(&r->vram, out_alloc);
        return -4;
    }

    VkImageViewCreateInfo vci;
    memset(&vci, 0, sizeof(vci));
    vci.sType                       = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    vci.image                       = *out_img;
    vci.viewType                    = VK_IMAGE_VIEW_TYPE_2D;
    vci.format                      = fmt;
    vci.subresourceRange.aspectMask = aspect;
    vci.subresourceRange.levelCount = mips;
    vci.subresourceRange.layerCount = 1u;
    if (r->create_image_view(r->device, &vci, NULL, out_view) != VK_SUCCESS) {
        r->destroy_image(r->device, *out_img, NULL); *out_img = 0;
        malphas_vram_free(&r->vram, out_alloc);
        return -5;
    }
    return 0;
}

int32_t malphas_vk_create_image_2d(
    MalphasVkRenderer* r, uint32_t w, uint32_t h, int32_t fmt, VkFlags usage, VkFlags aspect,
    VkImage* out_img, MalphasVramAlloc* out_alloc, VkImageView* out_view
) {
    return malphas_vk_create_image_2d_mips(r, w, h, 1u, fmt, usage, aspect, out_img, out_alloc, out_view);
}

void malphas_vk_destroy_swapchain_resources(MalphasVkRenderer* r) {
    malphas_vk_taa_destroy_screen(r);
    malphas_vk_spec_destroy_screen(r);
    malphas_vk_post_destroy_screen(r);
    malphas_vk_sirius_destroy_screen(r);
    malphas_vk_ui_backdrop_destroy(r);
    malphas_vk_hiz_destroy(r);
    if (r->depth_bindless_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, r->depth_bindless_slot);
        r->depth_bindless_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    if (r->vis_view)    { r->destroy_image_view(r->device, r->vis_view, NULL); r->vis_view = 0; }
    if (r->vis_image)   { r->destroy_image(r->device, r->vis_image, NULL); r->vis_image = 0; }
    malphas_vram_free(&r->vram, &r->vis_alloc);
    if (r->depth_view)  { r->destroy_image_view(r->device, r->depth_view, NULL); r->depth_view = 0; }
    if (r->depth_image) { r->destroy_image(r->device, r->depth_image, NULL); r->depth_image = 0; }
    malphas_vram_free(&r->vram, &r->depth_alloc);
    for (uint32_t i = 0; i < MAX_SWAPCHAIN_IMAGES; ++i) {
        if (r->sem_render[i]) { r->destroy_semaphore(r->device, r->sem_render[i], NULL); r->sem_render[i] = 0; }
        if (r->swap_views[i]) { r->destroy_image_view(r->device, r->swap_views[i], NULL); r->swap_views[i] = 0; }
        if (r->headless && r->swap_images[i]) {
            r->destroy_image(r->device, r->swap_images[i], NULL);
            r->swap_images[i] = 0;
            malphas_vram_free(&r->vram, &r->swap_allocs[i]);
        }
    }
    r->swap_count = 0u;
    if (r->swapchain) { r->destroy_swapchain(r->device, r->swapchain, NULL); r->swapchain = 0; }
}

static int32_t create_swapchain_resources(MalphasVkRenderer* r, uint32_t req_w, uint32_t req_h) {
    uint32_t w = req_w > 0u ? req_w : 1920u;
    uint32_t h = req_h > 0u ? req_h : 1080u;
    if (r->headless) {
        r->swap_format = VK_FORMAT_B8G8R8A8_UNORM; r->swap_is_srgb = 0u; r->width = w; r->height = h;
        r->swap_can_transfer_src = 1u; r->swap_count = FRAMES_IN_FLIGHT;
        const VkFlags u = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
            if (malphas_vk_create_image_2d(
                    r, w, h, r->swap_format, u, VK_IMAGE_ASPECT_COLOR_BIT,
                    &r->swap_images[i], &r->swap_allocs[i], &r->swap_views[i]) != 0) {
                return -3;
            }
        }
    } else {
        VkSurfaceCapabilitiesKHR caps;
        if (r->get_surf_caps(r->phys, r->surface, &caps) != VK_SUCCESS) return -1;
        uint32_t fmt_count = 0u;
        if (r->get_surf_fmts(r->phys, r->surface, &fmt_count, NULL) != VK_SUCCESS || fmt_count == 0u) return -2;
        VkSurfaceFormatKHR fmts[32];
        if (fmt_count > 32u) fmt_count = 32u;
        r->get_surf_fmts(r->phys, r->surface, &fmt_count, fmts);
        VkSurfaceFormatKHR chosen = fmts[0];
        for (uint32_t i = 0; i < fmt_count; ++i) {
            if (fmts[i].format == VK_FORMAT_B8G8R8A8_UNORM || fmts[i].format == VK_FORMAT_R8G8B8A8_UNORM) {
                chosen = fmts[i]; break;
            }
        }
        r->swap_format  = chosen.format;
        r->swap_is_srgb = (chosen.format == VK_FORMAT_R8G8B8A8_SRGB || chosen.format == VK_FORMAT_B8G8R8A8_SRGB) ? 1u : 0u;
        w = (caps.currentExtent.width != 0xFFFFFFFFu) ? caps.currentExtent.width : req_w;
        h = (caps.currentExtent.height != 0xFFFFFFFFu) ? caps.currentExtent.height : req_h;
        if (w < caps.minImageExtent.width)  w = caps.minImageExtent.width;
        if (h < caps.minImageExtent.height) h = caps.minImageExtent.height;
        if (w > caps.maxImageExtent.width)  w = caps.maxImageExtent.width;
        if (h > caps.maxImageExtent.height) h = caps.maxImageExtent.height;
        if (w == 0u) w = 1u;
        if (h == 0u) h = 1u;
        r->width = w; r->height = h;
        uint32_t img_count = caps.minImageCount + 1u;
        if (caps.maxImageCount > 0u && img_count > caps.maxImageCount) img_count = caps.maxImageCount;
        if (img_count > MAX_SWAPCHAIN_IMAGES) img_count = MAX_SWAPCHAIN_IMAGES;
        r->swap_can_transfer_src = (caps.supportedUsageFlags & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) ? 1u : 0u;
        VkFlags swap_usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | (r->swap_can_transfer_src ? VK_IMAGE_USAGE_TRANSFER_SRC_BIT : 0u);
        VkSwapchainCreateInfoKHR sci;
        memset(&sci, 0, sizeof(sci));
        sci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR; sci.surface = r->surface;
        sci.minImageCount = img_count; sci.imageFormat = chosen.format; sci.imageColorSpace = chosen.colorSpace;
        sci.imageExtent.width = w; sci.imageExtent.height = h; sci.imageArrayLayers = 1u;
        sci.imageUsage = swap_usage; sci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
        /* The frame is not drawn rotated, so on a turned screen the compositor has to rotate it. */
        sci.preTransform = (caps.supportedTransforms & VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR)
            ? VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR : caps.currentTransform;
        r->swap_rotated = sci.preTransform != caps.currentTransform;
        sci.compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
        sci.presentMode = VK_PRESENT_MODE_FIFO_KHR; sci.clipped = VK_TRUE;
        if (r->create_swapchain(r->device, &sci, NULL, &r->swapchain) != VK_SUCCESS) return -3;
        uint32_t sc_count = MAX_SWAPCHAIN_IMAGES;
        if (r->get_swap_images(r->device, r->swapchain, &sc_count, r->swap_images) != VK_SUCCESS) return -4;
        r->swap_count = sc_count;
        VkSemaphoreCreateInfo smi = { VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, NULL, 0u, 0u };
        for (uint32_t i = 0; i < sc_count; ++i) {
            VkImageViewCreateInfo vci;
            memset(&vci, 0, sizeof(vci));
            vci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO; vci.image = r->swap_images[i];
            vci.viewType = VK_IMAGE_VIEW_TYPE_2D; vci.format = chosen.format;
            vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
            vci.subresourceRange.levelCount = 1u; vci.subresourceRange.layerCount = 1u;
            if (r->create_image_view(r->device, &vci, NULL, &r->swap_views[i]) != VK_SUCCESS) return -5;
            if (r->create_semaphore(r->device, &smi, NULL, &r->sem_render[i]) != VK_SUCCESS) return -5;
        }
    }

    if (malphas_vk_create_image_2d(
            r, w, h, VK_FORMAT_R32G32_UINT,
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->vis_image, &r->vis_alloc, &r->vis_view) != 0) {
        return -6;
    }
    if (malphas_vk_create_image_2d(
            r, w, h, VK_FORMAT_D32_SFLOAT,
            VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_IMAGE_ASPECT_DEPTH_BIT,
            &r->depth_image, &r->depth_alloc, &r->depth_view) != 0) {
        return -7;
    }
    r->depth_bindless_slot = malphas_vk_bindless_register_texture(
        r, r->depth_view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    if (malphas_vk_hiz_create(r, w, h) != 0) return -8;
    (void)malphas_vk_ui_backdrop_create(r, w, h);
    (void)malphas_vk_sirius_resize(r, w, h);
    (void)malphas_vk_post_resize(r, w, h);
    (void)malphas_vk_spec_resize(r, w, h);
    (void)malphas_vk_taa_resize(r, w, h);

    /* Update single global descriptor binding 0 = g_vis_buffer */
    VkDescriptorImageInfo dii;
    memset(&dii, 0, sizeof(dii));
    dii.imageView   = r->vis_view;
    dii.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkWriteDescriptorSet wds;
    memset(&wds, 0, sizeof(wds));
    wds.sType           = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    wds.dstSet          = r->desc_set;
    wds.dstBinding      = 0u;
    wds.descriptorCount = 1u;
    wds.descriptorType  = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    wds.pImageInfo      = &dii;
    r->update_desc_sets(r->device, 1u, &wds, 0u, NULL);
    return 0;
}

/* On failure nothing is left, and malphas_vk_renderer_draw_frame tries again. */
int32_t malphas_vk_build_swapchain_resources(MalphasVkRenderer* r, uint32_t req_w, uint32_t req_h) {
    r->device_wait_idle(r->device);
    malphas_vk_destroy_swapchain_resources(r);
    const int32_t rc = create_swapchain_resources(r, req_w, req_h);
    if (rc != 0) malphas_vk_destroy_swapchain_resources(r);
    return rc;
}

void malphas_vk_fill_image_barrier2(
    VkImageMemoryBarrier2* out,
    VkImage                image,
    VkFlags                aspect_mask,
    VkFlags64              src_stage,
    VkFlags64              src_access,
    VkFlags64              dst_stage,
    VkFlags64              dst_access,
    uint32_t               old_layout,
    uint32_t               new_layout
) {
    memset(out, 0, sizeof(*out));
    out->sType                       = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2;
    out->srcStageMask                = src_stage;
    out->srcAccessMask               = src_access;
    out->dstStageMask                = dst_stage;
    out->dstAccessMask               = dst_access;
    out->oldLayout                   = old_layout;
    out->newLayout                   = new_layout;
    out->srcQueueFamilyIndex         = VK_QUEUE_FAMILY_IGNORED;
    out->dstQueueFamilyIndex         = VK_QUEUE_FAMILY_IGNORED;
    out->image                       = image;
    out->subresourceRange.aspectMask = aspect_mask;
    out->subresourceRange.levelCount = 1u;
    out->subresourceRange.layerCount = 1u;
}

/* Column-major 4x4 perspective (Vulkan Z in [0,1], Y flipped) * lookAt */
void malphas_vk_make_camera_view_proj(float aspect, float eye_x, float eye_y, float eye_z, float out_m[16]) {
    const float tgt[3] = { 0.0f, 0.35f, 0.0f };
    const float up[3]  = { 0.0f, 1.0f, 0.0f };
    float f[3] = { tgt[0] - eye_x, tgt[1] - eye_y, tgt[2] - eye_z };
    float fl = sqrtf(f[0]*f[0] + f[1]*f[1] + f[2]*f[2]);
    f[0] /= fl; f[1] /= fl; f[2] /= fl;

    float s[3] = { f[1]*up[2] - f[2]*up[1], f[2]*up[0] - f[0]*up[2], f[0]*up[1] - f[1]*up[0] };
    float sl = sqrtf(s[0]*s[0] + s[1]*s[1] + s[2]*s[2]);
    s[0] /= sl; s[1] /= sl; s[2] /= sl;

    float u[3] = { s[1]*f[2] - s[2]*f[1], s[2]*f[0] - s[0]*f[2], s[0]*f[1] - s[1]*f[0] };

    float v[16];
    memset(v, 0, sizeof(v));
    v[0] = s[0];  v[4] = s[1];  v[8]  = s[2];  v[12] = -(s[0]*eye_x + s[1]*eye_y + s[2]*eye_z);
    v[1] = u[0];  v[5] = u[1];  v[9]  = u[2];  v[13] = -(u[0]*eye_x + u[1]*eye_y + u[2]*eye_z);
    v[2] = -f[0]; v[6] = -f[1]; v[10] = -f[2]; v[14] = (f[0]*eye_x + f[1]*eye_y + f[2]*eye_z);
    v[15] = 1.0f;

    const float fov = 0.78539816f;
    const float tn  = tanf(fov * 0.5f);
    const float zn  = 0.1f;
    const float zf  = 64.0f;
    float p[16];
    memset(p, 0, sizeof(p));
    p[0]  = 1.0f / (aspect * tn);
    p[5]  = -1.0f / tn;
    p[10] = zf / (zn - zf);
    p[11] = -1.0f;
    p[14] = (zf * zn) / (zn - zf);

    for (int col = 0; col < 4; ++col) {
        for (int row = 0; row < 4; ++row) {
            out_m[col * 4 + row] =
                p[0 * 4 + row] * v[col * 4 + 0] +
                p[1 * 4 + row] * v[col * 4 + 1] +
                p[2 * 4 + row] * v[col * 4 + 2] +
                p[3 * 4 + row] * v[col * 4 + 3];
        }
    }
}

void malphas_vk_fill_dirty_packet(
    DirtyXformPacket* pkt,
    float tx, float ty, float tz,
    float sx, float sy, float sz,
    float yaw_rad,
    uint32_t gpu_slot,
    uint32_t entity_id
) {
    const float c = cosf(yaw_rad);
    const float s = sinf(yaw_rad);
    pkt->world_rel_cam[0]  = c * sx;  pkt->world_rel_cam[1]  = 0.0f; pkt->world_rel_cam[2]  = -s * sx;
    pkt->world_rel_cam[3]  = 0.0f;    pkt->world_rel_cam[4]  = sy;   pkt->world_rel_cam[5]  = 0.0f;
    pkt->world_rel_cam[6]  = s * sz;  pkt->world_rel_cam[7]  = 0.0f; pkt->world_rel_cam[8]  = c * sz;
    pkt->world_rel_cam[9]  = tx;      pkt->world_rel_cam[10] = ty;   pkt->world_rel_cam[11] = tz;
    pkt->bound_sphere[0]   = tx;      pkt->bound_sphere[1]   = ty;   pkt->bound_sphere[2]   = tz;
    pkt->bound_sphere[3]   = 0.5f * sqrtf(sx * sx + sy * sy + sz * sz);
    pkt->gpu_slot          = gpu_slot;
    pkt->mesh_asset_id     = 0u;
    pkt->material_id       = entity_id;
    pkt->entity_id         = entity_id;
}

int32_t malphas_vk_write_ppm(const char* path, const uint8_t* px, uint32_t w, uint32_t h, int32_t fmt) {
    if (!path || !path[0] || !px || w == 0u || h == 0u) return -1;
    FILE* f = fopen(path, "wb");
    if (!f) {
        fprintf(stderr, "error: failed to open screenshot '%s'\n", path);
        return -2;
    }
    int32_t rc = 0;
    if (fprintf(f, "P6\n%u %u\n255\n", w, h) < 0) rc = -3;
    const int is_bgra = (fmt == VK_FORMAT_B8G8R8A8_UNORM || fmt == VK_FORMAT_B8G8R8A8_SRGB);
    uint8_t* row = rc == 0 ? (uint8_t*)malloc((size_t)w * 3u) : NULL;
    if (rc == 0 && !row) rc = -4;
    if (rc == 0) {
        for (uint32_t y = 0; y < h; ++y) {
            const uint8_t* src = px + (size_t)y * (size_t)w * 4u;
            for (uint32_t x = 0; x < w; ++x) {
                if (is_bgra) {
                    row[x * 3u + 0u] = src[x * 4u + 2u];
                    row[x * 3u + 1u] = src[x * 4u + 1u];
                    row[x * 3u + 2u] = src[x * 4u + 0u];
                } else {
                    row[x * 3u + 0u] = src[x * 4u + 0u];
                    row[x * 3u + 1u] = src[x * 4u + 1u];
                    row[x * 3u + 2u] = src[x * 4u + 2u];
                }
            }
            if (fwrite(row, 1u, (size_t)w * 3u, f) != (size_t)w * 3u) { rc = -5; break; }
        }
    }
    free(row);
    if (rc == 0 && fflush(f) != 0) rc = -6;
    if (fclose(f) != 0 && rc == 0) rc = -7;
    if (rc != 0) {
        (void)remove(path);
        fprintf(stderr, "error: failed to write screenshot '%s' (rc=%d)\n", path, rc);
    }
    return rc;
}
