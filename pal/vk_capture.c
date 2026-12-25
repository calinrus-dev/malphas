#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <string.h>

int32_t malphas_vk_renderer_request_capture(
    void* renderer, uint32_t ticket, uint32_t x, uint32_t y, uint32_t w, uint32_t h
) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || r->capture_state != MALPHAS_VK_CAPTURE_IDLE) return -1;
    const MalphasVkCapture request = { NULL, ticket, x, y, w, h, 0u };
    r->capture       = request;
    r->capture_state = MALPHAS_VK_CAPTURE_REQUESTED;
    return 0;
}

int32_t malphas_vk_renderer_poll_capture(void* renderer, MalphasVkCapture* out) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || r->capture_state != MALPHAS_VK_CAPTURE_DONE) return 0;
    *out = r->capture;
    r->capture_state = MALPHAS_VK_CAPTURE_IDLE;
    return 1;
}

uint32_t malphas_vk_capture_prepare(MalphasVkRenderer* r) {
    if (r->capture_state != MALPHAS_VK_CAPTURE_REQUESTED) return 0u;
    MalphasVkCapture* c = &r->capture;
    /* A resize can leave the requested region outside the swapchain. */
    if (c->x >= r->width)  c->x = 0u;
    if (c->y >= r->height) c->y = 0u;
    if (c->width == 0u || c->width > r->width - c->x)    c->width  = r->width - c->x;
    if (c->height == 0u || c->height > r->height - c->y) c->height = r->height - c->y;
    c->bgra = r->swap_format == VK_FORMAT_B8G8R8A8_UNORM || r->swap_format == VK_FORMAT_B8G8R8A8_SRGB;

    const VkDeviceSize size       = (VkDeviceSize)c->width * c->height * 4u;
    const VkFlags      host_vis   = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags      host_read  = host_vis | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    int32_t            rc         = r->swap_can_transfer_src ? 0 : -1;
    if (rc == 0 && r->buf_capture.size < size) {
        malphas_vk_destroy_bda_buffer(r, &r->buf_capture);
        rc = malphas_vk_create_bda_buffer_ex(
            r, size, VK_BUFFER_USAGE_TRANSFER_DST_BIT, host_read, host_vis, 1u, &r->buf_capture
        );
    }
    if (rc != 0) {
        r->capture_state = MALPHAS_VK_CAPTURE_DONE;
        return 0u;
    }
    return 1u;
}

void malphas_vk_capture_record(MalphasVkRenderer* r, VkCommandBuffer cb, VkImage image) {
    const MalphasVkCapture* c = &r->capture;
    VkBufferImageCopy region;
    memset(&region, 0, sizeof(region));
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.layerCount = 1u;
    region.imageOffset.x               = (int32_t)c->x;
    region.imageOffset.y               = (int32_t)c->y;
    region.imageExtent.width           = c->width;
    region.imageExtent.height          = c->height;
    region.imageExtent.depth           = 1u;
    r->cmd_copy_img_to_buf(cb, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, r->buf_capture.buf, 1u, &region);

    /* A fence wait alone does not make the copy visible to the host. */
    const VkMemoryBarrier2 to_host = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_HOST_BIT, VK_ACCESS_2_HOST_READ_BIT
    };
    const VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &to_host, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
}

void malphas_vk_capture_submitted(MalphasVkRenderer* r, uint32_t fi) {
    if (r->capture_state != MALPHAS_VK_CAPTURE_REQUESTED) return;
    r->capture_state = MALPHAS_VK_CAPTURE_SUBMITTED;
    r->capture_slot  = fi;
}

void malphas_vk_capture_slot_completed(MalphasVkRenderer* r, uint32_t fi) {
    if (r->capture_state != MALPHAS_VK_CAPTURE_SUBMITTED || r->capture_slot != fi) return;
    r->capture.pixels = (const uint8_t*)r->buf_capture.mapped;
    r->capture_state  = MALPHAS_VK_CAPTURE_DONE;
}
