#ifndef MALPHAS_PAL_BENCH_H
#define MALPHAS_PAL_BENCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MalphasBenchConfig {
    uint32_t cam_override;     /* 0 = core default, 1 = lookat, 2 = Bevy quaternion */
    float    cam_pos[3];
    float    cam_param[4];     /* lookat: (tx,ty,tz,0); quat: (qx,qy,qz,qw) */
    float    cam_fov_deg;
    uint32_t sun_override;
    float    sun_dir[3];
    uint32_t outdoor_sky;
    uint32_t bench_frames;     /* 0 = disabled, >0 = measured frames after warmup */
    uint32_t warmup_frames;    /* frames skipped before recording stats */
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

void    malphas_bench_config_init(MalphasBenchConfig* cfg);
int32_t malphas_bench_parse_arg(MalphasBenchConfig* cfg, int argc, char** argv, int* io_idx);
void    malphas_bench_write_camera(
    const MalphasBenchConfig* cfg,
    uint32_t                  width,
    uint32_t                  height,
    void*                     out_camera_gpu_96b
);
void    malphas_bench_stats_init(MalphasBenchStats* st, uint32_t cap);
void    malphas_bench_stats_record(MalphasBenchStats* st, uint32_t warmup, double gpu_us, double wall_us);
void    malphas_bench_stats_print(const MalphasBenchStats* st, const MalphasBenchConfig* cfg, uint32_t w, uint32_t h);
void    malphas_bench_stats_destroy(MalphasBenchStats* st);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_BENCH_H */
