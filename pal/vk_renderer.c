#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int32_t malphas_vk_renderer_create_finish(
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
        if (malphas_vk_mesh_pool_init(r, NULL) != 0) rc = -15;
        if (rc == 0 && malphas_vk_build_swapchain_resources(r, width, height) != 0) rc = -16;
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
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !rt->has_xcb_surface) return -1;
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_xcb(r, rt, caps, xcb_conn, xcb_window);
    if (rc != 0) { malphas_vk_renderer_destroy(r); return rc; }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, out_renderer);
}

int32_t malphas_vk_renderer_create_wayland(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, void* wl_display, void* wl_surface,
    uint32_t width, uint32_t height, const char* shader_dir, void** out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device || !rt->has_wayland_surface) return -1;
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_wayland(r, rt, caps, wl_display, wl_surface);
    if (rc != 0) { malphas_vk_renderer_destroy(r); return rc; }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, out_renderer);
}

int32_t malphas_vk_renderer_create_headless(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, void** out_renderer
) {
    if (!rt || !rt->loader_module || !rt->vk_instance || !rt->vk_physical_device) return -1;
    MalphasVkRenderer* r = (MalphasVkRenderer*)calloc(1u, sizeof(MalphasVkRenderer));
    if (!r) return -3;
    int32_t rc = malphas_vk_device_init_headless(r, rt, caps);
    if (rc != 0) { malphas_vk_renderer_destroy(r); return rc; }
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, out_renderer);
}

int32_t malphas_vk_renderer_resize(void* renderer, uint32_t width, uint32_t height) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || width == 0u || height == 0u) return -1;
    return malphas_vk_build_swapchain_resources(r, width, height);
}

static void read_completed_frame_telemetry(MalphasVkRenderer* r, uint32_t fi, MalphasVkCaps* caps) {
    if (caps && r->buf_pick[fi].mapped) {
        caps->picked_entity_id = (uint64_t)(((const uint32_t*)r->buf_pick[fi].mapped)[0]);
    }
    if (r->buf_draw_counts[fi].mapped) {
        const uint32_t* cnts = (const uint32_t*)r->buf_draw_counts[fi].mapped;
        r->rg_timings.draw_p1_count  = cnts[0];
        r->rg_timings.draw_p2_count  = cnts[1];
        r->rg_timings.frustum_culled = cnts[2];
        r->rg_timings.hiz_occluded   = cnts[3];
    }
    if (r->rg_pass_count_submitted[fi] > 0u) {
        malphas_vk_rg_read_timestamps(r, fi, r->rg_pass_count_submitted[fi]);
    }
    if (r->swarm_count > 0u) {
        (void)malphas_vk_swarm_drain_events(r, fi, NULL, 0u, NULL);
    }
}

int32_t malphas_vk_renderer_begin_frame(void* renderer, uint64_t frame_index, MalphasVkCaps* caps) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return -1;
    const uint32_t fi = (uint32_t)(frame_index & 1ULL);
    if (r->frame_submitted[fi] && !r->slot_waited[fi]) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        r->slot_waited[fi] = 1u;
        read_completed_frame_telemetry(r, fi, caps);
    }
    malphas_vk_begin_surfaces(r, fi);
    return 0;
}

uint32_t malphas_vk_renderer_ui_capacity(void* renderer) { return renderer ? UI_BUFFER_CAPACITY : 0u; }
void* malphas_vk_renderer_guides_buffer_ptr(void* renderer) { return renderer ? ((MalphasVkRenderer*)renderer)->buf_guide_readback[0].mapped : NULL; }
void* malphas_vk_renderer_guides_readback_ptr(void* renderer, uint64_t fi) { return renderer ? ((MalphasVkRenderer*)renderer)->buf_guide_readback[fi & 1ULL].mapped : NULL; }
void* malphas_vk_renderer_upload_ring_ptr(void* renderer, uint64_t fi) { return renderer ? ((MalphasVkRenderer*)renderer)->buf_upload_ring[fi & 1ULL].mapped : NULL; }
uint32_t malphas_vk_renderer_upload_ring_capacity(void* renderer) { return renderer ? UPLOAD_RING_CAPACITY : 0u; }
void* malphas_vk_renderer_camera_buffer_ptr(void* renderer, uint64_t fi) { return renderer ? ((MalphasVkRenderer*)renderer)->buf_camera[fi & 1ULL].mapped : NULL; }
void malphas_vk_renderer_set_env(void* renderer, const MalphasBenchConfig* bench) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || !bench) return;
    r->outdoor_sky = bench->outdoor_sky;
    r->no_local_lights = bench->no_local_lights;
    r->exposure = bench->exposure;
    r->sun_override_active = bench->sun_override;
    if (bench->sun_override) memcpy(r->sun_override_dir, bench->sun_dir, sizeof(r->sun_override_dir));
}
int32_t malphas_vk_renderer_load_hdri(void* renderer, const char* shader_dir, const char* hdri_path) { return malphas_vk_ibl_load((MalphasVkRenderer*)renderer, shader_dir, hdri_path); }
int32_t malphas_vk_renderer_set_skin_palette(void* renderer, uint32_t skin_slot, const float* mat3x4_12f, uint32_t bone_count) { return malphas_vk_skin_set_external_palette((MalphasVkRenderer*)renderer, skin_slot, mat3x4_12f, bone_count); }
double malphas_vk_renderer_last_gpu_us(void* renderer) { return renderer ? ((const MalphasVkRenderer*)renderer)->rg_timings.total_gpu_us : 0.0; }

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

static uint32_t needs_local_shadows(const GpuLightEnvHeader32* env) {
    /* Match scene_common.slang. The light flags occupy the bits of a float lane. */
    if (!(env->flags & 4u)) return 0u;
    const GpuLight64* lights = (const GpuLight64*)(env + 1);
    for (uint32_t i = 0u; i < env->light_count && i < MAX_GPU_LIGHTS; ++i) {
        uint32_t flags;
        memcpy(&flags, &lights[i].outer_kind_flags[2], sizeof(flags));
        if ((flags & 3u) == 3u) return 1u;
    }
    return 0u;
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
        read_completed_frame_telemetry(r, fi, caps);
    }
    r->slot_waited[fi] = 0u;

    uint32_t img_idx = fi;
    if (!r->headless) {
        VkResult acq = r->acquire_next_image(r->device, r->swapchain, UINT64_MAX, r->sem_acquire[fi], 0, &img_idx);
        if (acq == VK_ERROR_OUT_OF_DATE_KHR) { malphas_vk_build_swapchain_resources(r, r->width, r->height); return 1; }
        if ((acq != VK_SUCCESS && acq != VK_SUBOPTIMAL_KHR) || img_idx >= r->swap_count) return -2;
    }
    r->reset_fences(r->device, 1u, &r->fence[fi]);
    r->frame_submitted[fi] = 0u;

    if (vp_w == 0u) vp_w = r->width;
    if (vp_h == 0u) vp_h = r->height;
    CameraDataGPU* cam = (CameraDataGPU*)r->buf_camera[fi].mapped;
    if ((frame->frame_flags & MALPHAS_FRAME_FLAG_CAMERA_WRITTEN) == 0u) {
        malphas_vk_make_camera_view_proj((float)vp_w / (float)vp_h, 0.3f, 2.55f, 6.2f, cam->view_proj);
        cam->cam_local_m[0] = 0.3f; cam->cam_local_m[1] = 2.55f; cam->cam_local_m[2] = 6.2f;
    }

    /* The Player fills the mapped camera and light list before this frame is recorded. */
    GpuLightEnvHeader32* env = (GpuLightEnvHeader32*)((unsigned char*)cam + sizeof(CameraDataGPU));
    malphas_vk_mesh_apply_lights(r, env);
    if (r->no_local_lights) env->light_count = 0u;
    r->last_light_count = env->light_count;
    malphas_bench_apply_exposure(&r->exposure, &env->flags, &env->exposure_ev100);

    uint32_t* pick_mem = (uint32_t*)r->buf_pick[fi].mapped;
    pick_mem[0] = 0u;

    uint32_t dirty_count = frame->dirty_packet_count;
    if (dirty_count > UPLOAD_RING_CAPACITY) dirty_count = UPLOAD_RING_CAPACITY;
    const uint32_t demo = !frame->active_entity_count && !(frame->frame_flags & MALPHAS_FRAME_FLAG_SCENE_WRITTEN);
    if (!r->scene_seeded && dirty_count == 0u && demo) {
        DirtyXformPacket* pkts = (DirtyXformPacket*)r->buf_upload_ring[fi].mapped;
        malphas_vk_fill_dirty_packet(&pkts[0],  0.0f,  0.75f,  0.0f,  1.25f, 1.50f, 1.25f,  0.48f, 0u, 1u);
        malphas_vk_fill_dirty_packet(&pkts[1], -1.85f, 0.55f,  0.45f, 1.05f, 1.10f, 1.05f, -0.35f, 1u, 2u);
        malphas_vk_fill_dirty_packet(&pkts[2],  1.85f, 0.45f, -0.30f, 0.95f, 0.90f, 0.95f,  0.72f, 2u, 3u);
        malphas_vk_fill_dirty_packet(&pkts[3],  0.0f, -0.18f,  0.0f,  5.80f, 0.36f, 4.20f,  0.00f, 3u, 4u);
        dirty_count = 4u;
    }

    const uint32_t inst_cap = r->instance_capacity > 0u ? r->instance_capacity : MAX_SCENE_INSTANCES;
    uint32_t draw_instances = demo ? 4u : frame->active_entity_count;
    malphas_vk_mesh_seed_pak_instances(r, fi, &dirty_count, &draw_instances);
    /* MINST replaces the Player upload stream. Only seeded slots participate in RT and SDF. */
    const uint32_t scene_slots = r->pak_inst_count ? r->pak_insts_seeded : draw_instances;
    const uint32_t ray_slots = scene_slots < inst_cap ? scene_slots : inst_cap;
    if (r->swarm_count > 0u) {
        uint32_t sw_end = r->swarm_base_slot + r->swarm_count;
        if (sw_end > draw_instances) draw_instances = sw_end;
    }
    if (draw_instances > inst_cap) draw_instances = inst_cap;

    uint32_t dirty_aabb_count = dirty_count * 2u;
    if (dirty_aabb_count > DIRTY_AABB_CAPACITY) dirty_aabb_count = DIRTY_AABB_CAPACITY;

    SiriusGlobalsGPU* sg = (SiriusGlobalsGPU*)r->buf_sirius_globals[fi].mapped;
    memset(sg, 0, sizeof(*sg));
    sg->bda_dirty_aabbs         = r->buf_dirty_aabbs.bda;
    sg->bda_guide_readback      = r->buf_guide_readback[fi].bda;
    sg->bda_radiance_staging    = malphas_vk_post_update_frame_ext(r, fi, cam, frame->frame_index, vp_w, vp_h);
    sg->bda_materials           = r->buf_materials.bda;
    sg->base_cell_size          = 0.45f;
    sg->inv_base_cell_size      = 1.0f / 0.45f;
    sg->ema_min_alpha           = 0.04f;
    sg->defensive_bsdf_prob     = 0.25f;
    sg->dirty_aabb_count        = dirty_aabb_count;
    sg->staging_count           = frame->sirius_guiding_enabled ? malphas_vk_sirius_denoised_slot(r) : MALPHAS_BINDLESS_INVALID_SLOT;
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
    sg->flags                   = (frame->sirius_guiding_enabled ? 1u : 0u) | (r->outdoor_sky ? 2u : 0u) | malphas_vk_surface_flags(r, fi);
    sg->pad[0]                  = r->material_count;
    sg->pad[1]                  = (vp_x & 0xFFFFu) | ((vp_y & 0xFFFFu) << 16u);
    sg->pad[2]                  = (vp_w & 0xFFFFu) | ((vp_h & 0xFFFFu) << 16u);
    sg->pad[3]                  = inst_cap;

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
    pc.ray_tier                = r->rt_enabled;
    pc.sirius_guiding_enabled  = frame->sirius_guiding_enabled;
    pc.cursor_packed_xy        = (cx & 0xFFFFu) | ((cy & 0xFFFFu) << 16u);
    pc.sun_dir[0]              = r->sun_override_active ? r->sun_override_dir[0] : -0.70f;
    pc.sun_dir[1]              = r->sun_override_active ? r->sun_override_dir[1] :  0.52f;
    pc.sun_dir[2]              = r->sun_override_active ? r->sun_override_dir[2] :  0.48f;
    pc.sun_illuminance_lux     = 80000.0f;
    pc.exposure_ev100          = 0.0f;
    pc.pad[0]                  = selected_entity_id;
    pc.pad[1]                  = show_guides_overlay;
    pc.pad[2]                  = (vp_x & 0xFFFFu) | (((vp_y + vp_h) & 0xFFFFu) << 16u);

    BdaBuffer capture_buf;
    memset(&capture_buf, 0, sizeof(capture_buf));
    if (capture_ppm_path != NULL) {
        VkDeviceSize cap_sz = (VkDeviceSize)r->width * (VkDeviceSize)r->height * 4ULL;
        if (!r->swap_can_transfer_src || malphas_vk_create_bda_buffer(r, cap_sz, VK_BUFFER_USAGE_TRANSFER_DST_BIT, &capture_buf) != 0) {
            malphas_vk_destroy_bda_buffer(r, &capture_buf);
            fprintf(stderr, "error: screenshot capture buffer unavailable for '%s'\n", capture_ppm_path);
            return -4;
        }
    }

    VkCommandBuffer cb = r->cmd_buf[fi];
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    r->begin_cmd_buf(cb, &cbbi);
    malphas_vk_rg_begin_timestamps(r, cb, fi);

    /* One-time GPU zero-init of DEVICE_LOCAL scene + Hi-Z indirect + Sirius VRAM tables */
    if (!r->scene_buffers_cleared) {
        r->cmd_fill_buffer(cb, r->buf_inst_xform.buf,  0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_inst_meta.buf,   0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_dirty_aabbs.buf, 0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_guides.buf,      0ULL, VK_WHOLE_SIZE, 0u);
        r->cmd_fill_buffer(cb, r->buf_vis_flags.buf,   0ULL, VK_WHOLE_SIZE, 0u);
    }
    /* Zero per-frame indirect draw count buffer [p1, p2, frustum_culled, hiz_occluded] */
    r->cmd_fill_buffer(cb, r->buf_draw_counts[fi].buf, 0ULL, 64ULL, 0u);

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

    /* Cross-frame + clear barrier ensuring transfer clears and prior-frame SSBO writes are visible */
    VkMemoryBarrier2 mb_pre = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT | VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT |
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        VK_ACCESS_2_TRANSFER_WRITE_BIT | VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT |
            VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
        VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT
    };
    VkDependencyInfo dep_pre = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_pre, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_pre);

    /* Compile Declarative Render Graph for the frame (minimal sync2 barriers + GPU pass timestamps) */
    MalphasRgPlan* rg = &r->rg_plan;
    malphas_rg_reset(rg);
    const uint32_t r_scene   = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_ind_p1  = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_ind_p2  = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_sirius  = malphas_rg_add_resource(rg, MALPHAS_RG_RES_BUFFER, 1u, 0ULL, 256ULL, 0, 0u, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_vis     = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                       r->vis_image, VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_depth   = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_DEPTH, 1u, 0ULL, 65536ULL,
                                                       r->depth_image, VK_IMAGE_ASPECT_DEPTH_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_hiz     = malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_HIZ, 1u, 0ULL, 65536ULL,
                                                       r->hiz_image, VK_IMAGE_ASPECT_COLOR_BIT, r->hiz_mips,
                                                       r->hiz_valid ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t post_ready = malphas_vk_post_is_ready(r);
    const uint32_t r_swap     = malphas_rg_add_resource(rg, MALPHAS_RG_RES_SWAPCHAIN, 1u, 0ULL, 65536ULL,
                                                        r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED);
    const uint32_t r_motion   = post_ready ? malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                        malphas_vk_post_motion_image(r), VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED) : UINT32_MAX;
    const uint32_t r_hdr      = post_ready ? malphas_rg_add_resource(rg, MALPHAS_RG_RES_IMAGE_COLOR, 1u, 0ULL, 65536ULL,
                                                        malphas_vk_post_hdr_image(r), VK_IMAGE_ASPECT_COLOR_BIT, 1u, VK_IMAGE_LAYOUT_UNDEFINED) : UINT32_MAX;

    const uint32_t p_scatter = malphas_rg_add_pass(rg, "SceneScatter", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_scatter, r_scene, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    uint32_t p_swarm = UINT32_MAX;
    if (r->swarm_count > 0u) {
        p_swarm = malphas_rg_add_pass(rg, "GpuSwarmStep", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, p_swarm, r_scene, MALPHAS_RG_USAGE_COMPUTE_RW);
    }
    uint32_t p_tlas = UINT32_MAX;
    if (r->rt_enabled && r->rt_tlas) {
        p_tlas = malphas_rg_add_pass(rg, "TlasBuild", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, p_tlas, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    }

    const uint32_t p_cull1   = malphas_rg_add_pass(rg, "HiZCullP1", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_cull1, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_cull1, r_ind_p1, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    if (r->hiz_valid) malphas_rg_pass_use(rg, p_cull1, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);

    const uint32_t p_vis1    = malphas_rg_add_pass(rg, "VisRasterP1", MALPHAS_RG_PASS_GRAPHICS, 1u);
    malphas_rg_pass_use(rg, p_vis1, r_ind_p1, MALPHAS_RG_USAGE_INDIRECT_READ);
    malphas_rg_pass_use(rg, p_vis1, r_scene, MALPHAS_RG_USAGE_VERTEX_READ);
    malphas_rg_pass_use(rg, p_vis1, r_vis, MALPHAS_RG_USAGE_COLOR_WRITE);
    malphas_rg_pass_use(rg, p_vis1, r_depth, MALPHAS_RG_USAGE_DEPTH_WRITE);

    const uint32_t p_hiz1    = malphas_rg_add_pass(rg, "HiZBuildP1", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_hiz1, r_depth, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_hiz1, r_hiz, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    const uint32_t p_cull2   = malphas_rg_add_pass(rg, "HiZCullP2", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_cull2, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_cull2, r_ind_p2, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    const uint32_t p_vis2    = malphas_rg_add_pass(rg, "VisRasterP2", MALPHAS_RG_PASS_GRAPHICS, 1u);
    malphas_rg_pass_use(rg, p_vis2, r_ind_p2, MALPHAS_RG_USAGE_INDIRECT_READ);
    malphas_rg_pass_use(rg, p_vis2, r_vis, MALPHAS_RG_USAGE_COLOR_WRITE);
    malphas_rg_pass_use(rg, p_vis2, r_depth, MALPHAS_RG_USAGE_DEPTH_WRITE);

    const uint32_t p_hiz2    = malphas_rg_add_pass(rg, "HiZBuildP2", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_hiz2, r_depth, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_hiz2, r_hiz, MALPHAS_RG_USAGE_COMPUTE_WRITE);

    uint32_t p_motion = UINT32_MAX, p_halfgb = UINT32_MAX;
    if (post_ready) {
        p_motion = malphas_rg_add_pass(rg, "MotionVecs", MALPHAS_RG_PASS_GRAPHICS, 1u);
        malphas_rg_pass_use(rg, p_motion, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, p_motion, r_motion, MALPHAS_RG_USAGE_COLOR_WRITE);
        p_halfgb = malphas_rg_add_pass(rg, "HalfGBuf", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, p_halfgb, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_halfgb, r_sirius, MALPHAS_RG_USAGE_COMPUTE_WRITE);
    }

    const uint32_t p_sir_inv = malphas_rg_add_pass(rg, "SiriusInvalidate", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_sir_inv, r_scene, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_sir_inv, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);

    const uint32_t p_sir_upd = malphas_rg_add_pass(rg, "SiriusUpdate", MALPHAS_RG_PASS_COMPUTE, 1u);
    malphas_rg_pass_use(rg, p_sir_upd, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
    if (post_ready) malphas_rg_pass_use(rg, p_sir_upd, r_motion, MALPHAS_RG_USAGE_COMPUTE_READ);
    malphas_rg_pass_use(rg, p_sir_upd, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);

    const uint32_t spec_ready = (post_ready && malphas_vk_spec_is_ready(r)) ? 1u : 0u;
    uint32_t p_shadow_ao = UINT32_MAX, p_specular = UINT32_MAX;
    if (spec_ready) {
        p_shadow_ao = malphas_rg_add_pass(rg, "ShadowAndRTAO", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, p_shadow_ao, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_shadow_ao, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_shadow_ao, r_motion, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_shadow_ao, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);
        p_specular = malphas_rg_add_pass(rg, "SpecularRT", MALPHAS_RG_PASS_COMPUTE, 1u);
        malphas_rg_pass_use(rg, p_specular, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_specular, r_hiz, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_specular, r_motion, MALPHAS_RG_USAGE_COMPUTE_READ);
        malphas_rg_pass_use(rg, p_specular, r_sirius, MALPHAS_RG_USAGE_COMPUTE_RW);
    }

    const uint32_t p_resolve = malphas_rg_add_pass(rg, post_ready ? "ResolveOpaque" : "ResolveAndUI", MALPHAS_RG_PASS_GRAPHICS, 1u);
    malphas_rg_pass_use(rg, p_resolve, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, p_resolve, r_hiz, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, p_resolve, r_sirius, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
    malphas_rg_pass_use(rg, p_resolve, post_ready ? r_hdr : r_swap, MALPHAS_RG_USAGE_COLOR_WRITE);

    const uint32_t taa_ready = (post_ready && malphas_vk_taa_is_ready(r)) ? 1u : 0u;
    uint32_t p_vol = UINT32_MAX, p_taa = UINT32_MAX, p_bloom = UINT32_MAX, p_exp = UINT32_MAX, p_tonemap = UINT32_MAX;
    if (post_ready) {
        if (taa_ready) {
            p_vol = malphas_rg_add_pass(rg, "Volumetrics", MALPHAS_RG_PASS_COMPUTE, 1u);
            malphas_rg_pass_use(rg, p_vol, r_sirius, MALPHAS_RG_USAGE_COMPUTE_READ);
            malphas_rg_pass_use(rg, p_vol, r_motion, MALPHAS_RG_USAGE_COMPUTE_READ);
            p_taa = malphas_rg_add_pass(rg, "TemporalAA", MALPHAS_RG_PASS_GRAPHICS, 1u);
            malphas_rg_pass_use(rg, p_taa, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, p_taa, r_motion, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, p_taa, r_depth, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            malphas_rg_pass_use(rg, p_taa, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            p_bloom = malphas_rg_add_pass(rg, "Bloom", MALPHAS_RG_PASS_GRAPHICS, 1u);
            malphas_rg_pass_use(rg, p_bloom, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
            if (!r->exposure.fixed) {
                p_exp = malphas_rg_add_pass(rg, "AutoExposure", MALPHAS_RG_PASS_COMPUTE, 1u);
                malphas_rg_pass_use(rg, p_exp, r_vis, MALPHAS_RG_USAGE_COMPUTE_READ);
            }
        }
        p_tonemap = malphas_rg_add_pass(rg, "TonemapAndUI", MALPHAS_RG_PASS_GRAPHICS, 1u);
        malphas_rg_pass_use(rg, p_tonemap, r_hdr, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, p_tonemap, r_vis, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, p_tonemap, r_sirius, MALPHAS_RG_USAGE_FRAGMENT_SAMPLED);
        malphas_rg_pass_use(rg, p_tonemap, r_swap, MALPHAS_RG_USAGE_COLOR_WRITE);
    }

    const uint32_t p_present = malphas_rg_add_pass(rg, "Present", MALPHAS_RG_PASS_TRANSFER, 1u);
    malphas_rg_pass_use(rg, p_present, r_swap, (capture_buf.buf || r->headless) ? MALPHAS_RG_USAGE_TRANSFER_SRC : MALPHAS_RG_USAGE_PRESENT);

    malphas_rg_compile(rg);

    /* Pass 0: Scene Scatter (UploadRing[fi] -> DEVICE_LOCAL Xform + Meta + DirtyWorldAabbs) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_scatter);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_scatter].ts_begin, 0u);
    if (dirty_count > 0u) {
        ScatterPushConstantsGPU spc;
        memset(&spc, 0, sizeof(spc));
        spc.bda_upload_ring = r->buf_upload_ring[fi].bda;
        spc.bda_inst_xform  = r->buf_inst_xform.bda;
        spc.bda_inst_meta   = r->buf_inst_meta.bda;
        spc.bda_dirty_aabbs = r->buf_dirty_aabbs.bda;
        spc.bda_mesh_assets = r->buf_mesh_assets.bda;
        spc.packet_count    = dirty_count;
        spc.max_instances   = inst_cap;
        spc.max_mesh_assets = MAX_MESH_ASSETS;
        spc.max_dirty_aabbs = DIRTY_AABB_CAPACITY;
        spc.bda_sirius_globals = pc.bda_sirius_globals;
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->scatter_pipe);
        r->cmd_push_constants(cb, r->scatter_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
        r->cmd_dispatch(cb, (dirty_count + 63u) / 64u, 1u, 1u);
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_scatter].ts_end, 1u);

    /* Opt-In Pass: Hybrid GPU_SWARM Compute ECS (strictly 0 dispatches when swarm_count == 0) */
    if (p_swarm != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_swarm);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_swarm].ts_begin, 0u);
        malphas_vk_swarm_record_pass(
            r, cb, fi, (uint32_t)frame->frame_index,
            frame->dt_seconds > 0.0f ? frame->dt_seconds : 0.016f,
            (float)frame->frame_index * 0.016f
        );
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_swarm].ts_end, 1u);
    }
    if (malphas_vk_skin_active_count(r) > 0u) malphas_vk_skin_record(r, cb, fi, (float)frame->frame_index * 0.016f);
    r->rt_tlas_instances = 0u;
    if (p_tlas != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_tlas);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_tlas].ts_begin, 0u);
        malphas_vk_rt_record_tlas_build(r, cb, ray_slots);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_tlas].ts_end, 1u);
    }

    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_cull1);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_cull1].ts_begin, 0u);
    malphas_vk_hiz_record_cull(r, cb, fi, draw_instances, 0u, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_cull1].ts_end, 1u);

    /* Pass 2: Visibility Buffer Raster — Phase 1 (1 CPU Indirect-Count Draw Call) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_vis1);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vis1].ts_begin, 0u);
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
    dep_att.storeOp                       = VK_ATTACHMENT_STORE_OP_STORE;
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

    VkViewport vp_3d = { (float)vp_x, (float)vp_y, (float)vp_w, (float)vp_h, 0.0f, 1.0f };
    VkRect2D   sc_3d = { { (int32_t)vp_x, (int32_t)vp_y }, { vp_w, vp_h } };

    r->cmd_begin_rendering(cb, &ri1);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_3d);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_bind_index_buf(cb, r->buf_indices.buf, 0ULL, VK_INDEX_TYPE_UINT32);
    r->cmd_push_constants(cb, r->vis_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc);
    r->cmd_draw_indexed_indirect_count(
        cb, r->buf_indirect_p1.buf, 0ULL, r->buf_draw_counts[fi].buf, 0ULL,
        inst_cap, (uint32_t)sizeof(VkDrawIndexedIndirectCommand)
    );
    r->cmd_end_rendering(cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vis1].ts_end, 1u);

    /* Pass 3: Hi-Z Depth Pyramid Build (Phase 1 Occluders) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_hiz1);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_hiz1].ts_begin, 0u);
    malphas_vk_hiz_record_build(r, cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_hiz1].ts_end, 1u);

    /* Pass 4: 2-Phase Hi-Z Indirect Cull — Phase 2 (Disocclusion Rescue) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_cull2);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_cull2].ts_begin, 0u);
    malphas_vk_hiz_record_cull(r, cb, fi, draw_instances, 1u, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_cull2].ts_end, 1u);

    /* Pass 5: Visibility Buffer Raster — Phase 2 (2nd CPU Indirect-Count Draw Call, LOAD_OP_LOAD) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_vis2);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vis2].ts_begin, 0u);
    vis_att.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;
    dep_att.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;
    r->cmd_begin_rendering(cb, &ri1);
    r->cmd_set_viewport(cb, 0u, 1u, &vp_3d);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->vis_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_bind_index_buf(cb, r->buf_indices.buf, 0ULL, VK_INDEX_TYPE_UINT32);
    r->cmd_push_constants(cb, r->vis_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc);
    r->cmd_draw_indexed_indirect_count(
        cb, r->buf_indirect_p2.buf, 0ULL, r->buf_draw_counts[fi].buf, 4ULL,
        inst_cap, (uint32_t)sizeof(VkDrawIndexedIndirectCommand)
    );
    r->cmd_end_rendering(cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vis2].ts_end, 1u);

    /* Pass 6: Hi-Z Pyramid Refresh (Final Depth -> Next Frame Phase 1 Occluders) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_hiz2);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_hiz2].ts_begin, 0u);
    malphas_vk_hiz_record_build(r, cb);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_hiz2].ts_end, 1u);

    /* Passes 6b & 6c: Full-Res Motion Vectors + Half-Res Packed G-Buffer (SiriusCore) */
    if (p_motion != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_motion);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_motion].ts_begin, 0u);
        malphas_vk_post_record_motion(r, cb, &pc, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_motion].ts_end, 1u);
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_halfgb);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_halfgb].ts_begin, 0u);
        malphas_vk_post_record_half_gbuf(r, cb, &pc);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_halfgb].ts_end, 1u);
    }

    /* Passes 7 & 8: Sirius Soft Invalidation, Tier 0 SDF Clipmap, World Cache, ReSTIR PT & Denoiser */
    malphas_vk_sirius_record_passes(
        r, cb, fi, &pc, frame, dirty_count, ray_slots, p_sir_inv, p_sir_upd
    );
    if (p_shadow_ao != UINT32_MAX) {
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_shadow_ao);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_shadow_ao].ts_begin, 0u);
        malphas_vk_spec_record_shadow_ao(r, cb, &pc, frame);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_shadow_ao].ts_end, 1u);
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_specular);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_specular].ts_begin, 0u);
        malphas_vk_spec_record_specular(r, cb, &pc, frame);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_specular].ts_end, 1u);
    }

    /* Pass 9: Linear HDR Visibility Resolve (hdr_scene when SiriusCore active, else swapchain fallback) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_resolve);
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_resolve].ts_begin, 0u);
    VkRenderingAttachmentInfo res_att;
    memset(&res_att, 0, sizeof(res_att));
    res_att.sType                       = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO;
    res_att.imageView                   = post_ready ? malphas_vk_post_hdr_view(r) : r->swap_views[img_idx];
    res_att.imageLayout                 = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    res_att.loadOp                      = VK_ATTACHMENT_LOAD_OP_CLEAR;
    res_att.storeOp                     = VK_ATTACHMENT_STORE_OP_STORE;
    res_att.clearValue.color.float32[0] = r->outdoor_sky ? 0.56f : 0.043f; res_att.clearValue.color.float32[1] = r->outdoor_sky ? 0.74f : 0.047f;
    res_att.clearValue.color.float32[2] = r->outdoor_sky ? 0.93f : 0.063f; res_att.clearValue.color.float32[3] = 1.00f;

    VkRenderingInfo ri2;
    memset(&ri2, 0, sizeof(ri2));
    ri2.sType = VK_STRUCTURE_TYPE_RENDERING_INFO;
    ri2.renderArea.extent.width = r->width; ri2.renderArea.extent.height = r->height;
    ri2.layerCount = 1u; ri2.colorAttachmentCount = 1u; ri2.pColorAttachments = &res_att;

    r->cmd_begin_rendering(cb, &ri2);
    VkViewport vp_full = { 0.0f, 0.0f, (float)r->width, (float)r->height, 0.0f, 1.0f };
    VkRect2D   sc_full = { { 0, 0 }, { r->width, r->height } };
    r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
    r->cmd_set_scissor(cb, 0u, 1u, &sc_3d);
    r->local_shadow_rt = r->resolve_rt_pipe && scene_slots && r->rt_tlas_instances == scene_slots &&
                         needs_local_shadows(env);
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->local_shadow_rt ? r->resolve_rt_pipe : r->resolve_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->resolve_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->resolve_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 128u, &pc);
    r->cmd_draw(cb, 3u, 1u, 0u, 0u);
    r->cmd_end_rendering(cb);
    if (post_ready) {
        malphas_vk_spec_record_forward_alpha(r, cb, &pc, vp_x, vp_y, vp_w, vp_h);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_resolve].ts_end, 1u);
        if (taa_ready) {
            malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_vol);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vol].ts_begin, 0u);
            malphas_vk_taa_record_volumetrics(r, cb, &pc, frame, vp_x, vp_y, vp_w, vp_h);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_vol].ts_end, 1u);
            malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_taa);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_taa].ts_begin, 0u);
            malphas_vk_taa_record_taa(r, cb, &pc, frame, vp_x, vp_y, vp_w, vp_h);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_taa].ts_end, 1u);
            malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_bloom);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_bloom].ts_begin, 0u);
            malphas_vk_taa_record_bloom(r, cb, &pc, frame, vp_x, vp_y, vp_w, vp_h);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_bloom].ts_end, 1u);
        }
        if (p_exp != UINT32_MAX) {
            malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_exp);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_exp].ts_begin, 0u);
            malphas_vk_taa_record_exposure(r, cb, &pc, frame, vp_x, vp_y, vp_w, vp_h);
            malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_exp].ts_end, 1u);
        }
        malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_tonemap);
        malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[p_tonemap].ts_begin, 0u);
        malphas_vk_post_record_tonemap(r, cb, img_idx, &pc, vp_x, vp_y, vp_w, vp_h);
        res_att.imageView = r->swap_views[img_idx];
    }

    uint32_t ui_cnt = frame->ui_primitive_count;
    if (ui_cnt > UI_BUFFER_CAPACITY) ui_cnt = UI_BUFFER_CAPACITY;
    if (ui_cnt > 0u) {
        uint32_t bd_slot = malphas_vk_ui_backdrop_record(r, cb, (uint64_t)r->swap_images[img_idx]);
        res_att.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;
        r->cmd_begin_rendering(cb, &ri2);
        UIPushGPU uip = { r->buf_ui[fi].bda + UI_FRAME_HEADER_BYTES, 1.0f / (float)r->width, 1.0f / (float)r->height,
                          frame->mouse_x, frame->mouse_y, frame->dpi_scale > 0.1f ? frame->dpi_scale : 1.0f, bd_slot };
        r->cmd_set_viewport(cb, 0u, 1u, &vp_full);
        r->cmd_set_scissor(cb, 0u, 1u, &sc_full);
        r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_pipe);
        r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, r->ui_layout, 0u, 1u, &r->desc_set, 0u, NULL);
        r->cmd_push_constants(cb, r->ui_layout, VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT, 0u, 32u, &uip);
        r->cmd_draw(cb, 6u, ui_cnt, 0u, 0u);
        r->cmd_end_rendering(cb);
    }
    malphas_vk_rg_write_timestamp(r, cb, fi, rg->passes[post_ready ? p_tonemap : p_resolve].ts_end, 1u);

    /* Pass 10: Present (or optional framebuffer capture -> Present) */
    malphas_vk_rg_emit_pass_barriers(r, cb, rg, p_present);
    if (capture_buf.buf) {
        VkBufferImageCopy bic;
        memset(&bic, 0, sizeof(bic));
        bic.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        bic.imageSubresource.layerCount = 1u;
        bic.imageExtent.width           = r->width;
        bic.imageExtent.height          = r->height;
        bic.imageExtent.depth           = 1u;
        r->cmd_copy_img_to_buf(cb, r->swap_images[img_idx], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, capture_buf.buf, 1u, &bic);
        if (!r->headless) {
            VkImageMemoryBarrier2 bc;
            malphas_vk_fill_image_barrier2(&bc, r->swap_images[img_idx], VK_IMAGE_ASPECT_COLOR_BIT,
                VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
                VK_PIPELINE_STAGE_2_NONE, VK_ACCESS_2_NONE,
                VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
            VkDependencyInfo depc = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 0u, NULL, 0u, NULL, 1u, &bc };
            r->cmd_barrier2(cb, &depc);
        }
    }

    r->end_cmd_buf(cb);

    VkFlags wait_stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType              = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1u;
    si.pCommandBuffers    = &cb;
    if (!r->headless) {
        si.waitSemaphoreCount = 1u; si.pWaitSemaphores = &r->sem_acquire[fi]; si.pWaitDstStageMask = &wait_stage;
        si.signalSemaphoreCount = 1u; si.pSignalSemaphores = &r->sem_render[img_idx];
    }
    if (r->queue_submit(r->queue, 1u, &si, r->fence[fi]) != VK_SUCCESS) {
        if (capture_buf.buf) malphas_vk_destroy_bda_buffer(r, &capture_buf);
        return -3;
    }
    if (r->pak_inst_count) {
        ++r->scene_frames;
        const uint32_t submitted = r->rt_enabled ? r->rt_tlas_instances : r->sdf_instances;
        if (submitted != r->pak_inst_count) r->last_partial_frame = r->scene_frames;
    }
    r->frame_submitted[fi] = 1u;
    malphas_vk_rg_record_submitted_plan(r, fi, (post_ready ? p_tonemap : p_resolve) + 1u);
    r->scene_buffers_cleared       = 1u;
    r->hiz_valid                   = 1u;
    if (dirty_count > 0u) r->scene_seeded = 1u;
    if (do_atlas_upload) { r->ui_atlas_upload_pending = 0u; r->ui_atlas_initialized = 1u; }

    int32_t cap_rc = 0;
    if (capture_buf.buf) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        read_completed_frame_telemetry(r, fi, caps);
        cap_rc = malphas_vk_write_ppm(capture_ppm_path, (const uint8_t*)capture_buf.mapped, r->width, r->height, r->swap_format);
        malphas_vk_destroy_bda_buffer(r, &capture_buf);
    }
    if (!r->headless) {
        VkPresentInfoKHR pi = {0};
        pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
        pi.waitSemaphoreCount = 1u; pi.pWaitSemaphores = &r->sem_render[img_idx];
        pi.swapchainCount = 1u; pi.pSwapchains = &r->swapchain; pi.pImageIndices = &img_idx;
        VkResult pres = r->queue_present(r->queue, &pi);
        if (pres == VK_ERROR_OUT_OF_DATE_KHR || pres == VK_SUBOPTIMAL_KHR) malphas_vk_build_swapchain_resources(r, r->width, r->height);
    }
    return cap_rc != 0 ? -4 : 0;
}

void malphas_vk_renderer_destroy(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return;
    if (r->device && r->device_wait_idle) r->device_wait_idle(r->device);
    if (getenv("MALPHAS_GPU_TELEMETRY") != NULL) {
        MalphasVramStats vst;
        malphas_vram_get_stats(&r->vram, &vst);
        if (r->exposure.fixed) {
            fprintf(stderr, "BENCH_EXPOSURE | mode=fixed ev100=%.9g multiplier=%.9g\n",
                    r->exposure.ev100, exp2f(-r->exposure.ev100));
        } else {
            fprintf(stderr, "BENCH_EXPOSURE | mode=auto\n");
        }
        fprintf(stderr, "BENCH_LIGHTS | local=%u disabled=%u\n", r->last_light_count, r->no_local_lights);
        fprintf(stderr, "LOCAL_SHADOWS | resolve_rt=%u\n", r->local_shadow_rt);
        fprintf(stderr, "SCENE_COVERAGE | sdf=%u frames=%u last_partial=%u\n",
                r->sdf_instances, r->scene_frames, r->last_partial_frame);
        fprintf(stderr, "RT_SCENE | packed=%u seeded=%u tlas=%u capacity=%u\n",
                r->pak_inst_count, r->pak_insts_seeded, r->rt_tlas_instances, r->rt_tlas_capacity);
        fprintf(stderr,
                "GPU_TELEMETRY | vram_used=%.2fMiB vram_res=%.2fMiB blocks=%u allocs=%u frag=%.3f | "
                "rg_passes=%u rg_gpu=%.1fus | swarm=%u(evts=%u) pbr_tex=%u rt=%u(blas=%u) | hiz_p1=%u hiz_p2=%u frust_cull=%u hiz_occ=%u",
                (double)vst.used_bytes / (1024.0 * 1024.0), (double)vst.reserved_bytes / (1024.0 * 1024.0),
                vst.active_blocks, vst.active_allocations, vst.fragmentation_ratio,
                r->rg_timings.pass_count, r->rg_timings.total_gpu_us, r->swarm_count,
                malphas_vk_swarm_last_event_count(r), r->pbr_tex_count, r->rt_enabled, r->rt_blas_count,
                r->rg_timings.draw_p1_count, r->rg_timings.draw_p2_count, r->rg_timings.frustum_culled, r->rg_timings.hiz_occluded);
        for (uint32_t p = 0u; p < r->rg_timings.pass_count && p < r->rg_plan.pass_count; ++p) {
            fprintf(stderr, " %s=%.1fus", r->rg_plan.passes[p].name, r->rg_timings.pass_us[p]);
        }
        fputc('\n', stderr);
    }
    if (r->device) {
        malphas_vk_destroy_swapchain_resources(r);
        malphas_vk_destroy_ui_atlas(r);
        malphas_vk_destroy_renderer_buffers(r);
        malphas_vk_destroy_pipelines(r);
        malphas_vk_taa_destroy(r); malphas_vk_spec_destroy(r); malphas_vk_post_destroy(r);
        malphas_vk_sirius_destroy(r); malphas_vk_ibl_destroy(r); malphas_vk_skin_destroy(r);
        malphas_vk_bindless_destroy(r);
        if (r->desc_pool)   r->destroy_desc_pool(r->device, r->desc_pool, NULL);
        if (r->desc_layout) r->destroy_desc_layout(r->device, r->desc_layout, NULL);
        malphas_vram_destroy(&r->vram);
        malphas_vk_destroy_sync_and_cmds(r);
        if (r->destroy_device) r->destroy_device(r->device, NULL);
    }
    if (r->surface && r->destroy_surface) r->destroy_surface(r->instance, r->surface, NULL);
    free(r);
}
