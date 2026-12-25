#ifndef MALPHAS_PAL_BENCH_H
#define MALPHAS_PAL_BENCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasBenchExposure {
    uint32_t fixed;
    float    ev100;
} MalphasBenchExposure;

typedef struct MalphasBenchConfig {
    uint32_t cam_override;     /* 0 = core default, 1 = lookat, 2 = Bevy quaternion */
    float    cam_pos[3];
    float    cam_param[4];     /* lookat: (tx,ty,tz,0); quat: (qx,qy,qz,qw) */
    float    cam_fov_deg;
    uint32_t sun_override;
    float    sun_dir[3];
    uint32_t no_sun;           /* zero the directional light; the sky or HDRI stays */
    uint32_t outdoor_sky;
    uint32_t no_local_lights;  /* preserve the sky, sun and emissive materials */
    MalphasBenchExposure exposure;
    uint32_t bench_frames;     /* 0 = disabled, >0 = measured frames after warmup */
    uint32_t warmup_frames;    /* frames skipped before recording stats */
    uint32_t particle_burst;   /* particles of one test burst above the origin */
    uint32_t hide_ui;          /* 1 = force ui_primitive_count = 0 (pure 3D viewport) */
    const char* bench_label;
    const char* hdri_path;     /* NULL = disabled, "studio" or path to Radiance .hdr */
} MalphasBenchConfig;

typedef struct MalphasBenchStats {
    double*  gpu_us;
    double*  wall_us;
    uint32_t cap;
    uint32_t count;
    uint32_t seen_frames;
} MalphasBenchStats;

typedef struct MalphasBenchClock {
    double   older_sec;
    double   newer_sec;
    uint32_t next_frame;
} MalphasBenchClock;

#define MALPHAS_BENCH_READBACK_LAG 2u

/* Budget submissions for warmup + requested samples + 2-frame readback lag unless capped. */
static inline uint32_t malphas_bench_frame_budget(
    const MalphasBenchConfig* cfg, uint32_t explicit_max_frames
) {
    if (explicit_max_frames > 0u) return explicit_max_frames;
    if (!cfg || cfg->bench_frames == 0u) return 0u;
    const uint64_t total = (uint64_t)cfg->warmup_frames +
                           (uint64_t)cfg->bench_frames +
                           (uint64_t)MALPHAS_BENCH_READBACK_LAG;
    return total > (uint64_t)UINT32_MAX ? UINT32_MAX : (uint32_t)total;
}

static inline int32_t malphas_bench_stats_is_incomplete(
    const MalphasBenchStats* st, const MalphasBenchConfig* cfg
) {
    const uint32_t requested = (cfg && cfg->bench_frames > 0u) ? cfg->bench_frames : (st ? st->cap : 0u);
    if (requested == 0u) return 0;
    return (!st || st->count < requested) ? 1 : 0;
}

/* At frame N the GPU reports N-2. Keep the first start time across retries. */
static inline int32_t malphas_bench_frame_wall_us(
    MalphasBenchClock* timer, uint32_t frame, double now_sec, double* wall_us
) {
    if (frame != timer->next_frame) return 0;
    *wall_us = (timer->newer_sec - timer->older_sec) * 1e6;
    timer->older_sec = timer->newer_sec;
    timer->newer_sec = now_sec;
    ++timer->next_frame;
    return frame >= MALPHAS_BENCH_READBACK_LAG;
}

void    malphas_bench_config_init(MalphasBenchConfig* cfg);
/* Returns 1 for a consumed option, 0 for an unknown argument, -1 on invalid input. */
int32_t malphas_bench_parse_arg(MalphasBenchConfig* cfg, int argc, char** argv, int* io_idx);
void    malphas_bench_apply_exposure(const MalphasBenchExposure* exposure, uint32_t* flags, float* ev100);
void    malphas_bench_write_camera(
    const MalphasBenchConfig* cfg,
    uint32_t                  width,
    uint32_t                  height,
    void*                     out_camera_gpu_96b
);
void    malphas_bench_stats_init(MalphasBenchStats* st, uint32_t cap);
void    malphas_bench_stats_record(MalphasBenchStats* st, uint32_t warmup, double gpu_us, double wall_us);
int32_t malphas_bench_stats_format(
    const MalphasBenchStats*  st,
    const MalphasBenchConfig* cfg,
    uint32_t                  w,
    uint32_t                  h,
    char*                     out_buf,
    uint32_t                  out_cap
);
void    malphas_bench_stats_print(const MalphasBenchStats* st, const MalphasBenchConfig* cfg, uint32_t w, uint32_t h);
void    malphas_bench_stats_destroy(MalphasBenchStats* st);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_BENCH_H */
