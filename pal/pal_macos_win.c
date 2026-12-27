#if defined(__APPLE__) || defined(MALPHAS_TEST_MACOS_PAL)

#if !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_macos_win.h"
#include "stolas_macos.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

_Static_assert(sizeof(StolasInputEvent) == sizeof(MalphasInputEvent), "InputEvent ABI mismatch");

static double macos_monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int32_t malphas_macos_run_workbench(const MalphasMacosRunDesc* d) {
    if (!d || !d->host || !d->vk_rt || !d->vk_caps || !d->frame || !d->tick_fn) return -1;
    if (d->pak_path && d->pak_path[0] != '\0') (void)setenv("MALPHAS_PAK", d->pak_path, 1);

    StolasMacosWindow win;
    memset(&win, 0, sizeof(win));
    void* vk_renderer = NULL;
    int use_headless = 0, have_window = 0;
    uint32_t max_frames = d->max_frames;

    if (d->headless_ren) {
        if (d->vk_rc != 0) return d->vk_rc;
        const int32_t rrc = malphas_vk_renderer_create_headless(
            d->vk_rt, d->vk_caps, d->req_w, d->req_h, d->shader_dir, &vk_renderer);
        if (rrc != 0) {
            fprintf(stderr, "error: headless Vulkan renderer init failed (rc=%d, shaders=%s)\n", rrc, d->shader_dir);
            if (vk_renderer) malphas_vk_renderer_destroy(vk_renderer);
            return rrc;
        }
        if (!vk_renderer) return -2;
        use_headless = 1;
        have_window = 1;
        if (max_frames == 0u) max_frames = 3u;
    } else if (d->vk_rc == 0 && d->vk_rt->has_metal_surface != 0u) {
        if (stolas_macos_open(&win, d->req_w, d->req_h, d->title) == STOLAS_OK) {
            const int32_t rrc = malphas_vk_renderer_create_metal(
                d->vk_rt, d->vk_caps, win.metal_layer, win.width, win.height, d->shader_dir, &vk_renderer);
            if (rrc == 0 && vk_renderer) {
                have_window = 1;
            } else {
                fprintf(stderr, "error: Vulkan renderer init failed (rc=%d, shaders=%s)\n", rrc, d->shader_dir);
                if (vk_renderer) malphas_vk_renderer_destroy(vk_renderer);
                stolas_macos_close(&win);
                return rrc != 0 ? rrc : -2;
            }
        }
    }
    if (!have_window || !vk_renderer) {
        fprintf(stderr, "error: cannot open a window (has_metal_surface=%u)\n", d->vk_rt->has_metal_surface);
        return -2;
    }

    if (d->swarm_n > 0u) (void)malphas_vk_renderer_set_swarm(vk_renderer, d->swarm_n, d->swarm_mode);
    if (d->bench) {
        malphas_vk_renderer_set_env(vk_renderer, d->bench);
        if (d->bench->hdri_path) (void)malphas_vk_renderer_load_hdri(vk_renderer, d->shader_dir, d->bench->hdri_path);
    }
    if (d->io_table) d->io_table->render_table_ptr = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(vk_renderer, malphas_vk_renderer_import_glb);

    MalphasBenchStats stats;
    MalphasBenchClock bench_clock;
    memset(&bench_clock, 0, sizeof(bench_clock));
    malphas_bench_stats_init(&stats, d->bench ? d->bench->bench_frames : 0u);
    StolasInputEvent events[64];
    uint32_t win_w = use_headless ? d->req_w : win.width;
    uint32_t win_h = use_headless ? d->req_h : win.height;
    const double t_start = macos_monotonic_sec();
    double t_prev = t_start;
    uint32_t rendered = 0u;
    int32_t run_rc = 0;

    for (;;) {
        uint32_t need_resize = 0u, closed = 0u, ev_count = 0u;
        if (!use_headless) {
            const int idle = (d->frame->request_idle_wait != 0u && d->frame->pick_drain_frames == 0u && max_frames == 0u);
            ev_count = stolas_macos_drain_events(&win, events, 64u, &need_resize, &closed, idle);
            if (idle) t_prev = macos_monotonic_sec() - 1.0 / 60.0; /* The wait counts as one frame at 60 Hz. */
            if (closed) d->frame->frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
            win_w = win.width; win_h = win.height;
            d->frame->dpi_scale     = win.dpi_scale > 0.5f ? win.dpi_scale : 1.0f;
            d->frame->mouse_x       = win.mouse_x;
            d->frame->mouse_y       = win.mouse_y;
            d->frame->key_modifiers = win.key_modifiers;
            if (need_resize) (void)malphas_vk_renderer_resize(vk_renderer, win_w, win_h);
        }
        const double t_now = macos_monotonic_sec();
        const double dt_sec = t_now - t_prev;
        t_prev = t_now;

        d->frame->dt_seconds       = (float)dt_sec;
        d->frame->time_seconds     = (float)(t_now - t_start);
        d->frame->fb_width         = win_w;
        d->frame->fb_height        = win_h;
        d->frame->input_count      = ev_count;
        d->frame->input_events_ptr = (uint64_t)(uintptr_t)events;
        d->frame->io_table_ptr     = (uint64_t)(uintptr_t)d->io_table;

        const int32_t brc = malphas_vk_renderer_begin_frame(vk_renderer, d->frame->frame_index, d->vk_caps);
        if (brc != 0) {
            fprintf(stderr, "error: Vulkan begin_frame failed (rc=%d)\n", brc);
            run_rc = brc;
            break;
        }
        double wall_us = 0.0;
        if (d->bench && d->bench->bench_frames > 0u &&
            malphas_bench_frame_wall_us(&bench_clock, rendered, t_now, &wall_us)) {
            malphas_bench_stats_record(&stats, d->bench->warmup_frames,
                                       malphas_vk_renderer_last_gpu_us(vk_renderer), wall_us);
        }
        d->frame->ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(vk_renderer, d->frame->frame_index);
        d->frame->light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(vk_renderer, d->frame->frame_index);
        d->frame->upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(vk_renderer, d->frame->frame_index);
        d->frame->camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(vk_renderer, d->frame->frame_index);
        d->frame->gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(vk_renderer);
        d->frame->upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
        d->frame->ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);

        const int32_t trc = d->tick_fn(d->host);
        if (trc != 0) {
            fprintf(stderr, "error: macOS core tick failed (rc=%d)\n", trc);
            run_rc = trc;
            break;
        }
        if (d->frame->frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED) break;
        if (!use_headless) {
            stolas_macos_set_cursor(&win, d->frame->cursor_shape);
            (void)stolas_macos_set_pointer_capture(&win, (d->frame->frame_flags & MALPHAS_FRAME_FLAG_POINTER_CAPTURE) != 0u);
            if (d->frame->frame_flags & MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN) stolas_macos_set_fullscreen(&win, !win.fullscreen);
        }
        d->frame->frame_flags &= ~MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;
        if (d->bench && d->bench->hide_ui) {
            d->frame->ui_primitive_count = 0u;
            d->frame->vp_x = 0u; d->frame->vp_y = 0u; d->frame->vp_w = win_w; d->frame->vp_h = win_h;
        }
        if (d->bench && d->bench->cam_override != 0u && d->frame->camera_gpu_ptr != 0ULL) {
            malphas_bench_write_camera(d->bench, win_w, win_h, (void*)(uintptr_t)d->frame->camera_gpu_ptr);
        }
        if (d->frame->ui_atlas_dirty != 0u && d->frame->ui_atlas_rgba_ptr != 0ULL) {
            uint32_t aw = d->frame->ui_atlas_dirty & 0xFFFFu;
            uint32_t ah = (d->frame->ui_atlas_dirty >> 16u) & 0xFFFFu;
            if (aw == 0u) aw = 512u;
            if (ah == 0u) ah = 512u;
            if (malphas_vk_renderer_upload_ui_atlas(
                    vk_renderer, (const void*)(uintptr_t)d->frame->ui_atlas_rgba_ptr, aw, ah) == 0) {
                d->frame->ui_atlas_dirty = 0u;
            }
        }
        const uint32_t show_guides = (d->frame->frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) != 0u ? 1u : 0u;
        const char* cap = (max_frames > 0u && rendered + 1u == max_frames) ? d->screenshot_ppm : NULL;
        int32_t drc = malphas_vk_renderer_draw_frame(
            vk_renderer, d->frame, d->vk_caps, d->frame->selected_entity_id, show_guides,
            d->frame->vp_x, d->frame->vp_y, d->frame->vp_w, d->frame->vp_h, cap
        );
        if (drc == 1) {
            drc = malphas_vk_renderer_draw_frame(
                vk_renderer, d->frame, d->vk_caps, d->frame->selected_entity_id, show_guides,
                d->frame->vp_x, d->frame->vp_y, d->frame->vp_w, d->frame->vp_h, cap
            );
        }
        if (drc < 0) {
            fprintf(stderr, "error: Vulkan draw_frame failed (rc=%d)\n", drc);
            run_rc = drc;
            break;
        }
        if (drc == 0) {
            rendered++;
            if (d->frame->pick_drain_frames > 0u) d->frame->pick_drain_frames--;
            d->frame->frame_index += 1ULL;
        } else if (drc != 1) {
            fprintf(stderr, "error: Vulkan draw_frame unexpected status (rc=%d)\n", drc);
            run_rc = -1;
            break;
        }
        if (max_frames > 0u && rendered >= max_frames) break;
    }

    if (run_rc == 0 && d->bench && d->bench->bench_frames > 0u) {
        malphas_bench_stats_print(&stats, d->bench, win_w, win_h);
    }
    malphas_bench_stats_destroy(&stats);
    if (d->io_table) d->io_table->render_table_ptr = 0ULL;
    malphas_vk_renderer_destroy(vk_renderer);
    if (!use_headless) stolas_macos_close(&win);
    return run_rc;
}

#else

typedef int malphas_pal_macos_win_nonempty_tu;

#endif /* __APPLE__ || MALPHAS_TEST_MACOS_PAL */
