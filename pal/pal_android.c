#if defined(__ANDROID__)

#ifndef _GNU_SOURCE
  #define _GNU_SOURCE /* funopen */
#endif

#include <android/log.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include "pal_android.h"
#include "pal_audio.h"
#include "pal_stream.h"
#include "pal_file.h"
#include "pal_jobs.h"

#define ANDROID_EVENT_CAP 64u

struct MalphasAndroidApp {
    MALPHAS_ALIGN(64) MalphasVkCaps     vk_caps;
    MALPHAS_ALIGN(64) MalphasFrameState frame;
    MALPHAS_ALIGN(64) MalphasHostTable  host;
    MalphasHostIoTable io_table;
    MalphasFileTable   file_table;
    MalphasVkRuntime   vk_rt;
    MalphasAudioHost*  audio_host;
    MalphasStreamHost* stream_host;
    void*              vk_renderer;
    void*              core_dl;
    MalphasInitFn      init_fn;
    MalphasTickFn      tick_fn;
    MalphasShutdownFn  shutdown_fn;
    uint32_t           width;
    uint32_t           height;
    float              dpi_scale;
    float              mouse_x;
    float              mouse_y;
    uint32_t           touch_active;
    uint32_t           touch_pointer_id;
    uint32_t           pending_release;
    float              pending_release_x;
    float              pending_release_y;
    uint32_t           ev_count;
    MalphasInputEvent  events[ANDROID_EVENT_CAP];
    int32_t            renderer_status;
    uint32_t           window_detached;
};

static void* android_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    void* p = mmap(NULL, (size_t)size_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
}

static void android_free_pages(void* ptr, uint64_t size_bytes) {
    if (ptr && size_bytes > 0ULL) munmap(ptr, (size_t)size_bytes);
}

static int32_t android_register_schema(const void* schema_ptr, uint32_t count) {
    (void)schema_ptr;
    return (int32_t)count;
}

static void android_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    const int prio = (level >= 2u) ? ANDROID_LOG_ERROR : ((level == 1u) ? ANDROID_LOG_WARN : ANDROID_LOG_INFO);
    if (utf8_ptr && byte_len > 0u) {
        __android_log_print(prio, "Malphas", "%.*s", (int)byte_len, utf8_ptr);
    }
}

static int android_log_stderr(void* cookie, const char* text, int byte_len) {
    (void)cookie;
    if (byte_len > 0) android_log_msg(1u, text, (uint32_t)byte_len);
    return byte_len;
}

/* Android discards stderr, where the renderer and the core report failures. The stream stays for the process. */
static void android_send_stderr_to_logcat(void) {
    static FILE* log_stream;
    if (log_stream) return;
    log_stream = funopen(NULL, NULL, android_log_stderr, NULL, NULL);
    if (!log_stream) return;
    setvbuf(log_stream, NULL, _IOLBF, 1024u);
    stderr = log_stream;
}

static int32_t android_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    struct stat st;
    if (stat(path, &st) != 0 || st.st_size < 0) return -1;
    const uint64_t fsz = (uint64_t)st.st_size;
    *out_size = fsz;
    if (!out_buf) return 0;
    if (fsz > max_bytes) return -2;
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    const size_t got = fread(out_buf, 1u, (size_t)fsz, f);
    const int failed = ferror(f);
    fclose(f);
    if (failed) return -3;
    *out_size = (uint64_t)got;
    return (got == (size_t)fsz) ? 0 : -4;
}

static int32_t android_init_host(
    MalphasHostTable*  host,
    MalphasVkCaps*     vk_caps,
    MalphasFrameState* frame,
    MalphasVkRuntime*  vk_rt
) {
    memset(frame, 0, sizeof(*frame));
    memset(host, 0, sizeof(*host));
    const int32_t probe_rc = malphas_vk_probe(vk_rt, vk_caps);

    host->abi_version     = MALPHAS_ABI_VERSION;
    host->platform_id     = MALPHAS_PLATFORM_ANDROID;
    host->alloc_pages     = android_alloc_pages;
    host->free_pages      = android_free_pages;
    host->dispatch_jobs   = malphas_job_pool_dispatch;
    host->register_schema = android_register_schema;
    host->log_msg         = android_log_msg;
    host->vk_caps         = vk_caps;
    host->frame_state     = frame;
    return probe_rc;
}

MALPHAS_EXPORT void malphas_android_init_host(
    MalphasHostTable* host, MalphasVkCaps* vk_caps, MalphasFrameState* frame, MalphasVkRuntime* vk_rt
) {
    (void)android_init_host(host, vk_caps, frame, vk_rt);
}

static void android_push_ev(MalphasAndroidApp* app, uint32_t kind, uint32_t code, float x, float y) {
    if (app && app->ev_count < ANDROID_EVENT_CAP) {
        app->events[app->ev_count++] = (MalphasInputEvent){ kind, code, x, y };
    }
}

/* Never drop terminal touch or resize transitions when pointer moves fill the queue. */
static int32_t android_push_ev_priority(MalphasAndroidApp* app, uint32_t kind, uint32_t code, float x, float y) {
    if (!app) return 0;
    if (app->ev_count < ANDROID_EVENT_CAP) {
        app->events[app->ev_count++] = (MalphasInputEvent){ kind, code, x, y };
        return 1;
    }
    for (uint32_t i = app->ev_count; i > 0u; --i) {
        const uint32_t idx = i - 1u;
        if (app->events[idx].kind == MALPHAS_EVENT_POINTER_MOV) {
            if (idx > 0u &&
                app->events[idx - 1u].kind == MALPHAS_EVENT_POINTER_MOV &&
                app->events[idx - 1u].code == app->events[idx].code) {
                app->events[idx - 1u].x = app->events[idx].x;
                app->events[idx - 1u].y = app->events[idx].y;
            }
            if (idx + 1u < app->ev_count) {
                memmove(&app->events[idx], &app->events[idx + 1u],
                        (size_t)(app->ev_count - idx - 1u) * sizeof(MalphasInputEvent));
            }
            app->events[app->ev_count - 1u] = (MalphasInputEvent){ kind, code, x, y };
            return 1;
        }
    }
    return 0;
}

static void android_push_move(MalphasAndroidApp* app, uint32_t pointer_id, float x, float y) {
    if (!app) return;
    if (app->ev_count < ANDROID_EVENT_CAP) {
        app->events[app->ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_MOV, pointer_id, x, y };
    } else if (app->ev_count > 0u &&
               app->events[app->ev_count - 1u].kind == MALPHAS_EVENT_POINTER_MOV &&
               app->events[app->ev_count - 1u].code == pointer_id) {
        app->events[app->ev_count - 1u].x = x;
        app->events[app->ev_count - 1u].y = y;
    }
}

MALPHAS_EXPORT MalphasAndroidApp* malphas_android_create(
    void*       anative_window,
    uint32_t    width,
    uint32_t    height,
    const char* shader_dir,
    const char* pak_path,
    const char* core_so_path
) {
    if (anative_window) android_send_stderr_to_logcat();
    MalphasAndroidApp* app = NULL;
    if (posix_memalign((void**)&app, 64u, sizeof(MalphasAndroidApp)) != 0 || !app) return NULL;
    memset(app, 0, sizeof(*app));
    app->width     = width > 0u ? width : 1280u;
    app->height    = height > 0u ? height : 720u;
    app->dpi_scale = 1.0f;

    app->io_table.read_file  = android_read_file;
    app->io_table.write_file = malphas_write_file;
    app->file_table = (MalphasFileTable){ malphas_remove_file, malphas_rename_file, malphas_list_files, NULL };
    app->io_table.file_table_ptr = (uint64_t)(uintptr_t)&app->file_table;
    malphas_job_pool_init();
    app->audio_host = pal_audio_attach(&app->io_table);
    app->stream_host = pal_stream_attach(&app->io_table);

    const int32_t probe_rc = android_init_host(&app->host, &app->vk_caps, &app->frame, &app->vk_rt);
    app->frame.io_table_ptr = (uint64_t)(uintptr_t)&app->io_table;
    app->frame.dpi_scale    = app->dpi_scale;

    void* sym_handle = RTLD_DEFAULT;
    if (core_so_path && core_so_path[0] != '\0') {
        app->core_dl = dlopen(core_so_path, RTLD_NOW | RTLD_LOCAL);
        if (!app->core_dl) {
            __android_log_print(ANDROID_LOG_ERROR, "Malphas", "Cannot load the core: %s", dlerror());
            malphas_android_destroy(app);
            return NULL;
        }
        sym_handle = app->core_dl;
    }
    void* p_init = dlsym(sym_handle, "malphas_init");
    void* p_tick = dlsym(sym_handle, "malphas_tick");
    void* p_shut = dlsym(sym_handle, "malphas_shutdown");
    memcpy(&app->init_fn, &p_init, sizeof(app->init_fn));
    memcpy(&app->tick_fn, &p_tick, sizeof(app->tick_fn));
    if (!app->init_fn || !app->tick_fn || !p_shut) {
        __android_log_print(ANDROID_LOG_ERROR, "Malphas",
            "No core: malphas_init, malphas_tick or malphas_shutdown is missing from %s",
            app->core_dl ? core_so_path : "the linked library");
        malphas_android_destroy(app);
        return NULL;
    }
    const int32_t init_rc = app->init_fn(&app->host);
    if (init_rc != 0) {
        __android_log_print(ANDROID_LOG_ERROR, "Malphas", "malphas_init returned %d", init_rc);
        malphas_android_destroy(app);
        return NULL;
    }
    /* Only a successfully initialized core owns a shutdown callback. */
    memcpy(&app->shutdown_fn, &p_shut, sizeof(app->shutdown_fn));

    const char* sdir = (shader_dir && shader_dir[0] != '\0') ? shader_dir : "shaders";
    if (probe_rc != 0) {
        app->renderer_status = probe_rc;
    } else if (anative_window) {
        app->renderer_status = malphas_vk_renderer_create_android_pak(
            &app->vk_rt, &app->vk_caps, anative_window, app->width, app->height, sdir, pak_path, &app->vk_renderer
        );
    } else {
        app->renderer_status = malphas_vk_renderer_create_headless_pak(
            &app->vk_rt, &app->vk_caps, app->width, app->height, sdir, pak_path, &app->vk_renderer
        );
    }
    if (!app->vk_renderer) {
        if (app->renderer_status == 0) app->renderer_status = -1;
        __android_log_print(ANDROID_LOG_ERROR, "Malphas",
            "Renderer unavailable: %s returned %d (window=%d android_surface=%u)",
            probe_rc ? "Vulkan probe" : "renderer creation", app->renderer_status,
            anative_window != NULL, app->vk_rt.has_android_surface);
        if (anative_window) {
            malphas_android_destroy(app);
            return NULL;
        }
        return app;
    }
    app->frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(app->vk_renderer);
    app->frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(app->vk_renderer);
    app->io_table.render_table_ptr   = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(app->vk_renderer, NULL);
    return app;
}

MALPHAS_EXPORT int32_t malphas_android_renderer_status(const MalphasAndroidApp* app) {
    return app ? app->renderer_status : -1;
}

MALPHAS_EXPORT void malphas_android_push_touch(
    MalphasAndroidApp* app, uint32_t action, uint32_t pointer_id, float x, float y
) {
    if (!app) return;
    if (action == MALPHAS_TOUCH_DOWN) {
        if (app->touch_active) {
            if (pointer_id == app->touch_pointer_id) {
                app->mouse_x = x;
                app->mouse_y = y;
            }
            return;
        }
        if (app->pending_release) return;
        if (android_push_ev_priority(app, MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT, x, y)) {
            app->touch_active     = 1u;
            app->touch_pointer_id = pointer_id;
            app->mouse_x          = x;
            app->mouse_y          = y;
        }
    } else if (action == MALPHAS_TOUCH_UP) {
        if (!app->touch_active || pointer_id != app->touch_pointer_id) return;
        app->touch_active = 0u;
        app->mouse_x      = x;
        app->mouse_y      = y;
        if (!android_push_ev_priority(
                app, MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT, x, y)) {
            app->pending_release   = 1u;
            app->pending_release_x = x;
            app->pending_release_y = y;
        }
    } else if (action == MALPHAS_TOUCH_CANCEL) {
        if (!app->touch_active) return;
        const float rx = (pointer_id == app->touch_pointer_id) ? x : app->mouse_x;
        const float ry = (pointer_id == app->touch_pointer_id) ? y : app->mouse_y;
        app->touch_active = 0u;
        app->mouse_x      = rx;
        app->mouse_y      = ry;
        if (!android_push_ev_priority(
                app, MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT, rx, ry)) {
            app->pending_release   = 1u;
            app->pending_release_x = rx;
            app->pending_release_y = ry;
        }
    } else if (action == MALPHAS_TOUCH_MOVE) {
        if (app->touch_active) {
            if (pointer_id != app->touch_pointer_id) return;
            app->mouse_x = x;
            app->mouse_y = y;
            android_push_move(app, pointer_id, x, y);
        } else {
            if (pointer_id == 0u) {
                app->mouse_x = x;
                app->mouse_y = y;
            }
            android_push_move(app, pointer_id, x, y);
        }
    }
}

MALPHAS_EXPORT void malphas_android_push_scroll(MalphasAndroidApp* app, float dx, float dy) {
    android_push_ev(app, MALPHAS_EVENT_POINTER_SCROLL, 0u, dx, dy);
}

MALPHAS_EXPORT void malphas_android_set_dpi(MalphasAndroidApp* app, float dpi_scale) {
    if (app && dpi_scale > 0.25f) app->dpi_scale = dpi_scale;
}

MALPHAS_EXPORT int32_t malphas_android_resize(MalphasAndroidApp* app, uint32_t width, uint32_t height) {
    if (!app || width == 0u || height == 0u) return -1;
    app->width = width; app->height = height;
    (void)android_push_ev_priority(app, MALPHAS_EVENT_RESIZE, 0u, (float)width, (float)height);
    if (!app->vk_renderer || app->window_detached) return 0;
    return malphas_vk_renderer_resize(app->vk_renderer, width, height);
}

MALPHAS_EXPORT int32_t malphas_android_detach_window(MalphasAndroidApp* app) {
    if (!app || malphas_vk_renderer_detach_window(app->vk_renderer) != 0) return -1;
    app->window_detached = 1u;
    /* The finger that left the app never sends its release here. */
    malphas_android_push_touch(app, MALPHAS_TOUCH_CANCEL, app->touch_pointer_id, app->mouse_x, app->mouse_y);
    return 0;
}

MALPHAS_EXPORT int32_t malphas_android_attach_window(
    MalphasAndroidApp* app, void* anative_window, uint32_t width, uint32_t height
) {
    if (!anative_window || width == 0u || height == 0u || malphas_android_detach_window(app) != 0) return -1;
    const int32_t rc = malphas_vk_renderer_attach_android(app->vk_renderer, anative_window, width, height);
    if (rc != 0) {
        __android_log_print(ANDROID_LOG_ERROR, "Malphas", "Cannot attach the window: error %d", rc);
        return rc;
    }
    app->window_detached = 0u;
    if (width != app->width || height != app->height) {
        app->width = width; app->height = height;
        (void)android_push_ev_priority(app, MALPHAS_EVENT_RESIZE, 0u, (float)width, (float)height);
    }
    return 0;
}

MALPHAS_EXPORT int32_t malphas_android_step(MalphasAndroidApp* app, float dt_seconds) {
    if (!app) return -1;
    /* A tick clears dirty flags, so its changes would never reach the GPU without a draw. */
    if (app->window_detached) return 0;
    app->frame.dt_seconds       = dt_seconds > 0.0f ? dt_seconds : (1.0f / 60.0f);
    const float previous_time = app->frame.time_seconds;
    app->frame.time_seconds     = previous_time + app->frame.dt_seconds;
    app->frame.fb_width         = app->width;
    app->frame.fb_height        = app->height;
    app->frame.dpi_scale        = app->dpi_scale;
    app->frame.mouse_x          = app->mouse_x;
    app->frame.mouse_y          = app->mouse_y;
    app->frame.input_count      = app->ev_count;
    app->frame.input_events_ptr = (uint64_t)(uintptr_t)app->events;
    app->frame.io_table_ptr     = (uint64_t)(uintptr_t)&app->io_table;

    if (app->vk_renderer) {
        (void)malphas_vk_renderer_begin_frame(app->vk_renderer, app->frame.frame_index, &app->vk_caps);
        app->frame.ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(app->vk_renderer, app->frame.frame_index);
        app->frame.light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(app->vk_renderer, app->frame.frame_index);
        app->frame.upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(app->vk_renderer, app->frame.frame_index);
        app->frame.camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(app->vk_renderer, app->frame.frame_index);
        app->frame.gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(app->vk_renderer);
        app->frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(app->vk_renderer);
        app->frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(app->vk_renderer);
    }

    const int32_t tick_rc = app->tick_fn(&app->host);
    if (tick_rc != 0) {
        app->frame.time_seconds = previous_time;
        return tick_rc;
    }
    app->ev_count = 0u;
    if (app->pending_release) {
        app->events[app->ev_count++] = (MalphasInputEvent){
            MALPHAS_EVENT_POINTER_BTN,
            MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT,
            app->pending_release_x,
            app->pending_release_y
        };
        app->pending_release = 0u;
    }

    if (app->vk_renderer && app->frame.ui_atlas_dirty != 0u && app->frame.ui_atlas_rgba_ptr != 0ULL) {
        uint32_t aw = app->frame.ui_atlas_dirty & 0xFFFFu;
        uint32_t ah = (app->frame.ui_atlas_dirty >> 16u) & 0xFFFFu;
        if (aw == 0u) aw = 512u;
        if (ah == 0u) ah = 512u;
        if (malphas_vk_renderer_upload_ui_atlas(
                app->vk_renderer, (const void*)(uintptr_t)app->frame.ui_atlas_rgba_ptr, aw, ah) == 0) {
            app->frame.ui_atlas_dirty = 0u;
        }
    }

    if (app->vk_renderer && app->width > 0u && app->height > 0u) {
        const uint32_t show_guides = (app->frame.frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) != 0u ? 1u : 0u;
        int32_t rc;
        /* 1 means that the swapchain was out of date and has been rebuilt. */
        uint32_t tries = 0u;
        do {
            rc = malphas_vk_renderer_draw_frame(
                app->vk_renderer, &app->frame, &app->vk_caps, app->frame.selected_entity_id, show_guides,
                app->frame.vp_x, app->frame.vp_y, app->frame.vp_w, app->frame.vp_h, NULL
            );
        } while (rc == 1 && ++tries < 2u);
        if (rc != 0) return rc;
    }
    if (app->frame.pick_drain_frames > 0u) app->frame.pick_drain_frames--;
    app->frame.frame_index += 1ULL;
    return 0;
}

MALPHAS_EXPORT void malphas_android_destroy(MalphasAndroidApp* app) {
    if (!app) return;
    if (app->shutdown_fn) app->shutdown_fn(&app->host);
    if (app->vk_renderer) malphas_vk_renderer_destroy(app->vk_renderer);
    if (app->stream_host) pal_stream_detach(app->stream_host);
    if (app->audio_host)  pal_audio_detach(app->audio_host);
    malphas_job_pool_shutdown();
    if (app->core_dl)     dlclose(app->core_dl);
    malphas_vk_unload(&app->vk_rt);
    free(app);
}

#else

typedef int malphas_pal_android_nonempty_tu;

#endif /* __ANDROID__ */
