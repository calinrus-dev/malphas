#if defined(__linux__) && !defined(_GNU_SOURCE)
  #define _GNU_SOURCE
#endif
#if !defined(_WIN32) && !defined(__ANDROID__)

#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if defined(__linux__)
  #include <sys/epoll.h>
  #include <sys/inotify.h>
  #include "pal_wayland.h"
  #include "pal_xcb.h"
  #include "pal_xcb_drop.h"
#endif

#include "malphas_abi.h"
#include "pal_ai.h"
#include "pal_args.h"
#include "pal_audio.h"
#include "pal_stream.h"
#include "pal_file.h"
#include "pal_bench.h"
#include "pal_jobs.h"
#include "pal_posix_host.h"
#include "pal_project.h"
#if defined(__APPLE__)
  #include "pal_macos_win.h"
#endif
#include "vk_bootstrap.h"

#if defined(__linux__)

#include "pal_asset_reload.h"
#include "pal_gamepad.h"

typedef struct PosixAssetReloadCtx {
    void*                vk_renderer;
    const MalphasVkCaps* vk_caps;
} PosixAssetReloadCtx;

static int32_t posix_reload_shaders_cb(void* user, const char* sdir, const char* changed_file) {
    (void)changed_file;
    PosixAssetReloadCtx* ctx = (PosixAssetReloadCtx*)user;
    return malphas_vk_renderer_reload_shaders(ctx->vk_renderer, ctx->vk_caps, sdir);
}

static int32_t posix_reload_pak_cb(void* user, const char* ppath) {
    PosixAssetReloadCtx* ctx = (PosixAssetReloadCtx*)user;
    return malphas_vk_renderer_load_pak(ctx->vk_renderer, ppath);
}

/* SIGTERM ends the frame loop so that the core shuts down and the leak check runs. A second one kills a hung host.
   Win32 and macOS have no assistant socket: scripted runs there end with --max-frames. */
static volatile sig_atomic_t g_terminated;

static void request_exit(int sig) {
    (void)sig;
    g_terminated = 1;
}

static double now_monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static double now_process_cpu_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static int32_t wait_for_os_or_reload(
    int use_wayland, MalphasWaylandWindow* wl_win, MalphasXcbWindow* xcb_win,
    int inotify_fd, int32_t timeout_ms, uint32_t* out_reload_ready
) {
    if (out_reload_ready) *out_reload_ready = 0u;
    if (use_wayland) {
        return pal_wl_prepare_and_poll(wl_win, (int32_t)inotify_fd, timeout_ms, out_reload_ready);
    }
    return malphas_xcb_wait(xcb_win, (int32_t)inotify_fd, timeout_ms, out_reload_ready);
}

/* Moves viewport captures between the assistant and the renderer. Returns 1 while a request still needs frames. */
static int pump_ai_capture(MalphasAiRuntime* ai_rt, void* renderer, const MalphasFrameState* frame) {
    MalphasVkCapture cap;
    if (malphas_vk_renderer_poll_capture(renderer, &cap)) {
        pal_ai_complete_capture(ai_rt, cap.ticket, cap.pixels, cap.width, cap.height, cap.bgra);
    }
    uint32_t window = 0u;
    const uint32_t ticket = pal_ai_poll_capture_req(ai_rt, &window);
    if (ticket == 0u) return 0;
    /* Refused while this ticket, or one that timed out, is still in flight. */
    (void)malphas_vk_renderer_request_capture(
        renderer, ticket, window ? 0u : frame->vp_x, window ? 0u : frame->vp_y,
        window ? frame->fb_width : frame->vp_w, window ? frame->fb_height : frame->vp_h
    );
    return 1;
}

#elif defined(__APPLE__)

/* The window loop in pal_macos_win.c only knows a tick function. main sets what it needs to reach the project. */
static ProjectHost*  g_project;
static MalphasTickFn g_core_tick;

static int32_t macos_tick(MalphasHostTable* host) {
    const int32_t rc = project_tick(g_project, g_core_tick, host, 0u);
    /* An idle wait ends with an input event, and the first build of the systems sends none. */
    if (g_project->io.status == 1) host->frame_state->request_idle_wait = 0u;
    return rc;
}

#endif

int main(int argc, char** argv) {
    (void)signal(SIGPIPE, SIG_IGN);
    int headless = 0, check_player = 0, headless_ren = 0, has_pick_at = 0, has_click_at = 0, force_guides = 0, force_ai_open = 0;
    int fullscreen = 0;
    uint32_t req_w = 1280u, req_h = 720u, max_frames = 0u, verify_idle_ms = 0u, spawn_n = 0u, swarm_n = 0u, swarm_mode = 0u;
    float pick_at_x = 0.0f, pick_at_y = 0.0f, click_at_x = 0.0f, click_at_y = 0.0f;
    const char *screenshot_ppm = NULL, *shader_dir = "./build/shaders", *pak_path = NULL, *ai_ipc_path = NULL;
    const char *resource_dir = getenv("MALPHAS_RESOURCE_DIR");
    MalphasBenchConfig bench;
    malphas_bench_config_init(&bench);
    const char* env_swarm      = getenv("MALPHAS_SWARM_COUNT");
    if (env_swarm && env_swarm[0] != '\0') swarm_n = (uint32_t)strtoul(env_swarm, NULL, 10);
    uint32_t fail_draw_frame = 0u;
    const char* env_fail_draw = getenv("MALPHAS_TEST_FAIL_DRAW_FRAME");
    if (env_fail_draw && env_fail_draw[0] != '\0') fail_draw_frame = (uint32_t)strtoul(env_fail_draw, NULL, 10);

    ProjectHost project = { .updates_fd = -1 };
    const char* core_lib = NULL;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--headless-check") == 0) headless = 1;
        else if (strcmp(argv[i], "--check-player") == 0) check_player = 1;
        else if (strcmp(argv[i], "--headless-render") == 0) headless_ren = 1;
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) req_w = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) req_h = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--fullscreen") == 0) fullscreen = 1;
        else if (strcmp(argv[i], "--core") == 0 && i + 1 < argc) core_lib = argv[++i];
        else if (strcmp(argv[i], "--shaders") == 0 && i + 1 < argc) shader_dir = argv[++i];
        else if (strcmp(argv[i], "--resource-dir") == 0 && i + 1 < argc) resource_dir = argv[++i];
        else if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) project.io.root = argv[++i];
        else if (strcmp(argv[i], "--updates-fd") == 0 && i + 1 < argc) project.updates_fd = atoi(argv[++i]);
        else if (strcmp(argv[i], "--systems-stage") == 0 && i + 1 < argc) project.stage = argv[++i];
        else if (strcmp(argv[i], "--systems-lib") == 0 && i + 1 < argc) project.systems_lib = argv[++i];
        else if (strcmp(argv[i], "--pak") == 0 && i + 1 < argc) pak_path = argv[++i];
        else if (strcmp(argv[i], "--max-frames") == 0 && i + 1 < argc) max_frames = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--screenshot") == 0 && i + 1 < argc) screenshot_ppm = argv[++i];
        else if (strcmp(argv[i], "--verify-idle-ms") == 0 && i + 1 < argc) verify_idle_ms = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--pick-at") == 0 && i + 1 < argc) {
            if (sscanf(argv[++i], "%f,%f", &pick_at_x, &pick_at_y) == 2) has_pick_at = 1;
        } else if (strcmp(argv[i], "--click-at") == 0 && i + 1 < argc) {
            if (sscanf(argv[++i], "%f,%f", &click_at_x, &click_at_y) == 2) has_click_at = 1;
        } else if (strcmp(argv[i], "--guides-overlay") == 0) { force_guides = 1;
#if defined(__linux__)
        } else if (strcmp(argv[i], "--import") == 0 && i + 1 < argc) { ++i; pal_import_push(argv[i], strlen(argv[i]));
#endif
        } else if (strcmp(argv[i], "--ai-open") == 0) { force_ai_open = 1;
        } else if (strcmp(argv[i], "--ai-ipc") == 0 && i + 1 < argc) { ai_ipc_path = argv[++i];
        } else if (strcmp(argv[i], "--spawn-n") == 0 && i + 1 < argc) { spawn_n = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--swarm") == 0 && i + 1 < argc) { swarm_n = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--swarm-mode") == 0 && i + 1 < argc) { swarm_mode = (uint32_t)strtoul(argv[++i], NULL, 10);
        } else {
            int32_t parsed = malphas_bench_parse_arg(&bench, argc, argv, &i);
            if (parsed < 0) {
                fprintf(stderr, "Invalid value for %s\n", argv[i]);
                return 2;
            }
            if (!parsed) {
                const int32_t option_rc = pal_unclaimed_arg(argv[i]);
                if (option_rc >= 0) return option_rc;
                core_lib = argv[i];
            }
        }
    }
    if (bench.bench_frames > 0u && max_frames == 0u) max_frames = bench.warmup_frames + bench.bench_frames + 2u;

    if (check_player && !core_lib) return 1;
#if defined(__APPLE__)
    const uint32_t plat = MALPHAS_PLATFORM_MACOS;
    if (!core_lib) core_lib = "./build/host-editor/libmalphas_core.dylib";
#else
    const uint32_t plat = MALPHAS_PLATFORM_LINUX;
    if (!core_lib) core_lib = "./build/host-editor/libmalphas_core.so";
#endif
#if !defined(__linux__)
    (void)verify_idle_ms; (void)spawn_n; (void)force_guides; (void)force_ai_open; (void)ai_ipc_path;
    (void)has_pick_at; (void)pick_at_x; (void)pick_at_y;
    (void)has_click_at; (void)click_at_x; (void)click_at_y;
    (void)fail_draw_frame;
#endif
    g_resources.dir = resource_dir;
    g_resources.pak = (pak_path && pak_path[0] != '\0') ? pak_path : getenv("MALPHAS_PAK");

    MALPHAS_ALIGN(64) MalphasVkCaps      vk_caps;
    MALPHAS_ALIGN(64) MalphasFrameState  frame = {0};
    MALPHAS_ALIGN(64) MalphasHostTable   host = {0};
    MalphasHostIoTable io_table = {0};
    MalphasVkRuntime   vk_rt;
    io_table.read_file  = host_read_file;
    io_table.write_file = malphas_write_file;
    char save_dir[241];
    MalphasFileTable file_table = { malphas_remove_file, malphas_rename_file, malphas_list_files, malphas_save_root(getenv("MALPHAS_SAVE_DIR"), project.io.root, save_dir) };
    io_table.file_table_ptr = (uint64_t)(uintptr_t)&file_table;
    MalphasAudioHost* audio_host = pal_audio_attach(&io_table);
    MalphasStreamHost* stream_host = pal_stream_attach(&io_table);
    frame.io_table_ptr  = (uint64_t)(uintptr_t)&io_table;
    frame.dpi_scale     = 1.0f;

    CoreBoot core_boot = { core_lib, {0}, 0 };
    pthread_t core_boot_tid;
    const int load_core = !headless || check_player;
    const int core_boot_async = load_core && pthread_create(&core_boot_tid, NULL, core_boot_load, &core_boot) == 0;

    const int32_t vk_rc = malphas_vk_probe(&vk_rt, &vk_caps);

    host.abi_version     = MALPHAS_ABI_VERSION;
    host.platform_id     = plat;
    host.alloc_pages     = host_alloc_pages;
    host.free_pages      = host_free_pages;
    host.dispatch_jobs   = malphas_job_pool_dispatch;
    host.register_schema = host_register_schema;
    host.log_msg         = host_log_msg;
    host.vk_caps         = &vk_caps;
    host.frame_state     = &frame;

    if (!load_core) {
        printf("PAL=posix(%u) ABI=%u VK_RC=%d GPU=\"%s\" TIER=%u SUBGROUP=%u VRAM=%lluMiB XFER=0x%x MAX_INST=%u WL=%u XCB=%u\n",
               plat, host.abi_version, vk_rc,
               vk_rc == 0 ? vk_rt.device_name : "none",
               vk_caps.hw_ray_query, vk_caps.subgroup_size,
               (unsigned long long)(vk_caps.vram_bytes / (1024ULL * 1024ULL)),
               vk_caps.transfer_caps, vk_caps.max_gpu_instances,
               vk_rt.has_wayland_surface, vk_rt.has_xcb_surface);
        pal_stream_detach(stream_host);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        return 0;
    }

    if (core_boot_async) (void)pthread_join(core_boot_tid, NULL);
    else (void)core_boot_load(&core_boot);
    if (core_boot.rc != 0) {
        fprintf(stderr, "error: failed to load freestanding core '%s'\n", core_lib);
        pal_stream_detach(stream_host); pal_audio_detach(audio_host); malphas_vk_unload(&vk_rt);
        return 1;
    }
    CoreModule core = core_boot.module;

    if (core.init_fn(&host) != 0) {
        fprintf(stderr, "error: malphas_init failed\n");
        core_unload(&core); pal_stream_detach(stream_host); pal_audio_detach(audio_host); malphas_vk_unload(&vk_rt);
        return 2;
    }

    int result = 0;
    if (check_player) {
        frame.dt_seconds = 1.0f / 60.0f;
        frame.fb_width = req_w;
        frame.fb_height = req_h;
        if (project.io.root) {
            if (project.systems_lib && project_load_library(&project.io, project.systems_lib, &project.systems, &host) != 0) result = 4;
            else if (project.stage) project_refresh(&project.io, project.stage, &project.systems, &host);
            project.io.base = io_table;
            frame.io_table_ptr = (uint64_t)(uintptr_t)&project.io;
            frame.frame_flags |= MALPHAS_FRAME_FLAG_PROJECT;
        }
        if (!result && (!frame.world_state_ptr || core.tick_fn(&host) != 0)) result = 3;
        if (!result) {
            frame.frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
            if (core.tick_fn(&host) != 0 || (frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_REQUEST) ||
                !(frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED)) {
                fprintf(stderr, "Player did not acknowledge close\n");
                result = 5;
            }
        }
        frame.io_table_ptr = (uint64_t)(uintptr_t)&io_table;
        frame.frame_flags &= ~MALPHAS_FRAME_FLAG_PROJECT;
        goto shutdown;
    }
    if (vk_rc != 0) {
        fprintf(stderr, "error: Malphas requires Vulkan 1.3: no loader, driver or device found (vk_rc=%d)\n", vk_rc);
        result = 3;
        goto shutdown;
    }
    if (fullscreen) frame.frame_flags |= MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;
#if defined(__linux__)
    MalphasWaylandWindow wl_win;
    MalphasXcbWindow     xcb_win;
    memset(&wl_win, 0, sizeof(wl_win));
    memset(&xcb_win, 0, sizeof(xcb_win));
    xcb_win.fd = -1;

    void* vk_renderer = NULL;
    int use_wayland = 0, use_headless = 0, have_window = 0;
    const char* title = pal_window_title(core_lib);
    const char* force_backend = getenv("MALPHAS_BACKEND");
    const char* wl_disp = getenv("WAYLAND_DISPLAY");
    if (pak_path && pak_path[0] != '\0') (void)setenv("MALPHAS_PAK", pak_path, 1);
    if (headless_ren) {
        const int32_t rrc = malphas_vk_renderer_create_headless(&vk_rt, &vk_caps, req_w, req_h, shader_dir, &vk_renderer);
        if (rrc != 0) {
            fprintf(stderr, "error: headless Vulkan renderer init failed (rc=%d, shaders=%s)\n", rrc, shader_dir);
            result = 3;
            goto shutdown;
        }
        use_headless = 1; have_window = 1;
        if (max_frames == 0u) max_frames = 3u;
    }
    const int try_wl  = !use_headless && (wl_disp != NULL && wl_disp[0] != '\0') && (force_backend == NULL || strcmp(force_backend, "xcb") != 0);
    const int try_xcb = !use_headless && (force_backend == NULL || strcmp(force_backend, "wayland") != 0);

    if (try_wl && vk_rt.has_wayland_surface != 0u) {
        if (pal_wl_open(&wl_win, req_w, req_h, title) == 0) {
            const int32_t rrc = malphas_vk_renderer_create_wayland(&vk_rt, &vk_caps, wl_win.display, wl_win.surface, wl_win.width, wl_win.height, shader_dir, &vk_renderer);
            if (rrc == 0) {
                use_wayland = 1; have_window = 1;
            } else {
                fprintf(stderr, "warn: Vulkan renderer init failed on Wayland (rc=%d, shaders=%s)\n", rrc, shader_dir);
                pal_wl_close(&wl_win);
            }
        }
    }

    if (!have_window && try_xcb && vk_rt.has_xcb_surface != 0u) {
        if (malphas_xcb_window_create(&xcb_win, req_w, req_h, title) == 0) {
            const int32_t rrc = malphas_vk_renderer_create_xcb(&vk_rt, &vk_caps, xcb_win.conn, xcb_win.win, xcb_win.width, xcb_win.height, shader_dir, &vk_renderer);
            if (rrc != 0) {
                fprintf(stderr, "error: Vulkan 1.3 Dynamic Rendering init failed (rc=%d, shaders=%s)\n", rrc, shader_dir);
                malphas_xcb_window_destroy(&xcb_win); core.shutdown_fn(&host); core_unload(&core); malphas_vk_unload(&vk_rt);
                return 3;
            }
            use_wayland = 0; have_window = 1;
        }
    }

    if (have_window) {
        if (swarm_n > 0u && malphas_vk_renderer_set_swarm(vk_renderer, swarm_n, swarm_mode) != 0) {
            fprintf(stderr, "warn: failed to configure --swarm %u\n", swarm_n);
        }
        malphas_vk_renderer_set_env(vk_renderer, &bench);
        if (bench.hdri_path) (void)malphas_vk_renderer_load_hdri(vk_renderer, shader_dir, bench.hdri_path);
        io_table.render_table_ptr = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(vk_renderer, malphas_vk_renderer_import_glb);
        MalphasBenchStats bench_stats;
        MalphasBenchClock bench_clock = {0};
        malphas_bench_stats_init(&bench_stats, bench.bench_frames);
        const int inotify_fd = setup_inotify_watch(core_lib);
        MalphasAiRuntime* ai_rt = pal_core_is_player(core_lib) ? NULL : pal_ai_create(NULL, ai_ipc_path);
        MalphasAiBridgeTable ai_bridge;
        memset(&ai_bridge, 0, sizeof(ai_bridge));
        if (ai_rt) {
            pal_ai_fill_bridge(ai_rt, &ai_bridge);
            ai_bridge.take_drop = pal_import_take;
            if (!use_headless && !use_wayland) malphas_xcb_accept_drops(&xcb_win);
            frame.ai_bridge_ptr = (uint64_t)(uintptr_t)&ai_bridge;
        }
        int wake_mux_fd = epoll_create1(EPOLL_CLOEXEC);
        PosixAssetReloadCtx reload_ctx = { vk_renderer, &vk_caps };
        MalphasAssetReloader asset_reloader;
        const MalphasAssetReloaderConfig reload_cfg = {
            shader_dir, resource_dir, g_resources.pak, project.io.root, NULL, MALPHAS_WATCH_DEFAULT_DEBOUNCE_MS, 1u
        };
        const MalphasAssetReloadCallbacks reload_cbs = {
            &reload_ctx, posix_reload_shaders_cb, posix_reload_pak_cb
        };
        (void)malphas_reloader_init(&asset_reloader, &reload_cfg, &reload_cbs);
        malphas_reloader_watch_project_stage(&asset_reloader, project.stage, project.systems_lib);
        if (project.io.root && project.stage && inotify_fd >= 0) (void)inotify_add_watch(inotify_fd, project.stage, IN_MOVED_TO);
        if (wake_mux_fd >= 0) {
            if (project.updates_fd >= 0 && project.io.root && project.stage) {
                struct epoll_event ev = { EPOLLIN, { .fd = project.updates_fd } };
                if (epoll_ctl(wake_mux_fd, EPOLL_CTL_ADD, project.updates_fd, &ev) == 0) project.io.busy = 1;
                else project_update_error(&project.io, &project.updates_fd);
            }
            if (inotify_fd >= 0) {
                struct epoll_event ev = { EPOLLIN, { .fd = inotify_fd } };
                (void)epoll_ctl(wake_mux_fd, EPOLL_CTL_ADD, inotify_fd, &ev);
            }
            const int ai_fd = pal_ai_wake_fd(ai_rt);
            if (ai_fd >= 0) {
                struct epoll_event ev = { EPOLLIN, { .fd = ai_fd } };
                (void)epoll_ctl(wake_mux_fd, EPOLL_CTL_ADD, ai_fd, &ev);
            }
            (void)malphas_reloader_attach_epoll(&asset_reloader, wake_mux_fd);
        }
        const int poll_extra_fd = (wake_mux_fd >= 0) ? wake_mux_fd : inotify_fd;
        MalphasInputEvent events[64];
        StolasGamepadHost* pad_host = use_headless ? NULL : stolas_gamepad_create();
        uint32_t pads_connected = 0u;
        const char* be_name = use_headless ? "headless_vk" : (use_wayland ? "wayland" : "xcb");
        uint32_t win_w = use_headless ? req_w : (use_wayland ? wl_win.width : xcb_win.width);
        uint32_t win_h = use_headless ? req_h : (use_wayland ? wl_win.height : xcb_win.height);

        frame.fb_width              = win_w;
        frame.fb_height             = win_h;
        frame.dpi_scale             = (!use_headless && use_wayland) ? (float)wl_win.dpi_scale : 1.0f;
        frame.input_events_ptr      = (uint64_t)(uintptr_t)events;
        frame.io_table_ptr          = (uint64_t)(uintptr_t)&io_table;
        frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
        frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);

        // The Player also prints WORKBENCH LIVE and WORKBENCH EXIT, because bench/ and the packaging tests parse them.
        printf("WORKBENCH LIVE | BACKEND=%s GPU=\"%s\" VK=1.%u TIER=%u SG=%u VRAM=%lluMiB XFER=0x%x(REBAR=%u,ASYNC=%u,UMA=%u) MAX_INST=%u UI_CAP=%u SCHEMAS=%u UI_BDA=0x%llx\n",
               be_name,
               vk_rt.device_name,
               (vk_caps.api_version >> 12u) & 0x3FFu,
               vk_caps.hw_ray_query, vk_caps.subgroup_size,
               (unsigned long long)(vk_caps.vram_bytes / (1024ULL * 1024ULL)),
               vk_caps.transfer_caps,
               (vk_caps.transfer_caps & MALPHAS_VK_CAP_REBAR) ? 1u : 0u,
               (vk_caps.transfer_caps & MALPHAS_VK_CAP_ASYNC_TRANSFER) ? 1u : 0u,
               (vk_caps.transfer_caps & MALPHAS_VK_CAP_UMA_COHERENT) ? 1u : 0u,
               vk_caps.max_gpu_instances,
               frame.ui_primitive_capacity,
               g_schema_count,
               (unsigned long long)vk_caps.bda_ui_primitives);
        fflush(stdout);

        const double t_start = now_monotonic_sec();
        double t_prev = t_start;
        uint32_t rendered_frames = 0u, idle_entries = 0u, last_sel_id = 0u;
        int running = 1, idle_verified = 0, screenshot_written = 0;
        int core_changed = 1;
        uint32_t loop_count = 0u;
        const char* init_keys = getenv("MALPHAS_INIT_KEYS");
        const struct sigaction on_term = { .sa_handler = request_exit, .sa_flags = (int)SA_RESETHAND };
        (void)sigaction(SIGTERM, &on_term, NULL);

        while (running && !g_terminated) {
            uint32_t need_resize = 0u, closed = 0u, ev_count = 0u;
            if (!use_headless) {
                ev_count = use_wayland
                    ? pal_wl_drain_events(&wl_win, events, 64u, &need_resize, &closed)
                    : malphas_xcb_drain_events(&xcb_win, events, 64u, &need_resize, &closed);
                ev_count += stolas_gamepad_poll(pad_host, events + ev_count, 64u - ev_count);
                pads_connected = malphas_gamepad_connected(pads_connected, events, ev_count);
                if (closed) frame.frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
                win_w = use_wayland ? wl_win.width : xcb_win.width;
                win_h = use_wayland ? wl_win.height : xcb_win.height;
                frame.dpi_scale     = use_wayland ? (float)(wl_win.dpi_scale > 0u ? wl_win.dpi_scale : 1u) : 1.0f;
                frame.mouse_x       = use_wayland ? wl_win.mouse_x : xcb_win.mouse_x;
                frame.mouse_y       = use_wayland ? wl_win.mouse_y : xcb_win.mouse_y;
                frame.key_modifiers = use_wayland ? wl_win.key_modifiers : xcb_win.key_modifiers;
                if (need_resize) malphas_vk_renderer_resize(vk_renderer, win_w, win_h);
            }
            frame.fb_width  = win_w;
            frame.fb_height = win_h;

            if (has_pick_at) {
                if ((rendered_frames == 1u || rendered_frames == 2u) && ev_count < 64u) {
                    frame.mouse_x = pick_at_x;
                    frame.mouse_y = pick_at_y;
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_MOV, 0u, pick_at_x, pick_at_y };
                } else if (rendered_frames == 3u && ev_count < 63u) {
                    frame.mouse_x = pick_at_x;
                    frame.mouse_y = pick_at_y;
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT, pick_at_x, pick_at_y };
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT, pick_at_x, pick_at_y };
                }
            }
            if (has_click_at && rendered_frames == 4u && ev_count < 63u) {
                frame.mouse_x = click_at_x;
                frame.mouse_y = click_at_y;
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT, click_at_x, click_at_y };
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT, click_at_x, click_at_y };
            }
            if (force_guides && rendered_frames == 1u && ev_count < 64u)
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY, (uint32_t)'L', 0.0f, 0.0f };
            if (force_ai_open && rendered_frames == 1u && ev_count < 64u) {
                frame.key_modifiers |= MALPHAS_MOD_CTRL;
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY, (uint32_t)'I', 0.0f, 0.0f };
            }
            if (spawn_n > 0u && rendered_frames == 1u) {
                while (spawn_n > 0u && ev_count < 64u) { events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY, (uint32_t)'N', 0.0f, 0.0f }; --spawn_n; }
            }
            if (init_keys && rendered_frames == 1u) {
                for (const char* kp = init_keys; *kp && ev_count < 63u; ++kp) {
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY, (uint32_t)(unsigned char)*kp, 0.0f, 0.0f };
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY_UP, (uint32_t)(unsigned char)*kp, 0.0f, 0.0f };
                }
            }

            /* The periodic stat catches what the watch cannot: a replaced directory or a symlinked core. */
            if (drain_inotify(inotify_fd) || inotify_fd < 0 || (loop_count++ & 63u) == 0u) core_changed = 1;
            const int reloaded = core_changed ? core_try_hot_reload(core_lib, &core, &host) : 0;
            core_changed = reloaded == -1; /* A half-written library loads on a later try. */
            const uint32_t asset_reloaded = malphas_reloader_poll(&asset_reloader);
            if ((reloaded > 0 || asset_reloaded != MALPHAS_RELOAD_NONE) && ev_count < 64u) {
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_RESIZE, 0u, (float)win_w, (float)win_h };
            }

            const double t_now = now_monotonic_sec();
            frame.dt_seconds   = use_headless ? (1.0f / 60.0f) : (float)(t_now - t_prev);
            frame.time_seconds = use_headless ? ((float)rendered_frames * (1.0f / 60.0f)) : (float)(t_now - t_start);
            frame.input_count  = ev_count;
            t_prev = t_now;

            /* Sync frame N-2 slot & coherent pick readback before core writes double-buffered GPU slices */
            double wall_us;
            malphas_vk_renderer_begin_frame(vk_renderer, frame.frame_index, &vk_caps);
            if (bench.bench_frames > 0u && malphas_bench_frame_wall_us(&bench_clock, rendered_frames, t_now, &wall_us)) {
                malphas_bench_stats_record(&bench_stats, bench.warmup_frames,
                    malphas_vk_renderer_last_gpu_us(vk_renderer), wall_us);
            }
            frame.input_events_ptr      = (uint64_t)(uintptr_t)events;
            frame.ui_primitives_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_ui_buffer_ptr(vk_renderer, frame.frame_index);
            frame.light_guides_ptr      = (uint64_t)(uintptr_t)malphas_vk_renderer_guides_readback_ptr(vk_renderer, frame.frame_index);
            frame.upload_ring_ptr       = (uint64_t)(uintptr_t)malphas_vk_renderer_upload_ring_ptr(vk_renderer, frame.frame_index);
            frame.camera_gpu_ptr        = (uint64_t)(uintptr_t)malphas_vk_renderer_camera_buffer_ptr(vk_renderer, frame.frame_index);
            frame.io_table_ptr          = (uint64_t)(uintptr_t)&io_table;
            frame.ai_bridge_ptr         = ai_rt ? (uint64_t)(uintptr_t)&ai_bridge : 0ULL;
            frame.gpu_telemetry_ptr     = (uint64_t)(uintptr_t)malphas_vk_renderer_telemetry_ptr(vk_renderer);
            frame.upload_ring_capacity  = malphas_vk_renderer_upload_ring_capacity(vk_renderer);
            frame.ui_primitive_capacity = malphas_vk_renderer_ui_capacity(vk_renderer);
            frame.dirty_packet_count    = 0u;

            const int32_t tick_rc = project_tick(&project, core.tick_fn, &host, asset_reloaded & MALPHAS_RELOAD_SYSTEM);
            if (tick_rc != 0) {
                fprintf(stderr, "error: malphas_tick failed (rc=%d)\n", tick_rc);
                result = 3;
                break;
            }
            if (bench.hide_ui) { frame.ui_primitive_count = 0u; frame.vp_x = 0u; frame.vp_y = 0u; frame.vp_w = win_w; frame.vp_h = win_h; }
            if (bench.cam_override != 0u && frame.camera_gpu_ptr != 0ULL) {
                malphas_bench_write_camera(&bench, frame.vp_w ? frame.vp_w : win_w, frame.vp_h ? frame.vp_h : win_h, (void*)(uintptr_t)frame.camera_gpu_ptr);
                frame.frame_flags |= MALPHAS_FRAME_FLAG_CAMERA_WRITTEN;
            }

            if (!use_headless) {
                const int32_t capture = (frame.frame_flags & MALPHAS_FRAME_FLAG_POINTER_CAPTURE) != 0u;
                const int toggle_fullscreen = (frame.frame_flags & MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN) != 0u;
                if (use_wayland) {
                    pal_wl_set_cursor(&wl_win, frame.cursor_shape);
                    (void)pal_wl_set_pointer_capture(&wl_win, capture);
                    if (toggle_fullscreen) pal_wl_set_fullscreen(&wl_win, !wl_win.fullscreen);
                } else {
                    malphas_xcb_set_cursor(&xcb_win, frame.cursor_shape);
                    (void)malphas_xcb_set_pointer_capture(&xcb_win, capture);
                    if (toggle_fullscreen) malphas_xcb_set_fullscreen(&xcb_win, !xcb_win.fullscreen);
                }
            }
            frame.frame_flags &= ~MALPHAS_FRAME_FLAG_TOGGLE_FULLSCREEN;

            if (frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED) break;

            /* Upload embedded/updated SDF UI atlas whenever core marks ui_atlas_dirty */
            if (frame.ui_atlas_dirty != 0u && frame.ui_atlas_rgba_ptr != 0ULL) {
                uint32_t aw = 256u;
                uint32_t ah = 128u;
                if (frame.ui_atlas_dirty > 1u) {
                    const uint32_t pw = frame.ui_atlas_dirty & 0xFFFFu;
                    const uint32_t ph = (frame.ui_atlas_dirty >> 16u) & 0xFFFFu;
                    if (pw >= 16u && ph >= 16u) { aw = pw; ah = ph; }
                }
                if (malphas_vk_renderer_upload_ui_atlas(
                        vk_renderer, (const void*)(uintptr_t)frame.ui_atlas_rgba_ptr, aw, ah) == 0) {
                    frame.ui_atlas_dirty = 0u;
                }
            }

            const int ai_capture = pump_ai_capture(ai_rt, vk_renderer, &frame);

            /* Never block in idle poll(-1) while GPU pick readback, headless render, or capture is pending */
            if (!use_headless && frame.request_idle_wait != 0u && frame.pick_drain_frames == 0u && !ai_capture) {
                ++idle_entries;
                uint32_t reload_ready = 0u;

                if (verify_idle_ms > 0u && !idle_verified) {
                    const double cpu0 = now_process_cpu_ms();
                    const double w0   = now_monotonic_sec();
                    const uint32_t f0 = rendered_frames;
                    int32_t prc = wait_for_os_or_reload(
                        use_wayland, &wl_win, &xcb_win, poll_extra_fd, (int32_t)verify_idle_ms, &reload_ready
                    );
                    const double cpu_delta = now_process_cpu_ms() - cpu0;
                    const double wall_ms   = (now_monotonic_sec() - w0) * 1000.0;
                    const double cpu_pct   = wall_ms > 0.0 ? (cpu_delta / wall_ms) * 100.0 : 0.0;
                    if (prc > 0) {
                        if (reload_ready) { core_changed |= drain_inotify(inotify_fd); pal_ai_drain_wake(ai_rt); malphas_reloader_note_wake(&asset_reloader); }
                        continue;
                    }
                    printf("IDLE_VERIFY | wall=%.1fms cpu=%.3fms (%.3f%%) gpu_frames_during_idle=%u poll_rc=%d\n",
                           wall_ms, cpu_delta, cpu_pct, rendered_frames - f0, prc);
                    fflush(stdout);
                    idle_verified = 1;
                    if (max_frames > 0u) break;
                    continue;
                }

                const int32_t idle_tmo = malphas_reloader_idle_timeout_ms(
                    &asset_reloader, pads_connected ? MALPHAS_GAMEPAD_IDLE_POLL_MS : -1, malphas_watcher_now_ms()
                );
                int32_t prc = wait_for_os_or_reload(
                    use_wayland, &wl_win, &xcb_win, poll_extra_fd, idle_tmo, &reload_ready
                );
                t_prev = now_monotonic_sec() - 1.0 / 60.0; /* The wait counts as one frame at 60 Hz. */
                if (prc < 0) { running = 0; break; }
                if (reload_ready) { core_changed |= drain_inotify(inotify_fd); pal_ai_drain_wake(ai_rt); malphas_reloader_note_wake(&asset_reloader); }
                continue;
            }

            const uint32_t sel_id      = frame.selected_entity_id;
            const uint32_t show_guides = (frame.frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) ? 1u : 0u;
            last_sel_id = sel_id;

            const int capture_now = (screenshot_ppm != NULL) &&
                                    ((max_frames == 0u && rendered_frames == 1u) ||
                                     (max_frames > 0u && rendered_frames + 1u == max_frames));
            const char* active_ppm = capture_now ? screenshot_ppm : NULL;

            int32_t drc = (fail_draw_frame > 0u && rendered_frames + 1u == fail_draw_frame)
                ? -99
                : malphas_vk_renderer_draw_frame(
                    vk_renderer, &frame, &vk_caps, sel_id, show_guides,
                    frame.vp_x, frame.vp_y, frame.vp_w, frame.vp_h,
                    active_ppm
                );
            if (drc == 1) {
                drc = malphas_vk_renderer_draw_frame(
                    vk_renderer, &frame, &vk_caps, sel_id, show_guides,
                    frame.vp_x, frame.vp_y, frame.vp_w, frame.vp_h,
                    active_ppm
                );
            }
            if (drc < 0) {
                if (drc == -4 && active_ppm) {
                    fprintf(stderr, "error: screenshot capture failed (rc=%d, path=%s)\n", drc, active_ppm);
                    result = 5;
                } else {
                    fprintf(stderr, "error: Vulkan draw_frame failed (rc=%d, frame=%u)\n", drc, rendered_frames + 1u);
                    result = 4;
                }
                break;
            }
            if (drc == 0) {
                if (capture_now) screenshot_written = 1;
                ++rendered_frames;
                ++frame.frame_index;
                if (frame.pick_drain_frames > 0u) frame.pick_drain_frames -= 1u;
            }

            if (has_pick_at && rendered_frames == 4u) {
                printf("PICK_VERIFY | cursor=(%.0f,%.0f) picked_entity=%llu selected_entity=%u ui_prims=%u\n",
                       pick_at_x, pick_at_y,
                       (unsigned long long)vk_caps.picked_entity_id,
                       last_sel_id, frame.ui_primitive_count);
                fflush(stdout);
            }

            if (max_frames > 0u && rendered_frames >= max_frames && verify_idle_ms == 0u) {
                break;
            }
        }

        if (result == 0 && use_headless && !g_terminated && (rendered_frames == 0u || (max_frames > 0u && rendered_frames < max_frames))) {
            fprintf(stderr, "error: headless render completed %u/%u frames\n", rendered_frames, max_frames);
            result = 4;
        }
        if (result == 0 && screenshot_ppm != NULL && !screenshot_written) {
            fprintf(stderr, "error: requested screenshot '%s' was not captured\n", screenshot_ppm);
            result = 5;
        }

        malphas_bench_stats_print(&bench_stats, &bench, win_w, win_h);
        malphas_bench_stats_destroy(&bench_stats);
        printf("WORKBENCH EXIT | backend=%s rendered_frames=%u idle_waits=%u selected=%u picked=%llu ui_prims=%u reloads=%u asset_reloads=%u\n",
               be_name,
               rendered_frames, idle_entries, last_sel_id,
               (unsigned long long)vk_caps.picked_entity_id,
               frame.ui_primitive_count, core.generation,
               asset_reloader.stats.shader_reloads_ok + asset_reloader.stats.pak_reloads_ok);

        stolas_gamepad_destroy(pad_host);
        if (wake_mux_fd >= 0) close(wake_mux_fd);
        malphas_reloader_destroy(&asset_reloader);
        if (inotify_fd >= 0) close(inotify_fd);
        if (ai_rt) pal_ai_destroy(ai_rt);
        io_table.render_table_ptr = 0ULL; malphas_vk_renderer_destroy(vk_renderer);
        if (!use_headless) {
            if (use_wayland) pal_wl_close(&wl_win);
            else malphas_xcb_window_destroy(&xcb_win);
        }
    } else {
        const char* x_disp = getenv("DISPLAY");
        fprintf(stderr, "error: cannot open a window (MALPHAS_BACKEND=%s, WAYLAND_DISPLAY=%s, DISPLAY=%s)\n",
                force_backend ? force_backend : "unset", wl_disp ? wl_disp : "unset", x_disp ? x_disp : "unset");
        result = 3;
    }
#elif defined(__APPLE__)
    g_project = &project;
    g_core_tick = core.tick_fn;
    const MalphasMacosRunDesc md = {
        &host, &io_table, &vk_rt, &vk_caps, &frame, &bench, macos_tick,
        shader_dir, pak_path, screenshot_ppm, pal_window_title(core_lib), req_w, req_h, max_frames,
        swarm_n, swarm_mode, headless_ren, vk_rc
    };
    if (malphas_macos_run_workbench(&md) != 0) result = 3;
#else
    (void)project_tick(&project, core.tick_fn, &host, 0u);
#endif

shutdown:
    core.shutdown_fn(&host);
    if (project.systems) dlclose(project.systems); /* The world that the core just destroyed can hold hooks of the project. */
    if (check_player && frame.world_state_ptr) result = 4;
    const int32_t leak_rc = host_check_page_leaks(getenv("MALPHAS_STRICT"));
    if (!result) result = leak_rc;
    core_unload(&core);
    pal_stream_detach(stream_host);
    pal_audio_detach(audio_host);
    malphas_job_pool_shutdown();
    malphas_vk_unload(&vk_rt);
    if (check_player && !result) puts("PASS PLAYER | init tick shutdown");
    return result;
}

#else

typedef int malphas_pal_posix_nonempty_tu;

#endif /* !_WIN32 && !__ANDROID__ */
