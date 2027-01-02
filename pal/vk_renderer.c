#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int32_t malphas_vk_renderer_create_finish(
    MalphasVkRenderer* r, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, const char* pak_path, void** out_renderer
) {
    int32_t rc = malphas_vk_create_descriptors(r);
    if (rc == 0) rc = malphas_vk_alloc_renderer_buffers(r, caps);
    if (rc == 0 && malphas_vk_create_ui_atlas(r, UI_ATLAS_DEFAULT_W, UI_ATLAS_DEFAULT_H, VK_FORMAT_R8G8B8A8_UNORM) != 0) rc = -15;
    if (rc == 0) {
        if (malphas_vk_mesh_pool_init(r, pak_path) != 0) rc = -15;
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
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, NULL, out_renderer);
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
    return malphas_vk_renderer_create_finish(r, caps, width, height, shader_dir, NULL, out_renderer);
}

int32_t malphas_vk_renderer_create_headless(
    MalphasVkRuntime* rt, MalphasVkCaps* caps, uint32_t width, uint32_t height,
    const char* shader_dir, void** out_renderer
) {
    return malphas_vk_renderer_create_headless_pak(rt, caps, width, height, shader_dir, NULL, out_renderer);
}

int32_t malphas_vk_renderer_resize(void* renderer, uint32_t width, uint32_t height) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r || width == 0u || height == 0u) return -1;
    return malphas_vk_build_swapchain_resources(r, width, height);
}

static void finish_completed_frame(MalphasVkRenderer* r, uint32_t fi, MalphasVkCaps* caps) {
    malphas_vk_capture_slot_completed(r, fi);
    if (r->ui_atlas_copy_slot == fi + 1u) { /* The next upload creates the staging buffer again. */
        malphas_vk_destroy_bda_buffer(r, &r->buf_ui_atlas_staging);
        r->ui_atlas_copy_slot = 0u;
    }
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
        finish_completed_frame(r, fi, caps);
    }
    malphas_vk_begin_surfaces(r, fi);
    if (caps && r->instance_capacity > 0u) {
        caps->max_gpu_instances = r->instance_capacity;
    }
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
    r->no_sun = bench->no_sun;
    r->no_local_lights = bench->no_local_lights;
    r->exposure = bench->exposure;
    r->sun_override_active = bench->sun_override;
    if (bench->sun_override) memcpy(r->sun_override_dir, bench->sun_dir, sizeof(r->sun_override_dir));
    if (bench->particle_burst) {
        const MalphasParticleEmitter burst = {
            .pos = { 0.0f, 1.8f, 0.0f }, .radius = 0.05f, .dir = { 0.0f, 1.0f, 0.0f }, .speed = 5.0f,
            .color = { 9.0f, 3.6f, 0.9f }, .size = 0.012f, .spread = 0.6f, .lifetime = 4.0f, .gravity = 9.81f,
            .drag = 0.4f, .restitution = 0.5f, .floor_y = 0.0f, .stretch = 0.02f, .count = bench->particle_burst
        };
        if (malphas_vk_particles_emit(r, &burst) != 0) fprintf(stderr, "warn: --particles %u rejected\n", burst.count);
    }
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
    const uint8_t* rgba = (const uint8_t*)rgba_ptr;
    const size_t texels = (size_t)w * (size_t)h;
    /* One byte per texel if the channels match. A portability-subset device may lack the view swizzle that R8 needs. */
    uint32_t one_channel = !r->rt->has_portability_subset;
    for (size_t i = 0u; one_channel && i < texels; ++i) {
        const uint8_t* t = rgba + i * 4u;
        one_channel = t[0] == t[1] && t[0] == t[2] && t[0] == t[3];
    }
    const int32_t fmt = one_channel ? VK_FORMAT_R8_UNORM : VK_FORMAT_R8G8B8A8_UNORM;
    if (w != r->ui_atlas_w || h != r->ui_atlas_h || fmt != r->ui_atlas_format || !r->buf_ui_atlas_staging.mapped) {
        if (malphas_vk_create_ui_atlas(r, w, h, fmt) != 0) return -2;
    }
    uint8_t* staging = (uint8_t*)r->buf_ui_atlas_staging.mapped;
    if (one_channel) {
        for (size_t i = 0u; i < texels; ++i) staging[i] = rgba[i * 4u];
    } else {
        memcpy(staging, rgba, texels * 4u);
    }
    r->ui_atlas_upload_pending = 1u;
    r->ui_atlas_copy_slot = 0u; /* The wait above ended the last copy. The buffer now holds the next one. */
    return 0;
}

/* Direction toward the sun: --sun, then the angles of the scene, then the default. */
static void sun_direction(const MalphasVkRenderer* r, const CameraDataGPU* cam, float out[3]) {
    const GpuLightEnvHeader32* env = (const GpuLightEnvHeader32*)(cam + 1);
    if (r->sun_override_active) {
        memcpy(out, r->sun_override_dir, sizeof(r->sun_override_dir));
    } else if (env->flags & 8u) { /* ENV_FLAG_SUN_ANGLES in scene_components.mojo */
        const float az = cam->sun_azimuth_deg * 0.01745329f, el = cam->sun_elevation_deg * 0.01745329f;
        out[0] = cosf(el) * sinf(az);
        out[1] = sinf(el);
        out[2] = cosf(el) * cosf(az);
    } else {
        out[0] = -0.70f; out[1] = 0.52f; out[2] = 0.48f;
    }
}

static void pack_frame_constants(
    MalphasVkRenderer*        r,
    const MalphasFrameState*  frame,
    CameraDataGPU*            cam,
    uint32_t                  fi,
    uint32_t                  selected_entity_id,
    uint32_t                  show_guides_overlay,
    uint32_t                  dirty_count,
    uint32_t                  draw_instances,
    uint32_t                  inst_cap,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h,
    FramePushConstants128GPU* out_pc
) {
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
    r->voxel_boxes[fi]          = malphas_vk_swarm_take_boxes(r, fi, dirty_count * 2u);
    sg->dirty_aabb_count        = dirty_count * 2u + r->voxel_boxes[fi]; /* past DIRTY_AABB_CAPACITY some are missing */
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

    memset(out_pc, 0, sizeof(*out_pc));
    out_pc->bda_camera              = r->buf_camera[fi].bda;
    out_pc->bda_instances           = r->buf_inst_xform.bda;
    out_pc->bda_inst_meta           = r->buf_inst_meta.bda;
    out_pc->bda_light_guides        = r->buf_guides.bda;
    out_pc->bda_mesh_assets         = r->buf_mesh_assets.bda;
    out_pc->bda_sirius_globals      = r->buf_sirius_globals[fi].bda;
    out_pc->bda_pick_readback       = r->buf_pick[fi].bda;
    out_pc->fb_width                = r->width;
    out_pc->fb_height               = r->height;
    out_pc->frame_index             = (uint32_t)frame->frame_index;
    out_pc->ui_primitive_count      = frame->ui_primitive_count;
    out_pc->light_guide_bucket_mask = (GUIDE_BUFFER_CAP / 4u) - 1u;
    out_pc->ray_tier                = r->rt_enabled;
    out_pc->sirius_guiding_enabled  = frame->sirius_guiding_enabled;
    out_pc->cursor_packed_xy        = (cx & 0xFFFFu) | ((cy & 0xFFFFu) << 16u);
    sun_direction(r, cam, out_pc->sun_dir);
    out_pc->sun_illuminance_lux     = 80000.0f;
    out_pc->exposure_ev100          = 0.0f;
    out_pc->pad[0]                  = selected_entity_id;
    out_pc->pad[1]                  = show_guides_overlay;
    out_pc->pad[2]                  = (vp_x & 0xFFFFu) | (((vp_y + vp_h) & 0xFFFFu) << 16u);
}

static void prepare_frame_inputs(
    MalphasVkRenderer*        r,
    const MalphasFrameState*  frame,
    uint32_t                  fi,
    uint32_t                  selected_entity_id,
    uint32_t                  show_guides_overlay,
    uint32_t                  vp_x,
    uint32_t                  vp_y,
    uint32_t                  vp_w,
    uint32_t                  vp_h,
    GpuLightEnvHeader32**     out_env,
    FramePushConstants128GPU* out_pc,
    uint32_t*                 out_dirty_count,
    uint32_t*                 out_draw_instances,
    uint32_t*                 out_ray_slots,
    uint32_t*                 out_inst_cap
) {
    CameraDataGPU* cam = (CameraDataGPU*)r->buf_camera[fi].mapped;
    if ((frame->frame_flags & MALPHAS_FRAME_FLAG_CAMERA_WRITTEN) == 0u) {
        malphas_vk_make_camera_view_proj((float)vp_w / (float)vp_h, 0.3f, 2.55f, 6.2f, cam->view_proj);
        cam->cam_local_m[0] = 0.3f; cam->cam_local_m[1] = 2.55f; cam->cam_local_m[2] = 6.2f;
    }

    /* The Player fills the mapped camera and light list before this frame is recorded. */
    GpuLightEnvHeader32* env = (GpuLightEnvHeader32*)((unsigned char*)cam + sizeof(CameraDataGPU));
    malphas_vk_mesh_apply_lights(r, env);
    if (r->no_local_lights) env->light_count = 0u;
    if (r->no_sun) {
        env->flags |= 2u; /* ENV_FLAG_AMBIENT makes explicit zero sun intensity meaningful. */
        env->sun_intensity = 0.0f;
    }
    r->last_light_count = env->light_count;
    malphas_bench_apply_exposure(&r->exposure, &env->flags, &env->exposure_ev100);
    *out_env = env;

    ((uint32_t*)r->buf_pick[fi].mapped)[0] = 0u;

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

    pack_frame_constants(
        r, frame, cam, fi, selected_entity_id, show_guides_overlay,
        dirty_count, draw_instances, inst_cap, vp_x, vp_y, vp_w, vp_h, out_pc
    );
    *out_dirty_count    = dirty_count;
    *out_draw_instances = draw_instances;
    *out_ray_slots      = ray_slots;
    *out_inst_cap       = inst_cap;
}

static uint32_t record_frame_preamble(MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi) {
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
        VK_PIPELINE_STAGE_2_TRANSFER_BIT | VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT |
            VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT |
            VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
        VK_ACCESS_2_TRANSFER_WRITE_BIT | VK_ACCESS_2_SHADER_STORAGE_READ_BIT |
            VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT | VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT
    };
    if (r->rt_enabled) {
        /* The previous frame's BLAS refit and TLAS build share scratch, inputs and structures with this one. */
        mb_pre.srcStageMask  |= VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
        mb_pre.srcAccessMask |= VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR;
        mb_pre.dstStageMask  |= VK_PIPELINE_STAGE_2_ACCELERATION_STRUCTURE_BUILD_BIT_KHR;
        mb_pre.dstAccessMask |= VK_ACCESS_2_ACCELERATION_STRUCTURE_READ_BIT_KHR | VK_ACCESS_2_ACCELERATION_STRUCTURE_WRITE_BIT_KHR;
    }
    VkDependencyInfo dep_pre = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb_pre, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep_pre);
    return do_atlas_upload;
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
    if (r->swap_count == 0u && malphas_vk_build_swapchain_resources(r, r->width, r->height) != 0) return -2;

    const uint32_t fi = (uint32_t)(frame->frame_index & 1ULL);
    if (r->frame_submitted[fi] && !r->slot_waited[fi]) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        finish_completed_frame(r, fi, caps);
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

    GpuLightEnvHeader32* env = NULL;
    FramePushConstants128GPU pc;
    uint32_t dirty_count = 0u, draw_instances = 0u, ray_slots = 0u, inst_cap = 0u;
    prepare_frame_inputs(
        r, frame, fi, selected_entity_id, show_guides_overlay, vp_x, vp_y, vp_w, vp_h,
        &env, &pc, &dirty_count, &draw_instances, &ray_slots, &inst_cap
    );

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
    const uint32_t capture_region = malphas_vk_capture_prepare(r);

    VkCommandBuffer cb = r->cmd_buf[fi];
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    r->begin_cmd_buf(cb, &cbbi);
    malphas_vk_rg_begin_timestamps(r, cb, fi);

    const uint32_t do_atlas_upload = record_frame_preamble(r, cb, fi);
    MalphasVkFramePasses fp;
    malphas_vk_build_frame_graph(r, img_idx, capture_buf.buf != 0 || capture_region, &fp);
    malphas_vk_record_geometry_passes(r, cb, fi, frame, &pc, &fp, dirty_count, draw_instances, ray_slots, inst_cap, vp_x, vp_y, vp_w, vp_h);
    malphas_vk_record_shading_and_ui_passes(r, cb, fi, img_idx, frame, env, &pc, &fp, dirty_count, ray_slots, vp_x, vp_y, vp_w, vp_h, capture_buf.buf, capture_region);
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
    malphas_vk_capture_submitted(r, fi);
    malphas_vk_rg_record_submitted_plan(r, fi, (fp.post_ready ? fp.p_tonemap : fp.p_resolve) + 1u);
    r->scene_buffers_cleared = 1u;
    r->hiz_valid             = 1u;
    if (dirty_count > 0u) r->scene_seeded = 1u;
    if (do_atlas_upload) { r->ui_atlas_upload_pending = 0u; r->ui_atlas_initialized = 1u; r->ui_atlas_copy_slot = fi + 1u; }

    int32_t cap_rc = 0;
    if (capture_buf.buf) {
        r->wait_fences(r->device, 1u, &r->fence[fi], VK_TRUE, UINT64_MAX);
        finish_completed_frame(r, fi, caps);
        cap_rc = malphas_vk_write_ppm(capture_ppm_path, (const uint8_t*)capture_buf.mapped, r->width, r->height, r->swap_format);
        malphas_vk_destroy_bda_buffer(r, &capture_buf);
    }
    if (!r->headless) {
        VkPresentInfoKHR pi = {0};
        pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
        pi.waitSemaphoreCount = 1u; pi.pWaitSemaphores = &r->sem_render[img_idx];
        pi.swapchainCount = 1u; pi.pSwapchains = &r->swapchain; pi.pImageIndices = &img_idx;
        VkResult pres = r->queue_present(r->queue, &pi);
        if (pres == VK_ERROR_OUT_OF_DATE_KHR || (pres == VK_SUBOPTIMAL_KHR && !r->swap_rotated)) {
            malphas_vk_build_swapchain_resources(r, r->width, r->height);
        }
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
        if (malphas_vk_particles_active(r)) fprintf(stderr, "GPU_PARTICLES | alive=%u\n", malphas_vk_particles_alive(r));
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
