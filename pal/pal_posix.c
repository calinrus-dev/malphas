#if !defined(_WIN32) && !defined(__ANDROID__)

#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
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
#endif

#include "malphas_abi.h"
#include "pal_ai.h"
#include "pal_audio.h"
#include "pal_file.h"
#include "pal_bench.h"
#include "pal_jobs.h"
#if defined(__APPLE__)
  #include "pal_macos_win.h"
#endif
#include "vk_bootstrap.h"

/* Host Callbacks (Strict <= 4 Scalar Args C ABI) */
#define MAX_REGISTERED_SCHEMAS 32u

static MalphasComponentSchema g_schemas[MAX_REGISTERED_SCHEMAS];
static uint32_t g_schema_count = 0u;
static int32_t  g_schema_validating_reload = 0;

static void* host_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    void* p = mmap(NULL, (size_t)size_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
}

static void host_free_pages(void* ptr, uint64_t size_bytes) {
    if (ptr && size_bytes > 0ULL) munmap(ptr, (size_t)size_bytes);
}

static int32_t host_register_schema(const void* schema_ptr, uint32_t count) {
    if (!schema_ptr || count == 0u || count > MAX_REGISTERED_SCHEMAS) return -1;
    const MalphasComponentSchema* incoming = (const MalphasComponentSchema*)schema_ptr;
    for (uint32_t i = 0; i < count; ++i) {
        if (incoming[i].schema_hash == 0ULL || incoming[i].element_size == 0u) return -1;
    }
    if (g_schema_validating_reload && g_schema_count > 0u) {
        if (count != g_schema_count) return -2;
        for (uint32_t i = 0; i < count; ++i) {
            if (incoming[i].schema_hash != g_schemas[i].schema_hash ||
                incoming[i].element_size != g_schemas[i].element_size ||
                incoming[i].alignment != g_schemas[i].alignment) {
                return -2;
            }
        }
        return (int32_t)count;
    }
    memcpy(g_schemas, incoming, (size_t)count * sizeof(MalphasComponentSchema));
    g_schema_count = count;
    return (int32_t)count;
}

static void host_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    (void)level;
    if (utf8_ptr && byte_len > 0u) {
        fwrite(utf8_ptr, 1u, (size_t)byte_len, stdout);
        fputc('\n', stdout);
    }
}

static int32_t host_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        return -1;
    }
    const uint64_t fsz = (uint64_t)st.st_size;
    *out_size = fsz;
    if (!out_buf) {
        close(fd);
        return 0;
    }
    if (fsz > max_bytes) {
        close(fd);
        return -2;
    }
    uint8_t* dst = (uint8_t*)out_buf;
    uint64_t off = 0ULL;
    while (off < fsz) {
        const size_t chunk = (fsz - off > 65536ULL) ? 65536u : (size_t)(fsz - off);
        ssize_t n = read(fd, dst + off, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -3;
        }
        if (n == 0) break;
        off += (uint64_t)n;
    }
    close(fd);
    *out_size = off;
    return (off == fsz) ? 0 : -4;
}

/* Hot-Reloadable Freestanding Core Module (mtime + schema_hash validated) */
typedef struct CoreModule {
    void*             handle;
    MalphasInitFn     init_fn;
    MalphasTickFn     tick_fn;
    MalphasReloadFn   reload_fn;
    MalphasShutdownFn shutdown_fn;
    uint64_t          mtime_ns;
    uint64_t          file_size;
    uint32_t          generation;
    char              staged_path[256];
} CoreModule;

static int stat_core_file(const char* path, uint64_t* out_mtime_ns, uint64_t* out_size) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#if defined(__APPLE__)
    *out_mtime_ns = (uint64_t)st.st_mtimespec.tv_sec * 1000000000ULL + (uint64_t)st.st_mtimespec.tv_nsec;
#else
    *out_mtime_ns = (uint64_t)st.st_mtim.tv_sec * 1000000000ULL + (uint64_t)st.st_mtim.tv_nsec;
#endif
    *out_size = (uint64_t)st.st_size;
    return 0;
}

static int copy_file_bytes(const char* src, const char* dst) {
    int in_fd = open(src, O_RDONLY);
    if (in_fd < 0) return -1;
    int out_fd = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0700);
    if (out_fd < 0) { close(in_fd); return -2; }
    uint8_t buf[16384];
    ssize_t n;
    int rc = 0;
    while ((n = read(in_fd, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out_fd, buf + off, (size_t)(n - off));
            if (w <= 0) { rc = -3; break; }
            off += w;
        }
        if (rc != 0) break;
    }
    if (n < 0) rc = -4;
    close(out_fd);
    close(in_fd);
    return rc;
}

#define LOAD_CORE_SYM(dst, h, name) \
    do { void* _sym = dlsym((h), (name)); memcpy(&(dst), &_sym, sizeof(dst)); } while (0)

static int core_load_staged(const char* src_path, uint32_t gen, CoreModule* out) {
    memset(out, 0, sizeof(*out));
    if (stat_core_file(src_path, &out->mtime_ns, &out->file_size) != 0 || out->file_size == 0ULL) {
        return -1;
    }
    snprintf(out->staged_path, sizeof(out->staged_path), "/tmp/malphas_core_%d_%u.so", (int)getpid(), gen);
    if (copy_file_bytes(src_path, out->staged_path) != 0) {
        unlink(out->staged_path);
        return -2;
    }
    void* h = dlopen(out->staged_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        unlink(out->staged_path);
        return -3;
    }
    out->handle     = h;
    out->generation = gen;
    LOAD_CORE_SYM(out->init_fn,     h, "malphas_init");
    LOAD_CORE_SYM(out->tick_fn,     h, "malphas_tick");
    LOAD_CORE_SYM(out->reload_fn,   h, "malphas_reload");
    LOAD_CORE_SYM(out->shutdown_fn, h, "malphas_shutdown");
    if (!out->init_fn || !out->tick_fn || !out->reload_fn || !out->shutdown_fn) {
        dlclose(h);
        unlink(out->staged_path);
        memset(out, 0, sizeof(*out));
        return -4;
    }
    return 0;
}

static void core_unload(CoreModule* m) {
    if (!m) return;
    if (m->handle) dlclose(m->handle);
    if (m->staged_path[0]) unlink(m->staged_path);
    memset(m, 0, sizeof(*m));
}

#if defined(__linux__)

#include "pal_project.h"

static int core_try_hot_reload(const char* core_path, CoreModule* active, MalphasHostTable* host) {
    uint64_t mtime_ns = 0ULL, fsize = 0ULL;
    if (stat_core_file(core_path, &mtime_ns, &fsize) != 0) return 0;
    if (mtime_ns == active->mtime_ns && fsize == active->file_size) return 0;

    CoreModule candidate;
    if (core_load_staged(core_path, active->generation + 1u, &candidate) != 0) {
        return -1;
    }
    const uint64_t prev_world = host->frame_state->world_state_ptr;
    g_schema_validating_reload = 1;
    const int32_t rc = candidate.reload_fn(host, prev_world);
    g_schema_validating_reload = 0;

    if (rc != 0) {
        fprintf(stderr, "HOT-RELOAD REJECTED | schema_hash mismatch or reload rc=%d (keeping gen=%u)\n", rc, active->generation);
        core_unload(&candidate);
        active->mtime_ns  = mtime_ns;
        active->file_size = fsize;
        return -2;
    }

    core_unload(active);
    *active = candidate;
    printf("HOT-RELOAD OK | gen=%u schemas=%u world=0x%llx\n",
           active->generation, g_schema_count, (unsigned long long)host->frame_state->world_state_ptr);
    fflush(stdout);
    return 1;
}

static int setup_inotify_watch(const char* core_path) {
    int ifd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (ifd < 0) return -1;
    char dir[512];
    const char* slash = strrchr(core_path, '/');
    if (slash && (size_t)(slash - core_path) < sizeof(dir) - 1u) {
        size_t len = (size_t)(slash - core_path);
        memcpy(dir, core_path, len);
        dir[len] = '\0';
        if (len == 0u) strcpy(dir, "/");
    } else {
        strcpy(dir, ".");
    }
    inotify_add_watch(ifd, dir, IN_CLOSE_WRITE | IN_MOVED_TO | IN_ATTRIB);
    return ifd;
}

static void drain_inotify(int ifd) {
    if (ifd < 0) return;
    char buf[1024];
    while (read(ifd, buf, sizeof(buf)) > 0) {}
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
    if (xcb_win->flush) xcb_win->flush(xcb_win->conn);
    struct pollfd pfds[2];
    nfds_t nfds = 1;
    pfds[0].fd = (int)xcb_win->fd; pfds[0].events = POLLIN; pfds[0].revents = 0;
    if (inotify_fd >= 0) {
        pfds[1].fd = inotify_fd; pfds[1].events = POLLIN; pfds[1].revents = 0;
        nfds = 2;
    }
    int prc = poll(pfds, nfds, (int)timeout_ms);
    if (prc < 0 && errno == EINTR) return 0;
    if (out_reload_ready && prc > 0 && inotify_fd >= 0 && (pfds[1].revents & POLLIN)) {
        *out_reload_ready = 1u;
    }
    return (int32_t)prc;
}

#endif /* __linux__ */

int main(int argc, char** argv) {
    (void)signal(SIGPIPE, SIG_IGN);
    int headless = 0, check_player = 0, headless_ren = 0, has_pick_at = 0, has_click_at = 0, force_guides = 0, force_ai_open = 0;
    uint32_t req_w = 1280u, req_h = 720u, max_frames = 0u, verify_idle_ms = 0u, spawn_n = 0u, swarm_n = 0u, swarm_mode = 0u;
    float pick_at_x = 0.0f, pick_at_y = 0.0f, click_at_x = 0.0f, click_at_y = 0.0f;
    const char *screenshot_ppm = NULL, *shader_dir = "./build/shaders", *pak_path = NULL, *ai_ipc_path = NULL;
    MalphasBenchConfig bench;
    malphas_bench_config_init(&bench);
    const char* env_swarm      = getenv("MALPHAS_SWARM_COUNT");
    if (env_swarm && env_swarm[0] != '\0') swarm_n = (uint32_t)strtoul(env_swarm, NULL, 10);

#if defined(__linux__)
    ProjectIo project = {0};
    int updates_fd = -1;
    const char* stage = NULL;
    const char* systems_lib = NULL;
    void* systems = NULL;
#endif
    const char* core_lib = NULL;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--headless-check") == 0) headless = 1;
        else if (strcmp(argv[i], "--check-player") == 0) check_player = 1;
        else if (strcmp(argv[i], "--headless-render") == 0) headless_ren = 1;
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) req_w = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--height") == 0 && i + 1 < argc) req_h = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--core") == 0 && i + 1 < argc) core_lib = argv[++i];
        else if (strcmp(argv[i], "--shaders") == 0 && i + 1 < argc) shader_dir = argv[++i];
#if defined(__linux__)
        else if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) project.root = argv[++i];
        else if (strcmp(argv[i], "--updates-fd") == 0 && i + 1 < argc) updates_fd = atoi(argv[++i]);
        else if (strcmp(argv[i], "--systems-stage") == 0 && i + 1 < argc) stage = argv[++i];
        else if (strcmp(argv[i], "--systems-lib") == 0 && i + 1 < argc) systems_lib = argv[++i];
#endif
        else if (strcmp(argv[i], "--pak") == 0 && i + 1 < argc) pak_path = argv[++i];
        else if (strcmp(argv[i], "--max-frames") == 0 && i + 1 < argc) max_frames = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--screenshot") == 0 && i + 1 < argc) screenshot_ppm = argv[++i];
        else if (strcmp(argv[i], "--verify-idle-ms") == 0 && i + 1 < argc) verify_idle_ms = (uint32_t)strtoul(argv[++i], NULL, 10);
        else if (strcmp(argv[i], "--pick-at") == 0 && i + 1 < argc) {
            if (sscanf(argv[++i], "%f,%f", &pick_at_x, &pick_at_y) == 2) has_pick_at = 1;
        } else if (strcmp(argv[i], "--click-at") == 0 && i + 1 < argc) {
            if (sscanf(argv[++i], "%f,%f", &click_at_x, &click_at_y) == 2) has_click_at = 1;
        } else if (strcmp(argv[i], "--guides-overlay") == 0) { force_guides = 1;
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
            if (!parsed) core_lib = argv[i];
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
#endif

    MALPHAS_ALIGN(64) MalphasVkCaps      vk_caps;
    MALPHAS_ALIGN(64) MalphasFrameState  frame = {0};
    MALPHAS_ALIGN(64) MalphasHostTable   host = {0};
    MalphasHostIoTable io_table = {0};
    MalphasVkRuntime   vk_rt;
    io_table.read_file  = host_read_file;
    io_table.write_file = malphas_write_file;
    MalphasAudioHost* audio_host = pal_audio_attach(&io_table);
    frame.io_table_ptr  = (uint64_t)(uintptr_t)&io_table;
    frame.dpi_scale     = 1.0f;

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

    if (headless && !check_player) {
        printf("PAL=posix(%u) ABI=%u VK_RC=%d GPU=\"%s\" TIER=%u SUBGROUP=%u VRAM=%lluMiB XFER=0x%x MAX_INST=%u WL=%u XCB=%u\n",
               plat, host.abi_version, vk_rc,
               vk_rc == 0 ? vk_rt.device_name : "none",
               vk_caps.hw_ray_query, vk_caps.subgroup_size,
               (unsigned long long)(vk_caps.vram_bytes / (1024ULL * 1024ULL)),
               vk_caps.transfer_caps, vk_caps.max_gpu_instances,
               vk_rt.has_wayland_surface, vk_rt.has_xcb_surface);
        pal_audio_detach(audio_host);
        malphas_vk_unload(&vk_rt);
        return 0;
    }

    CoreModule core;
    if (core_load_staged(core_lib, 0u, &core) != 0) {
        fprintf(stderr, "error: failed to load freestanding core '%s'\n", core_lib);
        pal_audio_detach(audio_host); malphas_vk_unload(&vk_rt);
        return 1;
    }

    if (core.init_fn(&host) != 0) {
        fprintf(stderr, "error: malphas_init failed\n");
        core_unload(&core); pal_audio_detach(audio_host); malphas_vk_unload(&vk_rt);
        return 2;
    }

    int result = 0;
    if (check_player) {
        frame.dt_seconds = 1.0f / 60.0f;
        frame.fb_width = req_w;
        frame.fb_height = req_h;
#if defined(__linux__)
        if (project.root) {
            if (systems_lib && project_load_library(&project, systems_lib, &systems, &host) != 0) result = 4;
            else if (stage) project_refresh(&project, stage, &systems, &host);
            project.base = io_table;
            frame.io_table_ptr = (uint64_t)(uintptr_t)&project;
            frame.frame_flags |= MALPHAS_FRAME_FLAG_PROJECT;
        }
#endif
        if (!result && (!frame.world_state_ptr || core.tick_fn(&host) != 0)) result = 3;
        if (!result) {
            frame.frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
            if (core.tick_fn(&host) != 0 || (frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_REQUEST) ||
                !(frame.frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED)) {
                fprintf(stderr, "Player did not acknowledge close\n");
                result = 5;
            }
        }
#if defined(__linux__)
        frame.io_table_ptr = (uint64_t)(uintptr_t)&io_table;
        frame.frame_flags &= ~MALPHAS_FRAME_FLAG_PROJECT;
#endif
        goto shutdown;
    }
#if defined(__linux__)
    MalphasWaylandWindow wl_win;
    MalphasXcbWindow     xcb_win;
    memset(&wl_win, 0, sizeof(wl_win));
    memset(&xcb_win, 0, sizeof(xcb_win));
    xcb_win.fd = -1;

    void* vk_renderer = NULL;
    int use_wayland = 0, use_headless = 0, have_window = 0;
    const char* title = "Malphas Engine — Visual Workbench (Vulkan 1.3)";
    const char* force_backend = getenv("MALPHAS_BACKEND");
    const char* wl_disp = getenv("WAYLAND_DISPLAY");
    if (pak_path && pak_path[0] != '\0') (void)setenv("MALPHAS_PAK", pak_path, 1);
    if (headless_ren && vk_rc == 0) {
        if (malphas_vk_renderer_create_headless(&vk_rt, &vk_caps, req_w, req_h, shader_dir, &vk_renderer) == 0) {
            use_headless = 1; have_window = 1;
            if (max_frames == 0u) max_frames = 3u;
        }
    }
    const int try_wl  = !use_headless && (wl_disp != NULL && wl_disp[0] != '\0') && (force_backend == NULL || strcmp(force_backend, "xcb") != 0);
    const int try_xcb = !use_headless && (force_backend == NULL || strcmp(force_backend, "wayland") != 0);

    if (vk_rc == 0 && try_wl && vk_rt.has_wayland_surface != 0u) {
        if (pal_wl_open(&wl_win, req_w, req_h, title) == 0) {
            if (malphas_vk_renderer_create_wayland(&vk_rt, &vk_caps, wl_win.display, wl_win.surface, wl_win.width, wl_win.height, shader_dir, &vk_renderer) == 0) {
                use_wayland = 1; have_window = 1;
            } else { pal_wl_close(&wl_win); }
        }
    }

    if (!have_window && vk_rc == 0 && try_xcb && vk_rt.has_xcb_surface != 0u) {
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
        io_table.render_table_ptr = (uint64_t)(uintptr_t)malphas_vk_renderer_render_table_ptr(vk_renderer);
        MalphasBenchStats bench_stats;
        MalphasBenchClock bench_clock = {0};
        malphas_bench_stats_init(&bench_stats, bench.bench_frames);
        const int inotify_fd = setup_inotify_watch(core_lib);
        const int is_player  = (strstr(core_lib, "player") != NULL);
        MalphasAiRuntime* ai_rt = is_player ? NULL : pal_ai_create(NULL, ai_ipc_path);
        MalphasAiBridgeTable ai_bridge;
        memset(&ai_bridge, 0, sizeof(ai_bridge));
        if (ai_rt) {
            pal_ai_fill_bridge(ai_rt, &ai_bridge);
            frame.ai_bridge_ptr = (uint64_t)(uintptr_t)&ai_bridge;
        }
        int wake_mux_fd = epoll_create1(EPOLL_CLOEXEC);
        if (project.root && stage && inotify_fd >= 0) (void)inotify_add_watch(inotify_fd, stage, IN_MOVED_TO);
        if (wake_mux_fd >= 0) {
            if (updates_fd >= 0 && project.root && stage) {
                struct epoll_event ev = { EPOLLIN, { .fd = updates_fd } };
                if (epoll_ctl(wake_mux_fd, EPOLL_CTL_ADD, updates_fd, &ev) == 0) project.busy = 1;
                else project_update_error(&project, &updates_fd);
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
        }
        const int poll_extra_fd = (wake_mux_fd >= 0) ? wake_mux_fd : inotify_fd;
        MalphasInputEvent events[64];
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
        int running = 1, idle_verified = 0;

        while (running) {
            uint32_t need_resize = 0u, closed = 0u, ev_count = 0u;
            if (!use_headless) {
                ev_count = use_wayland
                    ? pal_wl_drain_events(&wl_win, events, 64u, &need_resize, &closed)
                    : malphas_xcb_drain_events(&xcb_win, events, 64u, &need_resize, &closed);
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
            const char* init_keys = getenv("MALPHAS_INIT_KEYS");
            if (init_keys && rendered_frames == 1u) {
                for (const char* kp = init_keys; *kp && ev_count < 63u; ++kp) {
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY, (uint32_t)(unsigned char)*kp, 0.0f, 0.0f };
                    events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_KEY_UP, (uint32_t)(unsigned char)*kp, 0.0f, 0.0f };
                }
            }

            const int reloaded = core_try_hot_reload(core_lib, &core, &host);
            if (reloaded > 0 && ev_count < 64u) {
                events[ev_count++] = (MalphasInputEvent){ MALPHAS_EVENT_RESIZE, 0u, (float)win_w, (float)win_h };
            }

            const double t_now = now_monotonic_sec();
            frame.dt_seconds   = (float)(t_now - t_prev);
            frame.time_seconds = (float)(t_now - t_start);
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

            if (project.root && (stage || systems_lib)) {
                if (updates_fd >= 0) {
                    project_receive(&project, &updates_fd);
                    frame.frame_flags |= PROJECT_UPDATES_FLAG;
                }
                if (systems_lib && !systems) (void)project_load_library(&project, systems_lib, &systems, &host);
                else if (stage && (frame.request_idle_wait || frame.frame_index % 12u == 0)) project_refresh(&project, stage, &systems, &host);
                project.base = io_table;
                frame.io_table_ptr = (uint64_t)(uintptr_t)&project;
                frame.frame_flags |= MALPHAS_FRAME_FLAG_PROJECT;
            }
            core.tick_fn(&host);
            frame.io_table_ptr = (uint64_t)(uintptr_t)&io_table;
            if (updates_fd >= 0) project_request(&project, &updates_fd);
            frame.frame_flags &= ~(MALPHAS_FRAME_FLAG_PROJECT | PROJECT_UPDATES_FLAG);
            if (bench.hide_ui) { frame.ui_primitive_count = 0u; frame.vp_x = 0u; frame.vp_y = 0u; frame.vp_w = win_w; frame.vp_h = win_h; }
            if (bench.cam_override != 0u && frame.camera_gpu_ptr != 0ULL) {
                malphas_bench_write_camera(&bench, frame.vp_w ? frame.vp_w : win_w, frame.vp_h ? frame.vp_h : win_h, (void*)(uintptr_t)frame.camera_gpu_ptr);
                frame.frame_flags |= MALPHAS_FRAME_FLAG_CAMERA_WRITTEN;
            }

            if (!use_headless) {
                if (use_wayland) pal_wl_set_cursor(&wl_win, frame.cursor_shape);
                else malphas_xcb_set_cursor(&xcb_win, frame.cursor_shape);
            }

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

            /* Check for on-demand AI agent viewport capture request before entering idle wait */
            char ai_cap_dst[192], ai_cap_tmp[216];
            uint32_t ai_cap_win = 0u, ai_cap_max_w = 640u;
            const int has_ai_cap = pal_ai_poll_capture_req(
                ai_rt, ai_cap_dst, (uint32_t)sizeof(ai_cap_dst), &ai_cap_win, &ai_cap_max_w
            );

            /* Never block in idle poll(-1) while GPU pick readback, headless render, or capture is pending */
            if (!use_headless && frame.request_idle_wait != 0u && frame.pick_drain_frames == 0u && !has_ai_cap) {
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
                        if (reload_ready) { drain_inotify(inotify_fd); pal_ai_drain_wake(ai_rt); }
                        continue;
                    }
                    printf("IDLE_VERIFY | wall=%.1fms cpu=%.3fms (%.3f%%) gpu_frames_during_idle=%u poll_rc=%d\n",
                           wall_ms, cpu_delta, cpu_pct, rendered_frames - f0, prc);
                    fflush(stdout);
                    idle_verified = 1;
                    if (max_frames > 0u) break;
                    continue;
                }

                int32_t prc = wait_for_os_or_reload(
                    use_wayland, &wl_win, &xcb_win, poll_extra_fd, -1, &reload_ready
                );
                if (prc < 0) { running = 0; break; }
                if (reload_ready) { drain_inotify(inotify_fd); pal_ai_drain_wake(ai_rt); }
                continue;
            }

            const uint32_t sel_id      = frame.selected_entity_id;
            const uint32_t show_guides = (frame.frame_flags & MALPHAS_FRAME_FLAG_SHOW_GUIDES) ? 1u : 0u;
            last_sel_id = sel_id;

            const int capture_now = (screenshot_ppm != NULL) &&
                                    ((max_frames == 0u && rendered_frames == 1u) ||
                                     (max_frames > 0u && rendered_frames + 1u == max_frames));
            const char* active_ppm = capture_now ? screenshot_ppm : NULL;
            if (!active_ppm && has_ai_cap) {
                snprintf(ai_cap_tmp, sizeof(ai_cap_tmp), "%s.raw", ai_cap_dst);
                active_ppm = ai_cap_tmp;
            }

            int32_t drc = malphas_vk_renderer_draw_frame(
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
            if (has_ai_cap) {
                uint32_t cw = 0u, ch = 0u;
                const uint32_t cx = ai_cap_win ? 0u : frame.vp_x;
                const uint32_t cy = ai_cap_win ? 0u : frame.vp_y;
                const uint32_t c_w = ai_cap_win ? frame.fb_width : frame.vp_w;
                const uint32_t c_h = ai_cap_win ? frame.fb_height : frame.vp_h;
                const char* src_p = capture_now ? screenshot_ppm : ai_cap_tmp;
                int32_t cok = (drc == 0) && pal_ai_crop_downsample_ppm(
                    src_p, ai_cap_dst, cx, cy, c_w, c_h, ai_cap_max_w, &cw, &ch
                );
                if (!capture_now) (void)unlink(ai_cap_tmp);
                pal_ai_complete_capture(ai_rt, cok, cw, ch, cok ? "" : "swapchain_capture_failed");
            }
            if (drc < 0) {
                fprintf(stderr, "error: Vulkan draw_frame failed (rc=%d)\n", drc);
                break;
            }
            if (drc == 0) {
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

        malphas_bench_stats_print(&bench_stats, &bench, win_w, win_h);
        malphas_bench_stats_destroy(&bench_stats);
        printf("WORKBENCH EXIT | backend=%s rendered_frames=%u idle_waits=%u selected=%u picked=%llu ui_prims=%u reloads=%u\n",
               be_name,
               rendered_frames, idle_entries, last_sel_id,
               (unsigned long long)vk_caps.picked_entity_id,
               frame.ui_primitive_count, core.generation);

        if (wake_mux_fd >= 0) close(wake_mux_fd);
        if (inotify_fd >= 0) close(inotify_fd);
        if (ai_rt) pal_ai_destroy(ai_rt);
        if (systems) dlclose(systems);
        io_table.render_table_ptr = 0ULL; malphas_vk_renderer_destroy(vk_renderer);
        if (!use_headless) {
            if (use_wayland) pal_wl_close(&wl_win);
            else malphas_xcb_window_destroy(&xcb_win);
        }
    } else
#elif defined(__APPLE__)
    const MalphasMacosRunDesc md = {
        &host, &io_table, &vk_rt, &vk_caps, &frame, &bench, core.tick_fn,
        shader_dir, pak_path, screenshot_ppm, req_w, req_h, max_frames,
        swarm_n, swarm_mode, headless_ren, vk_rc
    };
    if (malphas_macos_run_workbench(&md) != 0) result = 3;
    goto shutdown;
#endif
    {
        core.tick_fn(&host);
    }

shutdown:
    core.shutdown_fn(&host);
    if (check_player && frame.world_state_ptr) result = 4;
    core_unload(&core);
    pal_audio_detach(audio_host);
    malphas_job_pool_shutdown();
    malphas_vk_unload(&vk_rt);
    if (check_player && !result) puts("PASS PLAYER | init tick shutdown");
    return result;
}

#else

typedef int malphas_pal_posix_nonempty_tu;

#endif /* !_WIN32 && !__ANDROID__ */
