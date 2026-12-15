#if !defined(_WIN32) && !defined(__APPLE__) && !defined(__ANDROID__)

#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Column-major 4x4 perspective (Vulkan Z in [0,1], Y flipped) * lookAt */
static void make_camera_view_proj(float aspect, float eye_x, float eye_y, float eye_z, float out_m[16]) {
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

static void fill_dirty_packet(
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

static int32_t renderer_create_finish(
    MalphasVkRenderer* r,
    MalphasVkCaps*     caps,
    uint32_t           width,
    uint32_t           height,
    const char*        shader_dir,
    void**             out_renderer
) {
    int32_t rc = malphas_vk_create_descriptors(r);
    if (rc == 0) rc = malphas_vk_alloc_renderer_buffers(r, caps);
    if (rc == 0 && malphas_vk_create_ui_atlas(r, UI_ATLAS_DEFAULT_W, UI_ATLAS_DEFAULT_H) != 0) rc = -15;
    if (rc == 0) {
        malphas_vk_populate_scene_geometry(r);
        if (malphas_vk_build_swapchain_resources(r, width, height) != 0) rc = -16;
    }
    if (rc == 0) rc = malphas_vk_create_pipelines(r, caps, shader_dir);

    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    *out_renderer = r;
    return 0;
}

int32_t malphas_vk_renderer_create_xcb(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* xcb_conn, uint32_t xcb_window,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !rt->has_xcb_surface) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;

    int32_t rc = malphas_vk_device_init_xcb(r, rt, caps, xcb_conn, xcb_window);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return renderer_create_finish(r, caps, width, height, shader_dir, out_renderer);
}

int32_t malphas_vk_renderer_create_wayland(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* wl_display, void* wl_surface,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !rt->has_wayland_surface) {
        return -1;
    }
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;

    int32_t rc = malphas_vk_device_init_wayland(r, rt, caps, wl_display, wl_surface);
    if (rc != 0) {
        malphas_vk_renderer_destroy(r);
        return rc;
    }
    return renderer_create_finish(r, caps, width, height, shader_dir, out_renderer);
}

int32_t malphas_vk_renderer_resize(void* renderer, uint32_t width, uint32_t height) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || width == 0u || height == 0u) return -1;
    return malphas_vk_build_swapchain_resources(r, width, height);
}

int32_t malphas_vk_renderer_begin_frame(void* renderer, uint64_t frame_index, MalphasVkCaps* caps) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return -1;
    const uint32_t fi = (uint32_t)(frame_index & 1ULL);
    if (r->frame_submitted[fi] && !r->slot_waited[fi]) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        r->slot_waited[fi] = 1u;
        if (caps) {
            caps->picked_entity_id = (uint64_t)(((const uint32_t*)r->buf_pick[fi].mapped)[0]);
        }
    }
    return 0;
}

void* malphas_vk_renderer_ui_buffer_ptr(void* renderer, uint64_t frame_index) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    return r ? r->buf_ui[frame_index & 1ULL].mapped : NULL;
}

uint32_t malphas_vk_renderer_ui_capacity(void* renderer) {
    return renderer ? UI_BUFFER_CAPACITY : 0u;
}

void* malphas_vk_renderer_guides_buffer_ptr(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    return r ? r->buf_guide_readback[0].mapped : NULL;
}

void* malphas_vk_renderer_guides_readback_ptr(void* renderer, uint64_t frame_index) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    return r ? r->buf_guide_readback[frame_index & 1ULL].mapped : NULL;
}

void* malphas_vk_renderer_upload_ring_ptr(void* renderer, uint64_t frame_index) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    return r ? r->buf_upload_ring[frame_index & 1ULL].mapped : NULL;
}

uint32_t malphas_vk_renderer_upload_ring_capacity(void* renderer) {
    return renderer ? UPLOAD_RING_CAPACITY : 0u;
}

void* malphas_vk_renderer_camera_buffer_ptr(void* renderer, uint64_t frame_index) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    return r ? r->buf_camera[frame_index & 1ULL].mapped : NULL;
}

int32_t malphas_vk_renderer_upload_ui_atlas(void* renderer, const void* rgba_ptr, uint32_t w, uint32_t h) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || !rgba_ptr || w == 0u || h == 0u || w > 4096u || h > 4096u) return -1;
    if (r->ui_atlas_initialized && r->device_wait_idle) {
        r->device_wait_idle(r->device);
    }
    if (w != r->ui_atlas_w || h != r->ui_atlas_h || !r->buf_ui_atlas_staging.mapped) {
        if (malphas_vk_create_ui_atlas(r, w, h) != 0) return -2;
    }
    memcpy(r->buf_ui_atlas_staging.mapped, rgba_ptr, (size_t)w * (size_t)h * 4u);
    r->ui_atlas_upload_pending = 1u;
    return 0;
}

static void write_ppm_from_bgra_or_rgba(const char* path, const uint8_t* px, uint32_t w, uint32_t h, int32_t fmt) {
    FILE* f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P6\n%u %u\n255\n", w, h);
    const int is_bgra = (fmt == VK_FORMAT_B8G8R8A8_UNORM || fmt == VK_FORMAT_B8G8R8A8_SRGB);
    uint8_t* row = (uint8_t*)malloc((size_t)w * 3u);
    if (row) {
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
            fwrite(row, 1u, (size_t)w * 3u, f);
        }
        free(row);
    }
    fclose(f);
}

int32_t malphas_vk_renderer_draw_frame(
    void*              renderer,
    MalphasFrameState* frame,
    MalphasVkCaps*     caps,
    uint32_t           selected_entity_id,
    uint32_t           show_guides_overlay,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h,
    const char*        capture_ppm_path
) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || !frame || !caps) return -1;

    const uint32_t fi = (uint32_t)(frame->frame_index & 1ULL);
    if (r->frame_submitted[fi] && !r->slot_waited[fi]) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        caps->picked_entity_id = (uint64_t)(((const uint32_t*)r->buf_pick[fi].mapped)[0]);
    }
    r->slot_waited[fi] = 0u;

    uint32_t img_idx = 0u;
    VkResult acq = r->acquire_next_image(r->device, r->swapchain, UINT64_MAX, r->sem_acquire[fi], 0, &img_idx);
    if (acq == VK_ERROR_OUT_OF_DATE_KHR) {
        malphas_vk_build_swapchain_resources(r, r->width, r->height);
        return 1;
    }
    if ((acq != VK_SUCCESS && acq != VK_SUBOPTIMAL_KHR) || img_idx >= r->swap_count) return -2;
    r->reset_fences(r->device, 1u, &r->fence[fi]);
    r->frame_submitted[fi] = 0u;

    if (vp_w == 0u) vp_w = r->width;
    if (vp_h == 0u) vp_h = r->height;
    CameraDataGPU* cam = (CameraDataGPU*)r->buf_camera[fi].mapped;
    if ((frame->frame_flags & MALPHAS_FRAME_FLAG_CAMERA_WRITTEN) == 0u) {
        make_camera_view_proj((float)vp_w / (float)vp_h, 0.3f, 2.55f, 6.2f, cam->view_proj);
        cam->cam_local_m[0] = 0.3f; cam->cam_local_m[1] = 2.55f; cam->cam_local_m[2] = 6.2f;
    }

    uint32_t* pick_mem = (uint32_t*)r->buf_pick[fi].mapped;
    pick_mem[0] = 0u;

    uint32_t dirty_count = frame->dirty_packet_count;
    if (dirty_count > UPLOAD_RING_CAPACITY) dirty_count = UPLOAD_RING_CAPACITY;
    if (!r->scene_seeded && dirty_count == 0u && frame->active_entity_count == 0u) {
        DirtyXformPacket* pkts = (DirtyXformPacket*)r->buf_upload_ring[fi].mapped;
        fill_dirty_packet(&pkts[0],  0.0f,  0.75f,  0.0f,  1.25f, 1.50f, 1.25f,  0.48f, 0u, 1u);
        fill_dirty_packet(&pkts[1], -1.85f, 0.55f,  0.45f, 1.05f, 1.10f, 1.05f, -0.35f, 1u, 2u);
        fill_dirty_packet(&pkts[2],  1.85f, 0.45f, -0.30f, 0.95f, 0.90f, 0.95f,  0.72f, 2u, 3u);
        fill_dirty_packet(&pkts[3],  0.0f, -0.18f,  0.0f,  5.80f, 0.36f, 4.20f,  0.00f, 3u, 4u);
        dirty_count = 4u;
    }

    uint32_t draw_instances = frame->active_entity_count;
    if (draw_instances == 0u) draw_instances = 4u;
    if (draw_instances > MAX_SCENE_INSTANCES) draw_instances = MAX_SCENE_INSTANCES;

    uint32_t dirty_aabb_count = dirty_count * 2u;
    if (dirty_aabb_count > DIRTY_AABB_CAPACITY) dirty_aabb_count = DIRTY_AABB_CAPACITY;

    SiriusGlobalsGPU* sg = (SiriusGlobalsGPU*)r->buf_sirius_globals[fi].mapped;
    memset(sg, 0, sizeof(*sg));
    sg->bda_dirty_aabbs         = r->buf_dirty_aabbs.bda;
    sg->bda_guide_readback      = r->buf_guide_readback[fi].bda;
    sg->base_cell_size          = 0.5f;
    sg->inv_base_cell_size      = 2.0f;
    sg->ema_min_alpha           = 0.04f;
    sg->defensive_bsdf_prob     = 0.25f;
    sg->dirty_aabb_count        = dirty_aabb_count;
    sg->active_instance_count   = draw_instances;
    sg->total_cell_count        = GUIDE_BUFFER_CAP;
    sg->bucket_mask             = (GUIDE_BUFFER_CAP / 4u) - 1u;
    sg->invalidation_sample_cap = 4u;
    sg->ema_warmup_samples      = 32u;
    sg->min_guide_samples       = 16u;
    sg->lru_evict_age           = 240u;
    sg->cascade_count           = 4u;
    sg->selected_entity_id      = selected_entity_id;
    sg->frame_index             = (uint32_t)frame->frame_index;
    sg->flags                   = frame->sirius_guiding_enabled ? 1u : 0u;

    uint32_t cx = frame->mouse_x < 0.0f ? 0u : (uint32_t)frame->mouse_x;
    uint32_t cy = frame->mouse_y < 0.0f ? 0u : (uint32_t)frame->mouse_y;
    if (cx >= r->width)  cx = r->width - 1u;
    if (cy >= r->height) cy = r->height - 1u;

    FramePushConstants128GPU pc;
    memset(&pc, 0, sizeof(pc));
    pc.bda_camera              = r->buf_camera[fi].bda;
    pc.bda_instances           = r->buf_inst_xform.bda;
    pc.bda_inst_meta           = r->buf_inst_meta.bda;
    pc.bda_light_guides        = r->buf_guides.bda;
    pc.bda_mesh_assets         = r->buf_mesh_assets.bda;
    pc.bda_sirius_globals      = r->buf_sirius_globals[fi].bda;
    pc.bda_pick_readback       = r->buf_pick[fi].bda;
    pc.fb_width                = r->width;
    pc.fb_height               = r->height;
    pc.frame_index             = (uint32_t)frame->frame_index;
    pc.ui_primitive_count      = frame->ui_primitive_count;
    pc.light_guide_bucket_mask = (GUIDE_BUFFER_CAP / 4u) - 1u;
    pc.ray_tier                = caps->hw_ray_query;
    pc.sirius_guiding_enabled  = frame->sirius_guiding_enabled;
    pc.cursor_packed_xy        = (cx & 0xFFFFu) | ((cy & 0xFFFFu) << 16u);
    pc.sun_dir[0]              = 0.55f;
    pc.sun_dir[1]              = 0.78f;
    pc.sun_dir[2]              = 0.30f;
    pc.sun_illuminance_lux     = 80000.0f;
    pc.exposure_ev100          = 0.0f;
    pc.pad[0]                  = selected_entity_id;
    pc.pad[1]                  = show_guides_overlay;
    pc.pad[2]                  = (vp_x & 0xFFFFu) | (((vp_y + vp_h) & 0xFFFFu) << 16u);

    BdaBuffer capture_buf;
    memset(&capture_buf, 0, sizeof(capture_buf));
    if (capture_ppm_path != NULL && r->swap_can_transfer_src) {
        VkDeviceSize cap_sz = (VkDeviceSize)r->width * (VkDeviceSize)r->height * 4ULL;
        if (malphas_vk_create_bda_buffer(r, cap_sz, VK_BUFFER_USAGE_TRANSFER_DST_BIT, &capture_buf) != 0) {
            malphas_vk_destroy_bda_buffer(r, &capture_buf);
        }
    }

    VkCommandBuffer cb = r->cmd_buf[fi];
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    r->begin_cmd_buf(cb, &cbbi);

    /* One-time GPU zero-init of DEVICE_LOCAL scene + Sirius guide VRAM tables */
    if (!r->scene_buffers_cleared) {
        r->cmd_fill_buffer(cb, r->buf_inst_xform.buf,  0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_inst_meta.buf,   0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_dirty_aabbs.buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_guides.buf,      0ULL, VK_WHOLE_SIZE, 0u);
        VkMemoryBarrier2 mb_clr = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
            VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep_clr = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_clr, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep_clr);
    }

    /* Upload pending SDF UI atlas texture to DEVICE_LOCAL image */
    const uint32_t do_atlas_upload = r->ui_atlas_upload_pending && r->ui_atlas_image && r->buf_ui_atlas_staging.buf;
    if (do_atlas_upload) {
        VkImageMemoryBarrier2 ba;
        malphas_vk_fill_image_barrier2(
            &ba, r->ui_atlas_image, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL
        );
        VkDependencyInfo depa = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &ba };
        r->cmd_barrier2(cb, &depa);

        VkBufferImageCopy bic;
        memset(&bic, 0, sizeof(bic));
        bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bic.imageSubresource.layerCount = 1u;
        bic.imageExtent.width           = r->ui_atlas_w;
        bic.imageExtent.height          = r->ui_atlas_h;
        bic.imageExtent.depth           = 1u;
        r->cmd_copy_buf_to_img(cb, r->buf_ui_atlas_staging.buf, r->ui_atlas_image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1u, &bic);

        malphas_vk_fill_image_barrier2(
            &ba, r->ui_atlas_image, VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
        );
        r->cmd_barrier2(cb, &depa);
    }

    /* Unconditional cross-frame SSBO barrier for shared buf_guides, buf_dirty_aabbs, buf_inst_* */
    VkMemoryBarrier2 mb_pre = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkDependencyInfo dep_pre = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_pre, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_pre);

    /* Compute Scatter Pass: UploadRing[fi] -> DEVICE_LOCAL Xform + Meta + prev/curr DirtyWorldAabbs */
    if (dirty_count > 0u) {
        ScatterPushConstantsGPU spc;
        memset(&spc, 0, sizeof(spc));
        spc.bda_upload_ring = r->buf_upload_ring[fi].bda;
        spc.bda_inst_xform  = r->buf_inst_xform.bda;
        spc.bda_inst_meta   = r->buf_inst_meta.bda;
        spc.bda_dirty_aabbs = r->buf_dirty_aabbs.bda;
        spc.bda_mesh_assets = r->buf_mesh_assets.bda;
        spc.packet_count    = dirty_count;
        spc.max_instances   = MAX_SCENE_INSTANCES;
        spc.max_mesh_assets = MAX_MESH_ASSETS;
        spc.max_dirty_aabbs = DIRTY_AABB_CAPACITY;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->scatter_pipe);
        r->cmd_push_constants(cb, r->scatter_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
        r->cmd_dispatch(cb, (dirty_count + 63u) / 64u, 1u, 1u);
    }

    /* Barrier 1: scatter compute -> vis/Sirius + vis_image/depth_image layout transitions */
    VkMemoryBarrier2 mb_scat = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkImageMemoryBarrier2 b1[2];
    malphas_vk_fill_image_barrier2(
        &b1[0], r->vis_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
        VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b1[1], r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT,
        VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_RW_BIT,
        VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_RW_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL
    );
    VkDependencyInfo dep1 = {
        VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u,
        dirty_count > 0u ? 1u : 0u, dirty_count > 0u ? &mb_scat : NULL,
        0u, NULL, 2u, b1
    };
    r->cmd_barrier2(cb, &dep1);

    /* Pass 1: Single-Pass Dynamic Rendering Visibility Buffer (R32G32_UINT + D32_SFLOAT) */
    VkRenderingAttachmentInfo vis_att;
    memset(&vis_att, 0, sizeof(vis_att));
    vis_att.sType       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    vis_att.imageView   = r->vis_view;
    vis_att.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    vis_att.loadOp      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    vis_att.storeOp     = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingAttachmentInfo dep_att;
    memset(&dep_att, 0, sizeof(dep_att));
    dep_att.sType                         = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    dep_att.imageView                     = r->depth_view;
    dep_att.imageLayout                   = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
    dep_att.loadOp                        = VK_ATTACHMENT_LOAD_OP_CLEAR;
    dep_att.storeOp                       = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    dep_att.clearValue.depthStencil.depth = 1.0f;

    VkRenderingInfo ri1;
    memset(&ri1, 0, sizeof(ri1));
    ri1.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri1.renderArea.extent.width  = r->width;
    ri1.renderArea.extent.height = r->height;
    ri1.layerCount               = 1u;
    ri1.colorAttachmentCount     = 1u;
    ri1.pColorAttachments        = &vis_att;
    ri1.pDepthAttachment         = &dep_att;

    r->cmd_begin_rendering(cb, &ri1);
    VkViewport vp_3d = { (float)vp_x, (float)vp_y, (float)vp_w, (float)vp_h, 0.0f, 1.0f };
    VkRect2D   sc_3d = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };
    r->cmd_set_viewport(cb, 0u, 1u, &vp_3d);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_pipe);
    r->cmd_push_constants(cb, r->vis_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc);
    r->cmd_draw(cb, 36u, draw_instances, 0u, 0u);
    r->cmd_end_rendering(cb);

    /* Sirius Compute Stage 1: Closed-loop soft invalidation for moving DirtyWorldAabbs */
    if (dirty_count > 0u && frame->sirius_guiding_enabled != 0u) {
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->sirius_invalidate_pipe);
        r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &pc);
        r->cmd_dispatch(cb, (GUIDE_BUFFER_CAP + 63u) / 64u, 1u, 1u);

        VkMemoryBarrier2 mb_inv = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
            VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep_inv = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_inv, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep_inv);
    }

    /* Sirius Compute Stage 2: Update 32B fused World Cache + 4x4 Clarberg Light Guide cells */
    VkPipeline sir_pipe = (frame->sirius_guiding_enabled != 0u) ? r->sirius_pipe_on : r->sirius_pipe_off;
    uint32_t probe_inst = draw_instances > 4096u ? 4096u : draw_instances;
    uint32_t guide_wg   = (probe_inst * 6u + 63u) / 64u;
    if (guide_wg == 0u) guide_wg = 1u;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sir_pipe);
    r->cmd_push_constants(cb, r->sirius_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, 128u, &pc);
    r->cmd_dispatch(cb, guide_wg, 1u, 1u);

    /* Barrier 2: vis_image -> SHADER_READ_ONLY, swapchain -> COLOR_ATTACHMENT, Sirius compute -> fragment */
    VkMemoryBarrier2 mb_sir = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
    };
    VkImageMemoryBarrier2 b2[2];
    malphas_vk_fill_image_barrier2(
        &b2[0], r->vis_image, VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT, VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
    );
    malphas_vk_fill_image_barrier2(
        &b2[1], r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_NONE,
        VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
        VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL
    );
    VkDependencyInfo dep2 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_sir, 0u, NULL, 2u, b2 };
    r->cmd_barrier2(cb, &dep2);

    /* Pass 2: Dynamic Rendering Swapchain -> Viewport Resolve + Instanced GPU SDF/MTSDF UI */
    VkRenderingAttachmentInfo sw_att;
    memset(&sw_att, 0, sizeof(sw_att));
    sw_att.sType                       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    sw_att.imageView                   = r->swap_views[img_idx];
    sw_att.imageLayout                 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    sw_att.loadOp                      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    sw_att.storeOp                     = VK_ATTACHMENT_STORE_OP_STORE;
    sw_att.clearValue.color.float32[0] = 0.07f;
    sw_att.clearValue.color.float32[1] = 0.08f;
    sw_att.clearValue.color.float32[2] = 0.10f;
    sw_att.clearValue.color.float32[3] = 1.00f;

    VkRenderingInfo ri2;
    memset(&ri2, 0, sizeof(ri2));
    ri2.sType                    = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri2.renderArea.extent.width  = r->width;
    ri2.renderArea.extent.height = r->height;
    ri2.layerCount               = 1u;
    ri2.colorAttachmentCount     = 1u;
    ri2.pColorAttachments        = &sw_att;

    r->cmd_begin_rendering(cb, &ri2);

    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_full = { { 0, 0 }, { r->width, r->height } };
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->resolve_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->resolve_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->resolve_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);

    uint32_t ui_cnt = frame->ui_primitive_count;
    if (ui_cnt > UI_BUFFER_CAPACITY) ui_cnt = UI_BUFFER_CAPACITY;
    if (ui_cnt > 0u) {
        UIPushGPU uip = { r->buf_ui[fi].bda, 1.0f / (float)r->width, 1.0f / (float)r->height };
        r->cmd_set_scissor(cb, 0u, 1u, &sc_full);
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->ui_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 16u, &uip);
        r->cmd_draw(cb, 6u, ui_cnt, 0u, 0u);
    }

    r->cmd_end_rendering(cb);

    /* Optional GPU framebuffer capture before PRESENT transition */
    if (capture_buf.buf) {
        VkImageMemoryBarrier2 bc;
        malphas_vk_fill_image_barrier2(
            &bc, r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
            VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL
        );
        VkDependencyInfo depc = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &bc };
        r->cmd_barrier2(cb, &depc);

        VkBufferImageCopy bic;
        memset(&bic, 0, sizeof(bic));
        bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bic.imageSubresource.layerCount = 1u;
        bic.imageExtent.width           = r->width;
        bic.imageExtent.height          = r->height;
        bic.imageExtent.depth           = 1u;
        r->cmd_copy_img_to_buf(cb, r->swap_images[img_idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, capture_buf.buf, 1u, &bic);

        malphas_vk_fill_image_barrier2(
            &bc, r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
            VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
            VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR
        );
        r->cmd_barrier2(cb, &depc);
    } else {
        VkImageMemoryBarrier2 b3;
        malphas_vk_fill_image_barrier2(
            &b3, r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
            VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
            VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR
        );
        VkDependencyInfo dep3 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &b3 };
        r->cmd_barrier2(cb, &dep3);
    }

    r->end_cmd_buf(cb);

    VkFlags wait_stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType                = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.waitSemaphoreCount   = 1u;
    si.pWaitSemaphores      = &r->sem_acquire[fi];
    si.pWaitDstStageMask    = &wait_stage;
    si.commandBufferCount   = 1u;
    si.pCommandBuffers      = &cb;
    si.signalSemaphoreCount = 1u;
    si.pSignalSemaphores    = &r->sem_render[img_idx];
    if (r->queue_submit(r->queue, 1u, &si, r->fence[fi]) != VK_SUCCESS) {
        if (capture_buf.buf) malphas_vk_destroy_bda_buffer(r, &capture_buf);
        return -3;
    }
    r->frame_submitted[fi] = 1u;
    r->scene_buffers_cleared = 1u;
    if (dirty_count > 0u) r->scene_seeded = 1u;
    if (do_atlas_upload) {
        r->ui_atlas_upload_pending = 0u;
        r->ui_atlas_initialized = 1u;
    }

    if (capture_buf.buf) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        caps->picked_entity_id = (uint64_t)pick_mem[0];
        write_ppm_from_bgra_or_rgba(capture_ppm_path, (const uint8_t*)capture_buf.mapped, r->width, r->height, r->swap_format);
        malphas_vk_destroy_bda_buffer(r, &capture_buf);
    }

    VkPresentInfoKHR pi;
    memset(&pi, 0, sizeof(pi));
    pi.sType              = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
    pi.waitSemaphoreCount = 1u;
    pi.pWaitSemaphores    = &r->sem_render[img_idx];
    pi.swapchainCount     = 1u;
    pi.pSwapchains        = &r->swapchain;
    pi.pImageIndices      = &img_idx;
    VkResult pres = r->queue_present(r->queue, &pi);
    if (pres == VK_ERROR_OUT_OF_DATE_KHR || pres == VK_SUBOPTIMAL_KHR) {
        malphas_vk_build_swapchain_resources(r, r->width, r->height);
    }
    return 0;
}

void malphas_vk_renderer_destroy(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return;
    if (r->device && r->device_wait_idle) r->device_wait_idle(r->device);
    if (r->device) {
        malphas_vk_destroy_swapchain_resources(r);
        malphas_vk_destroy_ui_atlas(r);
        malphas_vk_destroy_renderer_buffers(r);
        malphas_vk_destroy_pipelines(r);
        if (r->desc_pool)   r->destroy_desc_pool(r->device, r->desc_pool, NULL);
        if (r->desc_layout) r->destroy_desc_layout(r->device, r->desc_layout, NULL);
        malphas_vk_destroy_sync_and_cmds(r);
        if (r->destroy_device) r->destroy_device(r->device, NULL);
    }
    if (r->surface && r->destroy_surface) r->destroy_surface(r->instance, r->surface, NULL);
    free(r);
}

#else

typedef int malphas_vk_renderer_nonempty_tu;

#endif /* !_WIN32 && !__APPLE__ && !__ANDROID__ */
