#ifndef MALPHAS_PAL_WIN32_CORE_H
#define MALPHAS_PAL_WIN32_CORE_H

/*
 * Portable C11 Win32 core DLL hot-reload and frame-step state machine.
 * Shared directly between pal_win32.c and cross-platform C11 tests.
 */
#include <stdint.h>
#include <string.h>
#include "malphas_abi.h"
#include "pal_bench.h"
#include "stolas_keys.h"

#ifdef __cplusplus
extern "C" {
#endif

#define WIN32_CORE_STAGED_PATH_CAP 512u

#define WIN32_STEP_OK          0
#define WIN32_STEP_STOP        1
#define WIN32_STEP_RETRY       2
#define WIN32_STEP_ERR_RENDER (-1)
#define WIN32_STEP_ERR_TICK   (-2)
#define WIN32_STEP_ERR_DRAW   (-3)

typedef struct Win32CoreOps {
    int32_t (*stat_file)(void* ctx, const char* path, uint64_t* out_mtime, uint64_t* out_size);
    int32_t (*stage_and_load)(
        void*       ctx,
        const char* src_path,
        uint32_t    gen,
        void**      out_handle,
        char*       out_staged,
        uint32_t    staged_cap
    );
    void*   (*resolve_sym)(void* ctx, void* handle, const char* sym_name);
    void    (*unload_module)(void* ctx, void* handle, const char* staged_path);
    void    (*set_schema_validating)(void* ctx, int32_t validating);
} Win32CoreOps;

typedef struct Win32CoreLib {
    void*             handle;
    uint64_t          mtime;
    uint64_t          file_size;
    uint32_t          generation;
    uint32_t          next_gen;
    MalphasInitFn     init_fn;
    MalphasTickFn     tick_fn;
    MalphasReloadFn   reload_fn;
    MalphasShutdownFn shutdown_fn;
    char              staged_path[WIN32_CORE_STAGED_PATH_CAP];
} Win32CoreLib;

typedef struct Win32FrameOps {
    int32_t (*begin_frame)(void* ctx, uint64_t frame_index);
    double  (*last_gpu_us)(void* ctx);
    void    (*after_tick)(void* ctx);
    int32_t (*draw_frame)(void* ctx, const char* capture_ppm_path);
} Win32FrameOps;

typedef struct Win32FrameLoopState {
    MalphasBenchClock bench_clock;
    uint32_t          rendered_frames;
    uint32_t          max_frames;
    int32_t           last_error_rc;
} Win32FrameLoopState;

/* Position of a mouse that reports positions, in pixels. */
typedef struct Win32RawMouse {
    float   at[2];
    int32_t has_position;
} Win32RawMouse;

/* Motion of a raw mouse report in pixels. Most mice report counts. Tablets, remote desktops and virtual machines report a
 * position from 0 to 65535 over the screen, and the first one after a capture only tells where they are. */
static inline void win32_raw_motion(
    Win32RawMouse* mouse, int32_t is_position, int32_t x, int32_t y, int32_t screen_w, int32_t screen_h, float out[2]
) {
    out[0] = (float)x;
    out[1] = (float)y;
    if (!is_position) return;
    const float at[2] = { (float)x * (float)screen_w / 65535.0f, (float)y * (float)screen_h / 65535.0f };
    for (uint32_t i = 0u; i < 2u; ++i) {
        out[i]       = mouse->has_position ? at[i] - mouse->at[i] : 0.0f;
        mouse->at[i] = at[i];
    }
    mouse->has_position = 1;
}

/* Codepoint that a WM_CHAR unit of a Unicode window types, or 0. AltGr reports Ctrl and Alt together. */
static inline uint32_t win32_text_char(uint32_t unit, uint32_t mods) {
    const uint32_t chord = mods & (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT);
    return stolas_is_text(unit) && (chord == 0u || chord == (MALPHAS_MOD_CTRL | MALPHAS_MOD_ALT)) ? unit : 0u;
}

static inline int32_t win32_core_resolve_exports(
    Win32CoreLib* dst, void* handle, const Win32CoreOps* ops, void* ops_ctx
) {
    void* s_init     = ops->resolve_sym(ops_ctx, handle, "malphas_init");
    void* s_tick     = ops->resolve_sym(ops_ctx, handle, "malphas_tick");
    void* s_reload   = ops->resolve_sym(ops_ctx, handle, "malphas_reload");
    void* s_shutdown = ops->resolve_sym(ops_ctx, handle, "malphas_shutdown");
    if (!s_init || !s_tick || !s_reload || !s_shutdown) {
        return -3;
    }
    memcpy(&dst->init_fn,     &s_init,     sizeof(dst->init_fn));
    memcpy(&dst->tick_fn,     &s_tick,     sizeof(dst->tick_fn));
    memcpy(&dst->reload_fn,   &s_reload,   sizeof(dst->reload_fn));
    memcpy(&dst->shutdown_fn, &s_shutdown, sizeof(dst->shutdown_fn));
    return 0;
}

static inline void win32_core_unload(
    Win32CoreLib* lib, const Win32CoreOps* ops, void* ops_ctx
) {
    if (!lib) return;
    if (ops && ops->unload_module && (lib->handle || lib->staged_path[0] != '\0')) {
        ops->unload_module(ops_ctx, lib->handle, lib->staged_path);
    }
    memset(lib, 0, sizeof(*lib));
}

/*
 * Loads and validates the initial core DLL before entering the frame loop.
 * Fails nonzero if the file is missing, cannot load, lacks any required export,
 * or malphas_init returns nonzero.
 */
static inline int32_t win32_core_load_initial(
    Win32CoreLib*       lib,
    const char*         dll_path,
    MalphasHostTable*   host,
    const Win32CoreOps* ops,
    void*               ops_ctx
) {
    if (!lib || !dll_path || dll_path[0] == '\0' || !host || !host->frame_state || !ops ||
        !ops->stat_file || !ops->stage_and_load || !ops->resolve_sym || !ops->unload_module) {
        return -1;
    }
    memset(lib, 0, sizeof(*lib));

    uint64_t mtime = 0ULL, fsize = 0ULL;
    if (ops->stat_file(ops_ctx, dll_path, &mtime, &fsize) != 0 || fsize == 0ULL) {
        return -1;
    }

    Win32CoreLib cand;
    memset(&cand, 0, sizeof(cand));
    cand.mtime      = mtime;
    cand.file_size  = fsize;
    cand.generation = 0u;
    cand.next_gen   = 1u;

    if (ops->stage_and_load(ops_ctx, dll_path, 0u, &cand.handle,
                            cand.staged_path, WIN32_CORE_STAGED_PATH_CAP) != 0 ||
        !cand.handle) {
        if (cand.handle || cand.staged_path[0] != '\0') {
            ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        }
        return -2;
    }
    if (win32_core_resolve_exports(&cand, cand.handle, ops, ops_ctx) != 0) {
        ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        return -3;
    }
    const int32_t init_rc = cand.init_fn(host);
    if (init_rc != 0) {
        ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        return init_rc < 0 ? init_rc : -4;
    }

    *lib = cand;
    return 0;
}

/*
 * Validates a candidate replacement DLL (load + all 4 exports + reload_fn == 0)
 * BEFORE unloading or replacing the active DLL.
 * Returns 1 on successful swap, 0 if unchanged/temporarily absent, <0 if rejected.
 */
static inline int32_t win32_core_try_reload(
    Win32CoreLib*       active,
    const char*         dll_path,
    MalphasHostTable*   host,
    const Win32CoreOps* ops,
    void*               ops_ctx
) {
    if (!active || !active->handle || !dll_path || dll_path[0] == '\0' || !host ||
        !host->frame_state || !ops || !ops->stat_file || !ops->stage_and_load ||
        !ops->resolve_sym || !ops->unload_module) {
        return -1;
    }

    uint64_t mtime = 0ULL, fsize = 0ULL;
    if (ops->stat_file(ops_ctx, dll_path, &mtime, &fsize) != 0 || fsize == 0ULL) {
        return 0;
    }
    if (mtime == active->mtime && fsize == active->file_size) {
        return 0;
    }

    const uint32_t gen = active->next_gen++;
    Win32CoreLib cand;
    memset(&cand, 0, sizeof(cand));
    cand.mtime      = mtime;
    cand.file_size  = fsize;
    cand.generation = gen;
    cand.next_gen   = active->next_gen;

    if (ops->stage_and_load(ops_ctx, dll_path, gen, &cand.handle,
                            cand.staged_path, WIN32_CORE_STAGED_PATH_CAP) != 0 ||
        !cand.handle) {
        if (cand.handle || cand.staged_path[0] != '\0') {
            ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        }
        return -2;
    }
    if (win32_core_resolve_exports(&cand, cand.handle, ops, ops_ctx) != 0) {
        ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        active->mtime     = mtime;
        active->file_size = fsize;
        return -3;
    }

    const uint64_t prev_world = host->frame_state->world_state_ptr;
    if (ops->set_schema_validating) ops->set_schema_validating(ops_ctx, 1);
    const int32_t rc = cand.reload_fn(host, prev_world);
    if (ops->set_schema_validating) ops->set_schema_validating(ops_ctx, 0);

    if (rc != 0) {
        host->frame_state->world_state_ptr = prev_world;
        ops->unload_module(ops_ctx, cand.handle, cand.staged_path);
        active->mtime     = mtime;
        active->file_size = fsize;
        return rc < 0 ? rc : -4;
    }

    ops->unload_module(ops_ctx, active->handle, active->staged_path);
    *active = cand;
    return 1;
}

static inline void win32_frame_loop_init(Win32FrameLoopState* loop, uint32_t max_frames) {
    if (!loop) return;
    memset(loop, 0, sizeof(*loop));
    loop->max_frames = max_frames;
}

/*
 * Executes one Win32 frame iteration: hot-reload check, begin_frame + lagged
 * benchmark recording, core tick (stops before draw on error), and draw with
 * out-of-date retry (rc == 1) and fatal error handling (rc < 0).
 */
static inline int32_t win32_frame_step(
    Win32FrameLoopState*      loop,
    Win32CoreLib*             core,
    const char*               dll_path,
    MalphasHostTable*         host,
    const MalphasBenchConfig* bench,
    MalphasBenchStats*        bench_stats,
    double                    now_sec,
    int32_t                   has_renderer,
    int32_t                   can_draw,
    const char*               screenshot_ppm,
    const Win32CoreOps*       core_ops,
    void*                     core_ops_ctx,
    const Win32FrameOps*      frame_ops,
    void*                     frame_ops_ctx
) {
    if (!loop || !core || !core->tick_fn || !host || !host->frame_state) {
        return WIN32_STEP_ERR_TICK;
    }
    MalphasFrameState* frame = host->frame_state;

    (void)win32_core_try_reload(core, dll_path, host, core_ops, core_ops_ctx);

    if (has_renderer && frame_ops && frame_ops->begin_frame) {
        const int32_t brc = frame_ops->begin_frame(frame_ops_ctx, frame->frame_index);
        if (brc < 0) {
            loop->last_error_rc = brc;
            return WIN32_STEP_ERR_RENDER;
        }
        if (bench && bench->bench_frames > 0u && bench_stats && frame_ops->last_gpu_us) {
            double wall_us = 0.0;
            if (malphas_bench_frame_wall_us(&loop->bench_clock, loop->rendered_frames, now_sec, &wall_us)) {
                malphas_bench_stats_record(
                    bench_stats, bench->warmup_frames,
                    frame_ops->last_gpu_us(frame_ops_ctx), wall_us
                );
            }
        }
    }

    frame->dirty_packet_count = 0u;
    const int32_t tick_rc = core->tick_fn(host);
    if (tick_rc != 0) {
        loop->last_error_rc = tick_rc;
        return WIN32_STEP_ERR_TICK;
    }

    if (frame_ops && frame_ops->after_tick) {
        frame_ops->after_tick(frame_ops_ctx);
    }

    if ((frame->frame_flags & MALPHAS_FRAME_FLAG_CLOSE_APPROVED) != 0u) {
        return WIN32_STEP_STOP;
    }

    if (has_renderer && can_draw && frame_ops && frame_ops->draw_frame) {
        const char* cap_path =
            (screenshot_ppm != NULL &&
             ((loop->max_frames == 0u && loop->rendered_frames == 1u) ||
              (loop->max_frames > 0u && loop->rendered_frames + 1u == loop->max_frames)))
            ? screenshot_ppm
            : NULL;
        int32_t drc = frame_ops->draw_frame(frame_ops_ctx, cap_path);
        if (drc == 1) {
            drc = frame_ops->draw_frame(frame_ops_ctx, cap_path);
        }
        if (drc < 0) {
            loop->last_error_rc = drc;
            return WIN32_STEP_ERR_DRAW;
        }
        if (drc == 1) {
            return WIN32_STEP_RETRY;
        }
        loop->rendered_frames += 1u;
        frame->frame_index += 1ULL;
        if (frame->pick_drain_frames > 0u) frame->pick_drain_frames -= 1u;
        if (loop->max_frames > 0u && loop->rendered_frames >= loop->max_frames) {
            return WIN32_STEP_STOP;
        }
        return WIN32_STEP_OK;
    }

    if (!has_renderer) {
        if (frame->pick_drain_frames > 0u) frame->pick_drain_frames -= 1u;
        frame->frame_index += 1ULL;
    }
    return WIN32_STEP_OK;
}

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_WIN32_CORE_H */
