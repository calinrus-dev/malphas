/*
 * Cross-platform C11 gate suite for Win32 PAL core loader (#226) and
 * Win32 benchmark sample budgeting, incomplete reporting, and retry handling (#227).
 * Compiles cleanly under Linux/macOS Clang/GCC (-std=c11 -Wall -Wextra -Werror)
 * with ASan/UBSan and Windows MSVC (/std:c11 /W4 /WX).
 */
#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif
#if defined(__GNUC__) && !defined(__clang__)
  /* pal_asset_reload.h truncates long paths into last_action on purpose. */
  #pragma GCC diagnostic ignored "-Wformat-truncation"
#endif

#include "malphas_abi.h"
#include "pal_args.h"
#include "pal_bench.h"
#include "pal_win32_core.h"
#include "pal_win32_project.h"
#include "pal_resource.h"
#if defined(_WIN32)
  #include "pal_win32_host.h"
#endif

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, msg)                                                           \
    do {                                                                           \
        if (!(cond)) {                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg));      \
            return 1;                                                              \
        }                                                                          \
    } while (0)

/* =========================================================================
 * Mock Core Registry for Issue #226 Loader & Hot-Reload State Machine Tests
 * ========================================================================= */
typedef struct MockCoreSlot {
    int32_t           id;
    int32_t           loaded;
    int32_t           unload_count;
    int32_t           init_calls;
    int32_t           tick_calls;
    int32_t           reload_calls;
    int32_t           shutdown_calls;
    uint64_t          last_world_seen;
    int32_t           has_init;
    int32_t           has_tick;
    int32_t           has_reload;
    int32_t           has_shutdown;
    MalphasInitFn     init_fn;
    MalphasTickFn     tick_fn;
    MalphasReloadFn   reload_fn;
    MalphasShutdownFn shutdown_fn;
} MockCoreSlot;

typedef struct MockLoaderEnv {
    int32_t       file_exists;
    uint64_t      mtime;
    uint64_t      file_size;
    int32_t       stage_load_rc;
    MockCoreSlot* current_on_disk;
    int32_t       schema_validating;
} MockLoaderEnv;

static MockCoreSlot g_slot_a;
static MockCoreSlot g_slot_b;
static MockCoreSlot g_slot_c;
static int32_t      g_tick_override_rc = 0;

static int32_t core_a_init(MalphasHostTable* host) {
    g_slot_a.init_calls++;
    host->frame_state->world_state_ptr = 0xCAFE0001ULL;
    return 0;
}
static int32_t core_a_init_fail(MalphasHostTable* host) {
    (void)host;
    g_slot_a.init_calls++;
    return -5;
}
static int32_t core_a_tick(MalphasHostTable* host) {
    g_slot_a.tick_calls++;
    g_slot_a.last_world_seen = host->frame_state->world_state_ptr;
    return g_tick_override_rc;
}
static int32_t core_a_reload(MalphasHostTable* host, uint64_t prev_world) {
    g_slot_a.reload_calls++;
    g_slot_a.last_world_seen = prev_world;
    host->frame_state->world_state_ptr = prev_world;
    return 0;
}
static void core_a_shutdown(MalphasHostTable* host) {
    g_slot_a.shutdown_calls++;
    host->frame_state->world_state_ptr = 0ULL;
}

static int32_t core_b_init(MalphasHostTable* host) {
    (void)host;
    g_slot_b.init_calls++;
    return 0;
}
static int32_t core_b_tick(MalphasHostTable* host) {
    g_slot_b.tick_calls++;
    g_slot_b.last_world_seen = host->frame_state->world_state_ptr;
    return 0;
}
static int32_t core_b_reload_reject(MalphasHostTable* host, uint64_t prev_world) {
    g_slot_b.reload_calls++;
    g_slot_b.last_world_seen = prev_world;
    /* Attempt to corrupt world pointer before returning -1 to verify host rollback. */
    host->frame_state->world_state_ptr = 0xDEADBEEFULL;
    return -1;
}
static void core_b_shutdown(MalphasHostTable* host) {
    (void)host;
    g_slot_b.shutdown_calls++;
}

static int32_t core_c_init(MalphasHostTable* host) {
    (void)host;
    g_slot_c.init_calls++;
    return 0;
}
static int32_t core_c_tick(MalphasHostTable* host) {
    g_slot_c.tick_calls++;
    g_slot_c.last_world_seen = host->frame_state->world_state_ptr;
    return 0;
}
static int32_t core_c_reload_ok(MalphasHostTable* host, uint64_t prev_world) {
    g_slot_c.reload_calls++;
    g_slot_c.last_world_seen = prev_world;
    host->frame_state->world_state_ptr = prev_world;
    return 0;
}
static void core_c_shutdown(MalphasHostTable* host) {
    g_slot_c.shutdown_calls++;
    host->frame_state->world_state_ptr = 0ULL;
}

static int32_t mock_stat_file(void* ctx, const char* path, uint64_t* out_mtime, uint64_t* out_size) {
    (void)path;
    MockLoaderEnv* env = (MockLoaderEnv*)ctx;
    if (!env->file_exists) return -1;
    *out_mtime = env->mtime;
    *out_size  = env->file_size;
    return 0;
}

static int32_t mock_stage_and_load(
    void* ctx, const char* src_path, uint32_t gen, void** out_handle,
    char* out_staged, uint32_t staged_cap
) {
    (void)src_path;
    MockLoaderEnv* env = (MockLoaderEnv*)ctx;
    *out_handle = NULL;
    if (env->stage_load_rc != 0 || !env->current_on_disk) return -2;
    snprintf(out_staged, (size_t)staged_cap, "staged_core_gen_%u.dll", gen);
    env->current_on_disk->loaded = 1;
    *out_handle = (void*)env->current_on_disk;
    return 0;
}

static void* mock_resolve_sym(void* ctx, void* handle, const char* sym_name) {
    (void)ctx;
    MockCoreSlot* s = (MockCoreSlot*)handle;
    void* out = NULL;
    if (strcmp(sym_name, "malphas_init") == 0 && s->has_init) {
        memcpy(&out, &s->init_fn, sizeof(out));
    } else if (strcmp(sym_name, "malphas_tick") == 0 && s->has_tick) {
        memcpy(&out, &s->tick_fn, sizeof(out));
    } else if (strcmp(sym_name, "malphas_reload") == 0 && s->has_reload) {
        memcpy(&out, &s->reload_fn, sizeof(out));
    } else if (strcmp(sym_name, "malphas_shutdown") == 0 && s->has_shutdown) {
        memcpy(&out, &s->shutdown_fn, sizeof(out));
    }
    return out;
}

static void mock_unload_module(void* ctx, void* handle, const char* staged_path) {
    (void)ctx;
    (void)staged_path;
    if (handle) {
        MockCoreSlot* s = (MockCoreSlot*)handle;
        s->loaded = 0;
        s->unload_count++;
    }
}

static void mock_set_schema_validating(void* ctx, int32_t validating) {
    MockLoaderEnv* env = (MockLoaderEnv*)ctx;
    env->schema_validating = validating;
}

static const Win32CoreOps g_mock_core_ops = {
    mock_stat_file,
    mock_stage_and_load,
    mock_resolve_sym,
    mock_unload_module,
    mock_set_schema_validating
};

/* =========================================================================
 * Mock Renderer for Issue #226 Error Gates & Issue #227 Bench Simulation
 * ========================================================================= */
typedef struct MockRenderer {
    int32_t  begin_rc;
    int32_t  draw_rc;
    uint32_t draw_calls;
    uint32_t submitted_count;
    double   slot_gpu_us[2];
    int32_t  slot_submitted[2];
    double   last_readback_gpu_us;
    uint32_t retry_on_submit;   /* 1-based submission index to inject rc==1 retry, 0 = none */
    uint32_t retries_remaining; /* number of consecutive rc==1 responses to return */
    uint32_t retry_events;
} MockRenderer;

static int32_t mock_begin_frame(void* ctx, uint64_t frame_index) {
    MockRenderer* r = (MockRenderer*)ctx;
    if (r->begin_rc < 0) return r->begin_rc;
    const uint32_t fi = (uint32_t)(frame_index & 1ULL);
    if (r->slot_submitted[fi]) {
        r->last_readback_gpu_us = r->slot_gpu_us[fi];
    }
    return 0;
}

static double mock_last_gpu_us(void* ctx) {
    const MockRenderer* r = (const MockRenderer*)ctx;
    return r->last_readback_gpu_us;
}

static int32_t mock_draw_frame(void* ctx, const char* capture_ppm_path) {
    (void)capture_ppm_path;
    MockRenderer* r = (MockRenderer*)ctx;
    r->draw_calls++;
    if (r->draw_rc < 0) return r->draw_rc;
    if (r->retry_on_submit > 0u &&
        r->submitted_count + 1u == r->retry_on_submit &&
        r->retries_remaining > 0u) {
        r->retries_remaining--;
        r->retry_events++;
        return 1;
    }
    const uint32_t fi = r->submitted_count & 1u;
    /* Encode unique, verifiable GPU sample value per submitted frame: 1000 + frame_num * 10 us */
    r->slot_gpu_us[fi]    = 1000.0 + (double)r->submitted_count * 10.0;
    r->slot_submitted[fi] = 1;
    r->submitted_count++;
    return 0;
}

static const Win32FrameOps g_mock_frame_ops = {
    mock_begin_frame,
    mock_last_gpu_us,
    NULL,
    mock_draw_frame
};

static void reset_mock_slots(void) {
    memset(&g_slot_a, 0, sizeof(g_slot_a));
    memset(&g_slot_b, 0, sizeof(g_slot_b));
    memset(&g_slot_c, 0, sizeof(g_slot_c));
    g_tick_override_rc = 0;

    g_slot_a.id = 1;
    g_slot_a.has_init = 1; g_slot_a.has_tick = 1; g_slot_a.has_reload = 1; g_slot_a.has_shutdown = 1;
    g_slot_a.init_fn = core_a_init; g_slot_a.tick_fn = core_a_tick;
    g_slot_a.reload_fn = core_a_reload; g_slot_a.shutdown_fn = core_a_shutdown;

    g_slot_b.id = 2;
    g_slot_b.has_init = 1; g_slot_b.has_tick = 1; g_slot_b.has_reload = 1; g_slot_b.has_shutdown = 1;
    g_slot_b.init_fn = core_b_init; g_slot_b.tick_fn = core_b_tick;
    g_slot_b.reload_fn = core_b_reload_reject; g_slot_b.shutdown_fn = core_b_shutdown;

    g_slot_c.id = 3;
    g_slot_c.has_init = 1; g_slot_c.has_tick = 1; g_slot_c.has_reload = 1; g_slot_c.has_shutdown = 1;
    g_slot_c.init_fn = core_c_init; g_slot_c.tick_fn = core_c_tick;
    g_slot_c.reload_fn = core_c_reload_ok; g_slot_c.shutdown_fn = core_c_shutdown;
}

/* =========================================================================
 * Issue #226 Gate Tests
 * ========================================================================= */
static int test_issue_226_startup_and_errors(void) {
    MalphasFrameState frame;
    MalphasHostTable  host;
    MockLoaderEnv     env;
    Win32CoreLib      core;
    MockRenderer      ren;

    /* 1. Missing DLL on startup fails nonzero before first draw. */
    reset_mock_slots();
    memset(&frame, 0, sizeof(frame));
    memset(&host, 0, sizeof(host));
    memset(&env, 0, sizeof(env));
    memset(&ren, 0, sizeof(ren));
    host.frame_state = &frame;
    env.file_exists = 0;
    CHECK(win32_core_load_initial(&core, "missing.dll", &host, &g_mock_core_ops, &env) < 0,
          "missing DLL must fail initial load");
    CHECK(core.handle == NULL && ren.draw_calls == 0u, "missing DLL must not leave handle or draw");

    /* 2. DLL without malphas_init fails nonzero before first draw and unloads candidate. */
    reset_mock_slots();
    g_slot_a.has_init = 0;
    env.file_exists = 1; env.mtime = 10ULL; env.file_size = 4096ULL; env.current_on_disk = &g_slot_a;
    CHECK(win32_core_load_initial(&core, "no_init.dll", &host, &g_mock_core_ops, &env) == -3,
          "DLL without malphas_init must fail with -3");
    CHECK(core.handle == NULL && g_slot_a.loaded == 0 && g_slot_a.unload_count == 1 && ren.draw_calls == 0u,
          "DLL without malphas_init must be unloaded before drawing");

    /* 3. DLL missing tick/reload/shutdown must also be rejected on startup. */
    for (int missing = 0; missing < 3; ++missing) {
        reset_mock_slots();
        if (missing == 0) g_slot_a.has_tick = 0;
        if (missing == 1) g_slot_a.has_reload = 0;
        if (missing == 2) g_slot_a.has_shutdown = 0;
        env.current_on_disk = &g_slot_a;
        CHECK(win32_core_load_initial(&core, "incomplete.dll", &host, &g_mock_core_ops, &env) == -3,
              "DLL missing any required export must fail");
        CHECK(g_slot_a.loaded == 0 && g_slot_a.unload_count == 1, "incomplete DLL unloaded");
    }

    /* 4. DLL whose malphas_init returns nonzero fails startup and unloads cleanly. */
    reset_mock_slots();
    g_slot_a.init_fn = core_a_init_fail;
    env.current_on_disk = &g_slot_a;
    CHECK(win32_core_load_initial(&core, "bad_init.dll", &host, &g_mock_core_ops, &env) == -5,
          "failing malphas_init must return nonzero");
    CHECK(core.handle == NULL && g_slot_a.loaded == 0 && g_slot_a.unload_count == 1,
          "failing malphas_init candidate unloaded");

    /* 5. Valid DLL returning -2 from malphas_tick stops before drawing. */
    reset_mock_slots();
    memset(&frame, 0, sizeof(frame));
    memset(&ren, 0, sizeof(ren));
    env.file_exists = 1; env.mtime = 100ULL; env.file_size = 4096ULL; env.current_on_disk = &g_slot_a;
    CHECK(win32_core_load_initial(&core, "valid.dll", &host, &g_mock_core_ops, &env) == 0,
          "valid DLL startup load");
    g_tick_override_rc = -2;
    Win32FrameLoopState loop;
    win32_frame_loop_init(&loop, 2u);
    const int32_t step_rc = win32_frame_step(
        &loop, &core, "valid.dll", &host, NULL, NULL, 0.016,
        1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren
    );
    CHECK(step_rc == WIN32_STEP_ERR_TICK && loop.last_error_rc == -2,
          "tick returning -2 must report WIN32_STEP_ERR_TICK");
    CHECK(ren.draw_calls == 0u && loop.rendered_frames == 0u,
          "tick error must stop BEFORE first draw");

    /* 6. Fatal draw_frame error (< 0) stops the loop with WIN32_STEP_ERR_DRAW. */
    g_tick_override_rc = 0;
    ren.draw_rc = -7;
    const int32_t draw_err_rc = win32_frame_step(
        &loop, &core, "valid.dll", &host, NULL, NULL, 0.032,
        1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren
    );
    CHECK(draw_err_rc == WIN32_STEP_ERR_DRAW && loop.last_error_rc == -7 && loop.rendered_frames == 0u,
          "draw error must report WIN32_STEP_ERR_DRAW without advancing rendered_frames");

    win32_core_unload(&core, &g_mock_core_ops, &env);
    CHECK(g_slot_a.loaded == 0 && g_slot_a.unload_count == 1, "active core cleanly unloaded at shutdown");
    return 0;
}

static int test_issue_226_reload_validation(void) {
    MalphasFrameState frame;
    MalphasHostTable  host;
    MockLoaderEnv     env;
    Win32CoreLib      core;
    MockRenderer      ren;
    Win32FrameLoopState loop;

    reset_mock_slots();
    memset(&frame, 0, sizeof(frame));
    memset(&host, 0, sizeof(host));
    memset(&env, 0, sizeof(env));
    memset(&ren, 0, sizeof(ren));
    host.frame_state = &frame;

    /* Load working core A. */
    env.file_exists = 1; env.mtime = 100ULL; env.file_size = 8192ULL; env.current_on_disk = &g_slot_a;
    CHECK(win32_core_load_initial(&core, "core.dll", &host, &g_mock_core_ops, &env) == 0,
          "initial core A load");
    CHECK(frame.world_state_ptr == 0xCAFE0001ULL && g_slot_a.loaded == 1, "core A world active");

    win32_frame_loop_init(&loop, 10u);

    /* Offer replacement core B whose malphas_reload returns -1, then tick twice. */
    env.mtime = 200ULL;
    env.current_on_disk = &g_slot_b;
    CHECK(win32_frame_step(&loop, &core, "core.dll", &host, NULL, NULL, 0.016,
                           1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren) == WIN32_STEP_OK,
          "tick 1 after rejected reload keeps running");
    CHECK(win32_frame_step(&loop, &core, "core.dll", &host, NULL, NULL, 0.032,
                           1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren) == WIN32_STEP_OK,
          "tick 2 after rejected reload keeps running");

    CHECK(g_slot_b.reload_calls == 1 && g_slot_b.loaded == 0 && g_slot_b.unload_count == 1,
          "rejected replacement B tried once and unloaded");
    CHECK(g_slot_b.tick_calls == 0, "rejected replacement B must never be ticked");
    CHECK(g_slot_a.loaded == 1 && g_slot_a.unload_count == 0, "original core A remained loaded");
    CHECK(g_slot_a.tick_calls == 2 && g_slot_a.last_world_seen == 0xCAFE0001ULL,
          "original core A ticked twice with world preserved");
    CHECK(frame.world_state_ptr == 0xCAFE0001ULL, "world pointer restored after failed reload");

    /* Subsequent valid replacement core C must take over exactly once. */
    env.mtime = 300ULL;
    env.current_on_disk = &g_slot_c;
    CHECK(win32_frame_step(&loop, &core, "core.dll", &host, NULL, NULL, 0.048,
                           1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren) == WIN32_STEP_OK,
          "tick 3 swaps in valid core C");
    CHECK(win32_frame_step(&loop, &core, "core.dll", &host, NULL, NULL, 0.064,
                           1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren) == WIN32_STEP_OK,
          "tick 4 runs core C without re-reloading");

    CHECK(g_slot_c.reload_calls == 1 && g_slot_c.last_world_seen == 0xCAFE0001ULL,
          "valid replacement C took over exactly once with preserved world");
    CHECK(g_slot_c.loaded == 1 && g_slot_c.tick_calls == 2, "core C active and ticked twice");
    CHECK(g_slot_a.loaded == 0 && g_slot_a.unload_count == 1 && g_slot_a.tick_calls == 2,
          "core A unloaded only after core C validated and took over");

    win32_core_unload(&core, &g_mock_core_ops, &env);
    CHECK(g_slot_c.loaded == 0 && g_slot_c.unload_count == 1, "core C unloaded cleanly");
    return 0;
}

/* =========================================================================
 * Issue #227 Benchmark Budgeting, Incomplete Summary, and Retry Gate Tests
 * ========================================================================= */
static int run_bench_sim(
    uint32_t warmup,
    uint32_t req_samples,
    uint32_t explicit_max_frames,
    uint32_t retry_on_submit,
    uint32_t retries_count,
    uint32_t* out_submissions,
    MalphasBenchStats* out_stats,
    char* out_summary,
    uint32_t out_summary_cap
) {
    MalphasBenchConfig bench;
    malphas_bench_config_init(&bench);
    bench.warmup_frames = warmup;
    bench.bench_frames  = req_samples;
    bench.bench_label   = "win32_sim";

    const uint32_t budget = malphas_bench_frame_budget(&bench, explicit_max_frames);

    MalphasFrameState frame;
    MalphasHostTable  host;
    MockLoaderEnv     env;
    Win32CoreLib      core;
    MockRenderer      ren;
    Win32FrameLoopState loop;

    reset_mock_slots();
    memset(&frame, 0, sizeof(frame));
    memset(&host, 0, sizeof(host));
    memset(&env, 0, sizeof(env));
    memset(&ren, 0, sizeof(ren));
    host.frame_state = &frame;
    env.file_exists = 1; env.mtime = 500ULL; env.file_size = 4096ULL; env.current_on_disk = &g_slot_a;
    if (win32_core_load_initial(&core, "bench_core.dll", &host, &g_mock_core_ops, &env) != 0) return -1;

    ren.retry_on_submit   = retry_on_submit;
    ren.retries_remaining = retries_count;

    malphas_bench_stats_init(out_stats, bench.bench_frames);
    win32_frame_loop_init(&loop, budget);

    double now_sec = 0.0;
    uint32_t guard = 0u;
    while (guard < 1000u) {
        ++guard;
        now_sec += 0.010;
        const int32_t rc = win32_frame_step(
            &loop, &core, "bench_core.dll", &host, &bench, out_stats, now_sec,
            1, 1, NULL, &g_mock_core_ops, &env, &g_mock_frame_ops, &ren
        );
        if (rc < 0) {
            win32_core_unload(&core, &g_mock_core_ops, &env);
            return -2;
        }
        if (rc == WIN32_STEP_STOP) break;
    }

    *out_submissions = ren.submitted_count;
    (void)malphas_bench_stats_format(out_stats, &bench, 1280u, 720u, out_summary, out_summary_cap);
    win32_core_unload(&core, &g_mock_core_ops, &env);
    return (loop.rendered_frames == ren.submitted_count) ? 0 : -3;
}

static int test_issue_227_bench_budget_and_retries(void) {
    /* 1. Uncapped: warmup=20 with bench_frames=1, 2, 120 -> 23, 24, 142 submissions and 1, 2, 120 samples. */
    const uint32_t reqs[3] = { 1u, 2u, 120u };
    const uint32_t exp_subs[3] = { 23u, 24u, 142u };
    for (uint32_t i = 0u; i < 3u; ++i) {
        MalphasBenchStats st;
        uint32_t subs = 0u;
        char summary[512];
        CHECK(run_bench_sim(20u, reqs[i], 0u, 0u, 0u, &subs, &st, summary, (uint32_t)sizeof(summary)) == 0,
              "uncapped bench sim succeeded");
        CHECK(subs == exp_subs[i], "exact submission count for 2-frame readback lag");
        CHECK(st.count == reqs[i], "exact measured sample count");
        char needle[64];
        snprintf(needle, sizeof(needle), "frames=%u ", reqs[i]);
        CHECK(strstr(summary, needle) != NULL, "summary reports exact measured sample count");
        CHECK(strstr(summary, "status=incomplete") == NULL, "complete summary must not be marked incomplete");
        for (uint32_t k = 0u; k < st.count; ++k) {
            const double expected_gpu = 1000.0 + (double)(20u + k) * 10.0;
            CHECK(fabs(st.gpu_us[k] - expected_gpu) < 1e-6, "distinct sequential GPU samples after warmup");
        }
        malphas_bench_stats_destroy(&st);
    }

    /* 2a. Explicit --max-frames 140 cap preserved -> 140 submissions, 118/120 reported as incomplete. */
    {
        MalphasBenchStats st;
        uint32_t subs = 0u;
        char summary[512];
        CHECK(run_bench_sim(20u, 120u, 140u, 0u, 0u, &subs, &st, summary, (uint32_t)sizeof(summary)) == 0,
              "capped bench sim succeeded");
        CHECK(subs == 140u && st.count == 118u, "explicit max-frames 140 preserves cap and collects 118 samples");
        CHECK(strstr(summary, "frames=118 ") != NULL &&
              strstr(summary, "requested=120 ") != NULL &&
              strstr(summary, "status=incomplete") != NULL,
              "capped run reports 118/120 samples as incomplete");
        malphas_bench_stats_destroy(&st);
    }

    /* 2b. Zero-sample cap (--max-frames 10 < warmup 20) still reports 0/120 incomplete. */
    {
        MalphasBenchStats st;
        uint32_t subs = 0u;
        char summary[512];
        CHECK(run_bench_sim(20u, 120u, 10u, 0u, 0u, &subs, &st, summary, (uint32_t)sizeof(summary)) == 0,
              "zero-sample capped sim succeeded");
        CHECK(subs == 10u && st.count == 0u, "zero measured samples collected under warmup cap");
        CHECK(strstr(summary, "frames=0 requested=120 status=incomplete") != NULL,
              "zero-sample run reports 0/120 incomplete");
        malphas_bench_stats_destroy(&st);
    }

    /* 2c. Uncapped + injected immediate draw retry (1x rc==1 -> retry succeeds) -> 120 distinct samples. */
    {
        MalphasBenchStats st;
        uint32_t subs = 0u;
        char summary[512];
        CHECK(run_bench_sim(20u, 120u, 0u, 30u, 1u, &subs, &st, summary, (uint32_t)sizeof(summary)) == 0,
              "immediate draw retry sim succeeded");
        CHECK(subs == 142u && st.count == 120u, "immediate retry collects 120 samples across 142 submissions");
        CHECK(strstr(summary, "frames=120 ") != NULL && strstr(summary, "status=incomplete") == NULL,
              "immediate retry summary complete");
        for (uint32_t k = 0u; k < st.count; ++k) {
            const double expected_gpu = 1000.0 + (double)(20u + k) * 10.0;
            CHECK(fabs(st.gpu_us[k] - expected_gpu) < 1e-6, "immediate retry produces 120 distinct samples");
        }
        malphas_bench_stats_destroy(&st);
    }

    /* 2d. Uncapped + cross-iteration draw retry (2x rc==1 -> WIN32_STEP_RETRY -> next iter succeeds) -> 120 distinct samples. */
    {
        MalphasBenchStats st;
        uint32_t subs = 0u;
        char summary[512];
        CHECK(run_bench_sim(20u, 120u, 0u, 30u, 2u, &subs, &st, summary, (uint32_t)sizeof(summary)) == 0,
              "cross-iteration draw retry sim succeeded");
        CHECK(subs == 142u && st.count == 120u, "cross-iter retry collects 120 samples across 142 submissions");
        CHECK(strstr(summary, "frames=120 ") != NULL && strstr(summary, "status=incomplete") == NULL,
              "cross-iter retry summary complete");
        for (uint32_t k = 0u; k < st.count; ++k) {
            const double expected_gpu = 1000.0 + (double)(20u + k) * 10.0;
            CHECK(fabs(st.gpu_us[k] - expected_gpu) < 1e-6, "cross-iter retry produces 120 distinct samples without dupes");
        }
        /* Frame 29 (sample index 9) experienced the cross-iteration retry so its wall time is 20ms instead of 10ms. */
        CHECK(fabs(st.wall_us[9] - 20000.0) < 1.0 && fabs(st.wall_us[8] - 10000.0) < 1.0,
              "retry wall time attributed to the retried frame without corrupting neighbors");
        malphas_bench_stats_destroy(&st);
    }

    return 0;
}

static int32_t g_proj_reload_ok_calls = 0;
static int32_t g_proj_tick_v1(uint64_t a, uint64_t b, uint32_t c, uint64_t d) { (void)a; (void)b; (void)c; (void)d; return 11; }
static int32_t g_proj_tick_v2(uint64_t a, uint64_t b, uint32_t c, uint64_t d) { (void)a; (void)b; (void)c; (void)d; return 22; }
static int32_t g_proj_reload_ok(MalphasHostTable* h, uint64_t prev) { (void)h; (void)prev; g_proj_reload_ok_calls++; return 0; }
static int32_t g_proj_reload_fail(MalphasHostTable* h, uint64_t prev) { (void)h; (void)prev; return -1; }

typedef struct MockProjEnv {
    uint64_t mtime;
    uint64_t size;
    int32_t  version;
    int32_t  unloads;
    char     src[64]; /* Last path handed to stage_and_load. */
} MockProjEnv;

static int32_t mock_proj_stat(void* ctx, const char* path, uint64_t* mt, uint64_t* sz) {
    (void)path;
    MockProjEnv* e = (MockProjEnv*)ctx;
    if (e->version == 0) return -1;
    *mt = e->mtime; *sz = e->size;
    return 0;
}
static int32_t mock_proj_load(void* ctx, const char* src, uint32_t gen, void** out_h, char* staged, uint32_t cap) {
    (void)gen;
    MockProjEnv* e = (MockProjEnv*)ctx;
    (void)snprintf(e->src, sizeof(e->src), "%s", src);
    *out_h = (void*)(uintptr_t)(0x1000u + (uint32_t)e->version);
    snprintf(staged, cap, "staged_proj_%d.dll", e->version);
    return 0;
}
static void* mock_proj_sym(void* ctx, void* h, const char* name) {
    (void)ctx;
    const uintptr_t tag = (uintptr_t)h - 0x1000u;
    void* p = NULL;
    if (strcmp(name, "malphas_reload") == 0) {
        MalphasReloadFn fn = (tag == 3u) ? g_proj_reload_fail : g_proj_reload_ok;
        memcpy(&p, &fn, sizeof(p));
    } else if (strcmp(name, "malphas_system_tick") == 0) {
        Win32ProjectTickFn fn = (tag == 2u) ? g_proj_tick_v2 : g_proj_tick_v1;
        memcpy(&p, &fn, sizeof(p));
    }
    return p;
}
static void mock_proj_unload(void* ctx, void* h, const char* staged) {
    (void)h; (void)staged;
    ((MockProjEnv*)ctx)->unloads++;
}

static int test_win32_project_io_reload(void) {
    MalphasFrameState fs; memset(&fs, 0, sizeof(fs)); fs.world_state_ptr = 0xABCDULL;
    MalphasHostTable host; memset(&host, 0, sizeof(host)); host.frame_state = &fs;
    Win32ProjectIo io; memset(&io, 0, sizeof(io)); io.root = "/tmp/demo_proj";
    Win32ProjectSystems sys; memset(&sys, 0, sizeof(sys));
    MockProjEnv env = { 100ULL, 4096ULL, 1, 0, "" };
    const Win32ProjectOps ops = { mock_proj_stat, mock_proj_load, mock_proj_sym, mock_proj_unload };
    g_proj_reload_ok_calls = 0;

    CHECK(win32_project_try_reload_library(&io, &sys, "systems.dll", &host, &ops, &env) == 1, "initial systems load");
    CHECK(io.status == 0 && io.generation == 1u && io.tick && io.tick(0, 0, 0, 0) == 11, "v1 tick active");
    CHECK(win32_project_try_reload_library(&io, &sys, "systems.dll", &host, &ops, &env) == 0, "unchanged stat skipped");

    env.mtime = 200ULL; env.version = 3; /* failing reload must preserve v1 */
    CHECK(win32_project_try_reload_library(&io, &sys, "systems.dll", &host, &ops, &env) == -4, "bad reload rejected");
    CHECK(io.tick && io.tick(0, 0, 0, 0) == 11 && env.unloads == 1, "v1 preserved after failed reload");

    env.mtime = 300ULL; env.version = 2; /* valid v2 replaces v1 cleanly */
    CHECK(win32_project_try_reload_library(&io, &sys, "systems.dll", &host, &ops, &env) == 1, "v2 hot-reload swapped");
    CHECK(io.status == 0 && io.generation == 2u && io.tick && io.tick(0, 0, 0, 0) == 22, "v2 tick active");
    CHECK(env.unloads == 1 && g_proj_reload_ok_calls == 2, "v1 stays open");
    win32_project_unload(&io, &sys, &ops, &env);
    CHECK(io.tick == NULL && env.unloads == 3, "clean project shutdown");
    return 0;
}

/* Writes <stage>/ready and refreshes. */
static int32_t refresh_stage_with(
    const char* ready, Win32ProjectIo* io, Win32ProjectSystems* sys,
    MalphasHostTable* host, const Win32ProjectOps* ops, MockProjEnv* env
) {
    FILE* f = fopen("./ready", "wb");
    if (!f) return -100;
    const int wrote = fputs(ready, f) >= 0;
    if (fclose(f) != 0 || !wrote) return -100;
    const int32_t rc = win32_project_refresh_stage(io, sys, ".", host, ops, env);
    (void)remove("./ready");
    return rc;
}

static int test_win32_project_refresh_stage(void) {
    /* One stage directory over time. version 3 rejects malphas_reload; version 0 is a DLL missing from disk. */
    static const struct {
        const char* name;
        const char* ready;
        int32_t     version, rc, status, tick;
        uint32_t    generation;
        int32_t     unloads;
        const char* message;
        const char* path;
    } cases[] = {
        { "empty ready",       "",                     1,  0,  1,  0, 0u, 0, "",           "" },
        { "garbage ready",     "pending\n",            1,  0,  1,  0, 0u, 0, "",           "" },
        { "truncated ready",   "4",                    1,  0,  1,  0, 0u, 0, "",           "" },
        { "first generation",  "4 0 built\r\n",        1,  1,  0, 11, 4u, 0, "built",      "./systems-4.dll" },
        { "same generation",   "4 0 again\n",          2,  0,  0, 11, 4u, 0, "built",      "" },
        { "older generation",  "3 0 stale\n",          2,  0,  0, 11, 4u, 0, "built",      "" },
        { "missing DLL",       "5 0 gone\n",           0, -1, -2, 11, 5u, 0, "gone",       "" },
        { "rejected reload",   "6 0 bad\n",            3, -4, -2, 11, 6u, 1, "bad",        "./systems-6.dll" },
        { "failed build",      "7 -1 syntax error\n",  2, -1, -1, 11, 7u, 1, "syntax error", "" },
        { "failure not retried", "7 -1 syntax error\n", 2, 0, -1, 11, 7u, 1, "syntax error", "" },
        { "recovered",         "9 0\n",                2,  1,  0, 22, 9u, 1, "",           "./systems-9.dll" },
    };
    MalphasFrameState fs; memset(&fs, 0, sizeof(fs));
    MalphasHostTable host; memset(&host, 0, sizeof(host)); host.frame_state = &fs;
    Win32ProjectIo io; memset(&io, 0, sizeof(io));
    Win32ProjectSystems sys; memset(&sys, 0, sizeof(sys));
    MockProjEnv env; memset(&env, 0, sizeof(env)); env.mtime = 100ULL; env.size = 4096ULL;
    const Win32ProjectOps ops = { mock_proj_stat, mock_proj_load, mock_proj_sym, mock_proj_unload };

    (void)remove("./ready");
    CHECK(win32_project_refresh_stage(&io, &sys, ".", &host, &ops, &env) == 0 && io.generation == 0u && io.status == 1, "missing ready");
    for (size_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        env.version = cases[i].version;
        env.src[0] = '\0';
        const int32_t rc = refresh_stage_with(cases[i].ready, &io, &sys, &host, &ops, &env);
        CHECK(rc == cases[i].rc && io.status == cases[i].status && io.generation == cases[i].generation, cases[i].name);
        CHECK((io.tick ? io.tick(0, 0, 0, 0) : 0) == cases[i].tick && env.unloads == cases[i].unloads, cases[i].name);
        CHECK(strcmp(io.message, cases[i].message) == 0 && strcmp(env.src, cases[i].path) == 0, cases[i].name);
    }
    win32_project_unload(&io, &sys, &ops, &env);
    CHECK(env.unloads == 3, "stage shutdown unloads every generation");
    return 0;
}

/* =========================================================================
 * Asset Reload Dispatch: scripted watcher and renderer behind the real reloader
 * ========================================================================= */
static MalphasWatchEvent g_watch_event;
static struct { void* renderer; const MalphasVkCaps* caps; char path[64]; int32_t shaders, paks, rc; } g_vk_spy;

MalphasAssetWatcher* malphas_watcher_create(void) { return (MalphasAssetWatcher*)(void*)&g_watch_event; }
void malphas_watcher_destroy(MalphasAssetWatcher* w) { (void)w; }
void malphas_watcher_set_debounce_ms(MalphasAssetWatcher* w, uint32_t debounce_ms) { (void)w; (void)debounce_ms; }
int32_t malphas_watcher_add_dir_kind(MalphasAssetWatcher* w, const char* dir_path, uint32_t default_kind) {
    (void)w; (void)dir_path; (void)default_kind;
    return 0;
}
int32_t malphas_watcher_join_path(
    const MalphasAssetWatcher* w, const MalphasWatchEvent* ev, char* out_path, uint32_t out_cap
) {
    (void)w;
    return (int32_t)snprintf(out_path, out_cap, "./%s", ev->name);
}
uint32_t malphas_watcher_poll_at(MalphasAssetWatcher* w, uint64_t now_ms, MalphasWatchEvent* out_events, uint32_t cap) {
    (void)w; (void)now_ms; (void)cap;
    out_events[0] = g_watch_event;
    return 1u;
}

int32_t malphas_vk_renderer_reload_shaders(void* renderer, const MalphasVkCaps* caps, const char* shader_dir) {
    g_vk_spy.renderer = renderer; g_vk_spy.caps = caps; g_vk_spy.shaders++;
    (void)snprintf(g_vk_spy.path, sizeof(g_vk_spy.path), "%s", shader_dir);
    return g_vk_spy.rc;
}
int32_t malphas_vk_renderer_load_pak(void* renderer, const char* pak_path) {
    g_vk_spy.renderer = renderer; g_vk_spy.paks++;
    (void)snprintf(g_vk_spy.path, sizeof(g_vk_spy.path), "%s", pak_path);
    return g_vk_spy.rc;
}

static uint32_t dispatch_asset(MalphasAssetReloader* r, uint32_t kind, const char* name, const void* data, size_t size) {
    FILE* f = fopen(name, "wb");
    if (!f) return ~0u;
    const size_t wrote = fwrite(data, 1u, size, f);
    if (fclose(f) != 0 || wrote != size) return ~0u;
    memset(&g_watch_event, 0, sizeof(g_watch_event));
    g_watch_event.mask = MALPHAS_WATCH_MODIFIED;
    g_watch_event.kind = kind;
    (void)snprintf(g_watch_event.name, sizeof(g_watch_event.name), "%s", name);
    const uint32_t actions = malphas_reloader_poll_at(r, 0ULL);
    (void)remove(name);
    return actions;
}

static int test_win32_asset_reload_dispatch(void) {
    const char* spv = "win32_gate.spv";
    const char* mpak = "win32_gate.mpak";
    const uint32_t spirv[5] = { MALPHAS_RELOADER_SPV_MAGIC, 0x00010600u, 0u, 1u, 0u };
    uint32_t pak[16]; memset(pak, 0, sizeof(pak)); /* An empty archive: header only. */
    const uint64_t magic = MALPHAS_RELOADER_MPAK_MAGIC;
    memcpy(pak, &magic, sizeof(magic));
    pak[2] = 1u; pak[6] = 64u; pak[10] = 64u;

    int renderer = 0;
    MalphasVkCaps caps; memset(&caps, 0, sizeof(caps));
    Win32AssetReloadCtx ctx = { &renderer, &caps };
    const MalphasAssetReloadCallbacks cbs = win32_asset_reload_callbacks(&ctx);
    MalphasAssetReloaderConfig cfg; memset(&cfg, 0, sizeof(cfg));
    cfg.shader_dir = "shaders"; cfg.pak_path = mpak;
    MalphasAssetReloader r;
    memset(&g_vk_spy, 0, sizeof(g_vk_spy));
    CHECK(malphas_reloader_init(&r, &cfg, &cbs) == 0, "reloader init");

    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_SHADER, spv, spirv, 8u) == MALPHAS_RELOAD_NONE &&
          g_vk_spy.shaders == 0, "partial SPIR-V never reaches the renderer");
    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_SHADER, spv, spirv, sizeof(spirv)) == MALPHAS_RELOAD_SHADERS &&
          g_vk_spy.shaders == 1 && g_vk_spy.renderer == &renderer && g_vk_spy.caps == &caps &&
          strcmp(g_vk_spy.path, "shaders") == 0, "SPIR-V change rebuilds pipelines from the shader directory");
    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_ASSET, mpak, pak, 32u) == MALPHAS_RELOAD_NONE &&
          g_vk_spy.paks == 0, "partial pak never reaches the renderer");
    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_ASSET, mpak, pak, sizeof(pak)) == MALPHAS_RELOAD_PAK &&
          g_vk_spy.paks == 1 && g_vk_spy.renderer == &renderer &&
          strcmp(g_vk_spy.path, "./win32_gate.mpak") == 0, "pak change reloads the mesh pool");
    g_vk_spy.rc = -2;
    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_SHADER, spv, spirv, sizeof(spirv)) == MALPHAS_RELOAD_NONE &&
          r.stats.shader_reloads_failed == 1u, "renderer shader failure is reported");
    CHECK(dispatch_asset(&r, MALPHAS_WATCH_KIND_ASSET, mpak, pak, sizeof(pak)) == MALPHAS_RELOAD_NONE &&
          r.stats.pak_reloads_failed == 1u, "renderer pak failure is reported");
    malphas_reloader_destroy(&r);
    return 0;
}

/* =========================================================================
 * Raw Mouse Motion
 * ========================================================================= */
static int test_raw_mouse_motion(void) {
    Win32RawMouse mouse = { { 0.0f, 0.0f }, 0 };
    /* Reports of a mouse, then of a remote desktop 1920x1080 in size, then of a new capture there. */
    static const struct { int32_t is_position, x, y, captures; float dx, dy; } reports[] = {
        { 0, -7, 3, 0, -7.0f, 3.0f },
        { 1, 65535, 0, 1, 0.0f, 0.0f },
        { 1, 0, 65535, 0, -1920.0f, 1080.0f },
        { 1, 13107, 65535, 0, 384.0f, 0.0f },
        { 1, 65535, 65535, 1, 0.0f, 0.0f },
    };
    for (size_t i = 0u; i < sizeof(reports) / sizeof(reports[0]); ++i) {
        float d[2];
        if (reports[i].captures) mouse.has_position = 0;
        win32_raw_motion(&mouse, reports[i].is_position, reports[i].x, reports[i].y, 1920, 1080, d);
        CHECK(fabsf(d[0] - reports[i].dx) < 0.01f && fabsf(d[1] - reports[i].dy) < 0.01f, "raw mouse motion in pixels");
    }
    return 0;
}

/* =========================================================================
 * Text Input
 * ========================================================================= */
static int test_text_input(void) {
    enum { CTRL = MALPHAS_MOD_CTRL, ALT = MALPHAS_MOD_ALT };
    static const struct { uint32_t first, last, mods; int32_t typed; } ranges[] = {
        { 0x00u,   0x1Fu,   0u,         0 },
        { 0x20u,   0x7Eu,   0u,         1 },
        { 0x7Fu,   0x9Fu,   0u,         0 }, /* Delete and the C1 controls */
        { 0xA0u,   0xFFu,   0u,         1 },
        { 0x100u,  0xFFFFu, 0u,         0 }, /* The euro sign, and both halves of a surrogate pair */
        { 0xE1u,   0xE1u,   CTRL,       0 },
        { 0xE1u,   0xE1u,   ALT,        0 },
        { 0xE1u,   0xE1u,   CTRL | ALT, 1 }, /* AltGr */
    };
    for (size_t i = 0u; i < sizeof(ranges) / sizeof(ranges[0]); ++i) {
        for (uint32_t unit = ranges[i].first; unit <= ranges[i].last; ++unit) {
            CHECK(win32_text_char(unit, ranges[i].mods) == (ranges[i].typed ? unit : 0u), "WM_CHAR types ASCII and Latin-1");
        }
    }
    static const uint16_t spanish[] = { 0xE1u, 0xE9u, 0xEDu, 0xF3u, 0xFAu, 0xF1u, 0xBFu, 0xA1u };
    for (size_t i = 0u; i < sizeof(spanish) / sizeof(spanish[0]); ++i) {
        CHECK(win32_text_char(spanish[i], 0u) == spanish[i], "Spanish letters and marks");
    }
    return 0;
}

/* =========================================================================
 * Host Arguments
 * ========================================================================= */
static int test_host_arguments(void) {
    static const struct { const char* core; const char* title; } cores[] = {
        { "build/host-editor/libmalphas_core.so",          "Malphas Workbench" },
        { "./build/host-player/libmalphas_core.so",        "Malphas Player" },
        { "/home/player/malphas/lib/libmalphas_editor.so", "Malphas Workbench" },
        { "/games/my game/lib/libmalphas_player.so",       "Malphas Player" },
        { "C:\\malphas-player-win64\\malphas_core.dll",    "Malphas Player" },
    };
    for (size_t i = 0u; i < sizeof(cores) / sizeof(cores[0]); ++i) {
        CHECK(pal_unclaimed_arg(cores[i].core) == -1, cores[i].core);
        CHECK(strcmp(pal_window_title(cores[i].core), cores[i].title) == 0, cores[i].core);
    }
    CHECK(pal_unclaimed_arg("--no-such-option") == 2, "an unknown option is not a core path");
    return 0;
}

/* =========================================================================
 * Resource Lookup (#328)
 * ========================================================================= */
static int test_resource_candidates(void) {
    static const struct { const char* path; uint32_t place; const char* want; } cases[] = {
        { "assets/showcase.mpak",            0u, "/game/own.mpak" },
        { "assets/showcase.mpak",            1u, "/opt/malphas/assets/showcase.mpak" },
        { "assets/acoustics/bank.bin",       0u, NULL },
        { "assets/acoustics/bank.bin",       1u, "/opt/malphas/assets/acoustics/bank.bin" },
        { "assets/ui_atlas.mui",             1u, "/opt/malphas/assets/ui_atlas.mui" },
        { "deps/stolas/assets/ui_atlas.mui", 1u, "/opt/malphas/deps/stolas/assets/ui_atlas.mui" },
        { "scenes/level.mscene",             1u, NULL },
        { "/abs/ui_atlas.mui",               1u, NULL },
        { "C:\\abs\\ui_atlas.mui",           1u, NULL },
    };
    const MalphasResourceRoots roots = { "/game/own.mpak", "/opt/malphas" };
    const MalphasResourceRoots none = { NULL, "" };
    char out[MALPHAS_RESOURCE_PATH_CAP];
    for (size_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        const int32_t found = malphas_resource_candidate(&roots, cases[i].path, cases[i].place, out);
        CHECK(found == (cases[i].want != NULL), cases[i].path);
        CHECK(!found || strcmp(out, cases[i].want) == 0, cases[i].path);
        CHECK(!malphas_resource_candidate(&none, cases[i].path, cases[i].place, out), cases[i].path);
    }
    return 0;
}

#if defined(_WIN32)
/* The file callback of the host finds a bank under the resource folder when the current one has none. */
static int test_win32_reads_from_the_resource_folder(void) {
    char tmp[MAX_PATH], dir[MAX_PATH + 32], assets[MAX_PATH + 64], file[MAX_PATH + 96];
    uint8_t buf[8];
    uint64_t size = 0u;
    CHECK(GetTempPathA((DWORD)sizeof(tmp), tmp) > 0u, "temp path");
    (void)snprintf(dir, sizeof(dir), "%smalphas_res_%lu", tmp, (unsigned long)GetCurrentProcessId());
    (void)snprintf(assets, sizeof(assets), "%s\\assets", dir);
    (void)snprintf(file, sizeof(file), "%s\\bank.bin", assets);
    CHECK(CreateDirectoryA(dir, NULL) && CreateDirectoryA(assets, NULL), "resource folder");
    FILE* f = fopen(file, "wb");
    CHECK(f && fwrite("bank", 1u, 4u, f) == 4u && fclose(f) == 0, "bank file");
    const int32_t alone = host_read_file("assets/bank.bin", buf, sizeof(buf), &size);
    g_resources.dir = dir;
    const int32_t found = host_read_file("assets/bank.bin", buf, sizeof(buf), &size);
    g_resources.dir = NULL;
    DeleteFileA(file);
    RemoveDirectoryA(assets);
    RemoveDirectoryA(dir);
    CHECK(alone == -1, "no bank in the current folder");
    CHECK(found == 0 && size == 4u && memcmp(buf, "bank", 4u) == 0, "bank from the resource folder");
    return 0;
}

/* Mirrors the POSIX leak check of tests/test_pal_sandbox.c. */
static int test_win32_page_leaks(void) {
    void* kept = host_alloc_pages(8192u, 64u);
    host_free_pages(host_alloc_pages(4096u, 64u), 4096u);
    CHECK(kept && g_total_page_allocs == 2 && g_total_page_frees == 1, "pages are counted");
    CHECK(g_live_page_allocs == 1 && g_live_page_bytes == 8192, "the unfreed page is live");
    CHECK(host_check_page_leaks("1") == 6 && host_check_page_leaks(NULL) == 0, "a leak fails only a strict host");
    host_free_pages(kept, 8192u);
    CHECK(host_check_page_leaks("1") == 0, "balanced pages report no leak");
    return 0;
}
#endif

int main(void) {
    if (test_issue_226_startup_and_errors() != 0) return 1;
    if (test_issue_226_reload_validation() != 0) return 1;
    if (test_issue_227_bench_budget_and_retries() != 0) return 1;
    if (test_win32_project_io_reload() != 0) return 1;
    if (test_win32_project_refresh_stage() != 0) return 1;
    if (test_win32_asset_reload_dispatch() != 0) return 1;
    if (test_raw_mouse_motion() != 0) return 1;
    if (test_text_input() != 0) return 1;
    if (test_host_arguments() != 0) return 1;
    if (test_resource_candidates() != 0) return 1;
#if defined(_WIN32)
    if (test_win32_reads_from_the_resource_folder() != 0) return 1;
    if (test_win32_page_leaks() != 0) return 1;
#endif
    puts("PASS WIN32 PAL GATES | #226 validate-before-replace/errors, #227 2-frame-lag bench/retry, ProjectIo reload/stage, asset reload dispatch, raw mouse motion, text input, host arguments & #328 resource lookup OK");
    return 0;
}
