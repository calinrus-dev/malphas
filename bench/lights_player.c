/* Test-only Linux adapter. Compile against exactly the PAL sources used by pal_posix. */
#define _POSIX_C_SOURCE 200809L
#include "vk_internal.h"
#include <time.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(void *) == 8 && FRAMES_IN_FLIGHT == 2, "Requires 64-bit double-buffered PAL");
_Static_assert(sizeof(CameraDataGPU) == 96 && sizeof(GpuLightEnvHeader32) == 32 &&
               offsetof(GpuLightEnvHeader32, light_count) == 0, "Camera/light header changed");
_Static_assert(sizeof(GpuLight64) == 64 && offsetof(GpuLight64, pos_range) == 0 &&
               offsetof(GpuLight64, color_intensity) == 16 && offsetof(GpuLight64, dir_inner) == 32 &&
               offsetof(GpuLight64, outer_kind_flags) == 48, "Light layout changed");
_Static_assert(MAX_GPU_LIGHTS == 1024 && CAMERA_LIGHT_BUFFER_BYTES == 65664, "Unexpected light capacity");

static void *core;
static MalphasInitFn init_player;
static MalphasTickFn tick_player;
static MalphasReloadFn reload_player;
static MalphasShutdownFn shutdown_player;
static uint32_t count, ticks, errors;
static GpuLight64 points[MAX_GPU_LIGHTS];
static GpuLightEnvHeader32 original;
typedef struct { float resolve_us, gpu_us, process_cpu_us, thread_cpu_us, wall_us; } Sample;
static Sample samples[65536];

static int fail(const char *msg) {
    if (!errors++) fprintf(stderr, "LIGHT_ERROR %s\n", msg);
    return -1;
}

static int prepare_points(const char *raw, int tail_only, int spread) {
    if (!raw || !*raw || strspn(raw, "0123456789") != strlen(raw) ||
        strtoul(raw, NULL, 10) > MAX_GPU_LIGHTS) return fail("expected 0..1024 lights");
    count = (uint32_t)strtoul(raw, NULL, 10);
    /* Preserve the original 256 positions. Interleave three more grids at half-cell offsets. */
    const uint32_t point = 1u, enabled = 1u;
    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t cell = (i * 107u + 168u) & 255u;
        const uint32_t grid = i / 256u;
        GpuLight64 *p = &points[i];
        p->pos_range[0] = ((float)(cell % 16u) - 7.5f + 0.5f * (grid & 1u)) * 0.40f;
        p->pos_range[1] = 2.85f;
        p->pos_range[2] = ((float)(cell / 16u) - 7.5f + 0.5f * (grid >> 1u)) * 0.32f;
        /* Widen spacing about the first light, keeping its position and every range fixed. */
        if (spread && i) {
            p->pos_range[0] = 0.20f + (p->pos_range[0] - 0.20f) * 4.0f;
            p->pos_range[2] = 0.80f + (p->pos_range[2] - 0.80f) * 4.0f;
        }
        p->pos_range[3] = 5.0f;
        p->color_intensity[0] = 1.0f;
        p->color_intensity[1] = 0.52f;
        p->color_intensity[2] = 0.25f;
        p->color_intensity[3] = 2.0f;
        memcpy(&p->outer_kind_flags[1], &point, sizeof(point));
        memcpy(&p->outer_kind_flags[2], &enabled, sizeof(enabled)); /* no CAST_SHADOWS */
    }
    if (tail_only) {
        if (!count) return fail("tail check requires a light");
        points[count-1] = points[0];
        memset(points, 0, (count-1) * sizeof(*points));
    }
    return 0;
}

static int prepare(void) {
    if (core) return 0;
    const int tail_only = getenv("LIGHT_TAIL_ONLY") != NULL;
    const int spread = getenv("LIGHT_SPREAD") != NULL;
    if (prepare_points(getenv("LIGHT_COUNT"), tail_only, spread)) return -1;
    printf("LIGHT_SPACING factor=%d\n", spread ? 4 : 1);
    if (tail_only) printf("LIGHT_TAIL slot=%u\n", count-1);
    const char *path = getenv("LIGHT_PLAYER");
    if (!path || !(core = dlopen(path, RTLD_NOW | RTLD_LOCAL))) return fail("unable to open real Player");
#define LOAD(fn, symbol) do { void *p = dlsym(core, symbol); if (!p) return fail(symbol); memcpy(&(fn), &p, sizeof(fn)); } while (0)
    LOAD(init_player, "malphas_init");
    LOAD(tick_player, "malphas_tick");
    LOAD(reload_player, "malphas_reload");
    LOAD(shutdown_player, "malphas_shutdown");
#undef LOAD
    return 0;
}

MALPHAS_EXPORT int32_t malphas_init(MalphasHostTable *host) {
    return prepare() ? -1 : init_player(host);
}

MALPHAS_EXPORT int32_t malphas_reload(MalphasHostTable *host, uint64_t world) {
    return prepare() ? -1 : reload_player(host, world);
}

MALPHAS_EXPORT int32_t malphas_tick(MalphasHostTable *host) {
    /* Tick N to tick N+1 includes Player, PAL, driver workers and the adapter. */
    static struct timespec prev[3];
    struct timespec now[3];
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &now[0]) ||
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now[1]) ||
        clock_gettime(CLOCK_MONOTONIC, &now[2])) return fail("timing clock unavailable");
    if (ticks > 0 && ticks <= sizeof(samples) / sizeof(samples[0])) {
        float us[3];
        for (int i = 0; i < 3; ++i)
            us[i] = (float)((now[i].tv_sec - prev[i].tv_sec) * 1e6 +
                            (now[i].tv_nsec - prev[i].tv_nsec) * 1e-3);
        Sample *sample = &samples[ticks - 1];
        sample->process_cpu_us = us[0];
        sample->thread_cpu_us = us[1];
        sample->wall_us = us[2];
    }
    memcpy(prev, now, sizeof(prev));
    const int32_t rc = tick_player(host);
    if (rc) { fail("Player tick failed"); return rc; }
    MalphasFrameState *f = host->frame_state;
    const MalphasHostIoTable *io = (const void *)(uintptr_t)f->io_table_ptr;
    const MalphasHostRenderTable *table = io ? (const void *)(uintptr_t)io->render_table_ptr : NULL;
    const MalphasVkRenderer *r = table ? table->ctx : NULL;
    if (!r || &r->render_table != table || f->frame_index != ticks ||
        (uintptr_t)&r->gpu_telemetry != f->gpu_telemetry_ptr) return fail("renderer/ABI mismatch");
    const BdaBuffer *buf = &r->buf_camera[ticks % FRAMES_IN_FLIGHT];
    if (!buf->mapped || (uintptr_t)buf->mapped != f->camera_gpu_ptr ||
        buf->size != CAMERA_LIGHT_BUFFER_BYTES) return fail("invalid mapped camera slice");
    unsigned char *header = (unsigned char *)buf->mapped + sizeof(CameraDataGPU);
    if (!ticks) memcpy(&original, header, sizeof(original));
    if (original.light_count != 1 || original.sun_intensity != 1.0f ||
        original.ambient_intensity != 1.0f || memcmp(&original, header, sizeof(original)))
        return fail("Player lighting or environment changed");
    if (ticks >= FRAMES_IN_FLIGHT) {
        /* begin_frame completed slot N-2. The public resolve_ui_us folds in other passes. */
        const uint32_t n = ticks - FRAMES_IN_FLIGHT;
        const MalphasRgTimings *t = &r->rg_timings;
        if (n >= sizeof(samples) / sizeof(samples[0]) || !r->gpu_telemetry.telemetry_valid ||
            t->pass_count != r->rg_pass_count_submitted[ticks % FRAMES_IN_FLIGHT] ||
            t->pass_count > r->rg_plan.pass_count || t->pass_count > MALPHAS_RG_MAX_PASSES)
            return fail("missing render graph timings");
        for (uint32_t j = 0; j < t->pass_count; ++j) {
            const char *name = r->rg_plan.passes[j].name;
            if (name && !strcmp(name, "ResolveOpaque")) samples[n].resolve_us = t->pass_us[j];
        }
        samples[n].gpu_us = t->total_gpu_us;
        if (!(samples[n].resolve_us > 0 && samples[n].gpu_us >= samples[n].resolve_us))
            return fail("invalid ResolveOpaque timestamp");
    }
    /* The only writes into PAL-owned memory. The rest of the environment stays untouched. */
    memcpy(header + sizeof(original), points, count * sizeof(*points));
    memcpy(header, &count, sizeof(count));
#ifdef MALPHAS_SHADOW_PROBE
    /* Fixed light through the panel center. The timing benchmark never builds this branch. */
    const char *probe = getenv("LIGHT_PROBE");
    unsigned kind, flags, shadows;
    if (!probe || sscanf(probe, "%u %u %u", &kind, &flags, &shadows) != 3) return fail("expected light probe");
    GpuLightEnvHeader32 *env = (GpuLightEnvHeader32*)header;
    env->sun_intensity = 0.0f;
    env->flags |= 2u;
    if (!shadows) env->flags &= ~4u;
    GpuLight64 *lights = (GpuLight64*)(env + 1);
    for (uint32_t j = 0; j < count; ++j) {
        GpuLight64 p = {{1.5f, .4f, 1.f, 12.f}, {1, 1, 1, kind ? 100.f : 6.f},
                        {-1.5f, -.4f, -1.f, .98f}, {.85f, 0, 0, 0}};
        if (j + 1 < count) p.color_intensity[3] = 0.001f;
        memcpy(&p.outer_kind_flags[1], &kind, sizeof(kind));
        memcpy(&p.outer_kind_flags[2], &flags, sizeof(flags));
        lights[j] = p;
    }
#endif
    ++ticks;
    return 0;
}

MALPHAS_EXPORT void malphas_shutdown(MalphasHostTable *host) {
    shutdown_player(host);
    dlclose(core);
    if (errors) return;
    printf("LIGHT_RUN count=%u ticks=%u original=%u sun=%.2f ambient=%.2f flags=%u\n",
           count, ticks, original.light_count, original.sun_intensity, original.ambient_intensity, original.flags);
    for (uint32_t i = 0; i + FRAMES_IN_FLIGHT < ticks; ++i)
        printf("LIGHT_US %u %.6f %.6f %.6f %.6f %.6f\n", i, samples[i].resolve_us, samples[i].gpu_us,
               samples[i].process_cpu_us, samples[i].thread_cpu_us, samples[i].wall_us);
}
