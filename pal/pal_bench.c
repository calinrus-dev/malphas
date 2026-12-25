#if defined(_WIN32) && !defined(_CRT_SECURE_NO_WARNINGS)
  #define _CRT_SECURE_NO_WARNINGS
#endif

#include "pal_bench.h"
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MALPHAS_BENCH_PI 3.14159265358979323846f

void malphas_bench_config_init(MalphasBenchConfig* cfg) {
    if (!cfg) return;
    memset(cfg, 0, sizeof(*cfg));
    cfg->cam_fov_deg   = 60.0f;
    cfg->warmup_frames = 10u;
    cfg->bench_label   = "scene";
}

static int parse_floats_csv(const char* s, float* out, int min_n, int max_n) {
    if (!s || !out) return 0;
    int count = 0;
    const char* p = s;
    while (*p != '\0' && count < max_n) {
        char* end = NULL;
        float v = strtof(p, &end);
        if (end == p) break;
        out[count++] = v;
        p = end;
        if (*p == ',' || *p == ' ') ++p;
        else break;
    }
    return count >= min_n ? count : 0;
}

int32_t malphas_bench_parse_arg(MalphasBenchConfig* cfg, int argc, char** argv, int* io_idx) {
    if (!cfg || !argv || !io_idx || *io_idx >= argc) return 0;
    int i = *io_idx;
    const char* a = argv[i];
    if (strcmp(a, "--cam-lookat") == 0 && i + 1 < argc) {
        float vals[7] = { 0.0f };
        int n = parse_floats_csv(argv[++i], vals, 6, 7);
        if (n >= 6) {
            cfg->cam_override = 1u;
            cfg->cam_pos[0] = vals[0]; cfg->cam_pos[1] = vals[1]; cfg->cam_pos[2] = vals[2];
            cfg->cam_param[0] = vals[3]; cfg->cam_param[1] = vals[4]; cfg->cam_param[2] = vals[5];
            if (n >= 7 && vals[6] > 5.0f && vals[6] < 170.0f) cfg->cam_fov_deg = vals[6];
        }
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--cam-quat") == 0 && i + 1 < argc) {
        float vals[8] = { 0.0f };
        int n = parse_floats_csv(argv[++i], vals, 7, 8);
        if (n >= 7) {
            cfg->cam_override = 2u;
            cfg->cam_pos[0] = vals[0]; cfg->cam_pos[1] = vals[1]; cfg->cam_pos[2] = vals[2];
            cfg->cam_param[0] = vals[3]; cfg->cam_param[1] = vals[4];
            cfg->cam_param[2] = vals[5]; cfg->cam_param[3] = vals[6];
            if (n >= 8 && vals[7] > 5.0f && vals[7] < 170.0f) cfg->cam_fov_deg = vals[7];
        }
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--sun") == 0 && i + 1 < argc) {
        float vals[3] = { 0.0f };
        if (parse_floats_csv(argv[++i], vals, 3, 3) == 3) {
            float l = sqrtf(vals[0]*vals[0] + vals[1]*vals[1] + vals[2]*vals[2]);
            if (l > 1e-6f) {
                cfg->sun_override = 1u;
                cfg->sun_dir[0] = vals[0] / l; cfg->sun_dir[1] = vals[1] / l; cfg->sun_dir[2] = vals[2] / l;
            }
        }
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--fixed-ev100") == 0) {
        const char* text = i + 1 < argc ? argv[i + 1] : "";
        char* end = NULL;
        errno = 0;
        float ev = strtof(text, &end);
        if (end == text || *end != '\0' || errno == ERANGE || !isfinite(ev) || ev < -32.0f || ev > 32.0f) {
            return -1;
        }
        cfg->exposure.fixed = 1u;
        cfg->exposure.ev100 = ev;
        *io_idx = i + 1;
        return 1;
    }
    if (strcmp(a, "--no-sun") == 0) { cfg->no_sun = 1u; return 1; }
    if (strcmp(a, "--no-local-lights") == 0) { cfg->no_local_lights = 1u; return 1; }
    if (strcmp(a, "--outdoor-sky") == 0) { cfg->outdoor_sky = 1u; return 1; }
    if (strcmp(a, "--hide-ui") == 0) { cfg->hide_ui = 1u; return 1; }
    if (strcmp(a, "--particles") == 0 && i + 1 < argc) {
        cfg->particle_burst = (uint32_t)strtoul(argv[++i], NULL, 10);
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--bench-frames") == 0 && i + 1 < argc) {
        cfg->bench_frames = (uint32_t)strtoul(argv[++i], NULL, 10);
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--bench-warmup") == 0 && i + 1 < argc) {
        cfg->warmup_frames = (uint32_t)strtoul(argv[++i], NULL, 10);
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--bench-label") == 0 && i + 1 < argc) {
        cfg->bench_label = argv[++i];
        *io_idx = i;
        return 1;
    }
    if (strcmp(a, "--hdri") == 0 && i + 1 < argc) {
        cfg->hdri_path = argv[++i];
        *io_idx = i;
        return 1;
    }
    return 0;
}

void malphas_bench_apply_exposure(const MalphasBenchExposure* exposure, uint32_t* flags, float* ev100) {
    if (!exposure->fixed) return;
    *flags |= 1u; /* ENV_FLAG_EXPOSURE in scene_common.slang */
    *ev100 = exposure->ev100;
}

typedef struct BenchCameraGpu96 {
    float   view_proj[16];
    int32_t cam_sector_km[3];
    uint32_t pad0;
    float   cam_local_m[3];
    float   pad1;
} BenchCameraGpu96;

void malphas_bench_write_camera(
    const MalphasBenchConfig* cfg,
    uint32_t                  width,
    uint32_t                  height,
    void*                     out_camera_gpu_96b
) {
    if (!cfg || !out_camera_gpu_96b || cfg->cam_override == 0u || width == 0u || height == 0u) return;
    BenchCameraGpu96* cam = (BenchCameraGpu96*)out_camera_gpu_96b;
    const float ex = cfg->cam_pos[0], ey = cfg->cam_pos[1], ez = cfg->cam_pos[2];
    float s[3] = { 1.0f, 0.0f, 0.0f };
    float u[3] = { 0.0f, 1.0f, 0.0f };
    float b[3] = { 0.0f, 0.0f, 1.0f }; /* camera +Z (backward) */

    if (cfg->cam_override == 1u) {
        float fx = cfg->cam_param[0] - ex, fy = cfg->cam_param[1] - ey, fz = cfg->cam_param[2] - ez;
        float fl = sqrtf(fx*fx + fy*fy + fz*fz);
        if (fl < 1e-6f) { fx = 0.0f; fy = 0.0f; fz = -1.0f; fl = 1.0f; }
        fx /= fl; fy /= fl; fz /= fl;
        b[0] = -fx; b[1] = -fy; b[2] = -fz;
        const float up[3] = { 0.0f, 1.0f, 0.0f };
        s[0] = fy * up[2] - fz * up[1];
        s[1] = fz * up[0] - fx * up[2];
        s[2] = fx * up[1] - fy * up[0];
        float sl = sqrtf(s[0]*s[0] + s[1]*s[1] + s[2]*s[2]);
        if (sl < 1e-6f) { s[0] = 1.0f; s[1] = 0.0f; s[2] = 0.0f; sl = 1.0f; }
        s[0] /= sl; s[1] /= sl; s[2] /= sl;
        u[0] = s[1]*fz - s[2]*fy; u[1] = s[2]*fx - s[0]*fz; u[2] = s[0]*fy - s[1]*fx;
    } else {
        /* Right-handed quaternion (qx,qy,qz,qw) matching Bevy / glam Transform::rotation */
        float qx = cfg->cam_param[0], qy = cfg->cam_param[1], qz = cfg->cam_param[2], qw = cfg->cam_param[3];
        float ql = sqrtf(qx*qx + qy*qy + qz*qz + qw*qw);
        if (ql > 1e-6f) { qx /= ql; qy /= ql; qz /= ql; qw /= ql; }
        s[0] = 1.0f - 2.0f*(qy*qy + qz*qz); s[1] = 2.0f*(qx*qy + qw*qz);        s[2] = 2.0f*(qx*qz - qw*qy);
        u[0] = 2.0f*(qx*qy - qw*qz);        u[1] = 1.0f - 2.0f*(qx*qx + qz*qz); u[2] = 2.0f*(qy*qz + qw*qx);
        b[0] = 2.0f*(qx*qz + qw*qy);        b[1] = 2.0f*(qy*qz - qw*qx);        b[2] = 1.0f - 2.0f*(qx*qx + qy*qy);
    }

    float v[16];
    memset(v, 0, sizeof(v));
    v[0] = s[0]; v[4] = s[1]; v[8]  = s[2]; v[12] = -(s[0]*ex + s[1]*ey + s[2]*ez);
    v[1] = u[0]; v[5] = u[1]; v[9]  = u[2]; v[13] = -(u[0]*ex + u[1]*ey + u[2]*ez);
    v[2] = b[0]; v[6] = b[1]; v[10] = b[2]; v[14] = -(b[0]*ex + b[1]*ey + b[2]*ez);
    v[15] = 1.0f;

    const float aspect = (float)width / (float)height;
    const float fov    = cfg->cam_fov_deg * (MALPHAS_BENCH_PI / 180.0f);
    const float tn     = tanf(fov * 0.5f);
    const float zn     = 0.1f;
    const float zf     = 1000.0f;
    float p[16];
    memset(p, 0, sizeof(p));
    p[0]  =  1.0f / (aspect * tn);
    p[5]  = -1.0f / tn;
    p[10] =  zf / (zn - zf);
    p[11] = -1.0f;
    p[14] = (zf * zn) / (zn - zf);

    for (int col = 0; col < 4; ++col) {
        for (int row = 0; row < 4; ++row) {
            cam->view_proj[col * 4 + row] =
                p[0 * 4 + row] * v[col * 4 + 0] +
                p[1 * 4 + row] * v[col * 4 + 1] +
                p[2 * 4 + row] * v[col * 4 + 2] +
                p[3 * 4 + row] * v[col * 4 + 3];
        }
    }
    cam->cam_sector_km[0] = 0; cam->cam_sector_km[1] = 0; cam->cam_sector_km[2] = 0;
    cam->cam_local_m[0] = ex; cam->cam_local_m[1] = ey; cam->cam_local_m[2] = ez;
}

void malphas_bench_stats_init(MalphasBenchStats* st, uint32_t cap) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    if (cap == 0u) return;
    st->gpu_us  = (double*)calloc(cap, sizeof(double));
    st->wall_us = (double*)calloc(cap, sizeof(double));
    if (st->gpu_us && st->wall_us) st->cap = cap;
    else { free(st->gpu_us); free(st->wall_us); st->gpu_us = NULL; st->wall_us = NULL; }
}

void malphas_bench_stats_record(MalphasBenchStats* st, uint32_t warmup, double gpu_us, double wall_us) {
    if (!st || !st->gpu_us || !st->wall_us) return;
    st->seen_frames++;
    if (st->seen_frames <= warmup) return;
    if (st->count < st->cap) {
        st->gpu_us[st->count]  = gpu_us;
        st->wall_us[st->count] = wall_us;
        st->count++;
    }
}

static int cmp_double_asc(const void* a, const void* b) {
    const double da = *(const double*)a;
    const double db = *(const double*)b;
    return (da > db) - (da < db);
}

static double pct_sorted(const double* arr, uint32_t n, double p) {
    if (n == 0u) return 0.0;
    double idx = p * (double)(n - 1u);
    uint32_t lo = (uint32_t)idx;
    uint32_t hi = (lo + 1u < n) ? (lo + 1u) : lo;
    double t = idx - (double)lo;
    return arr[lo] * (1.0 - t) + arr[hi] * t;
}

int32_t malphas_bench_stats_format(
    const MalphasBenchStats*  st,
    const MalphasBenchConfig* cfg,
    uint32_t                  w,
    uint32_t                  h,
    char*                     out_buf,
    uint32_t                  out_cap
) {
    if (!out_buf || out_cap == 0u) return -1;
    out_buf[0] = '\0';
    const uint32_t requested = (cfg && cfg->bench_frames > 0u) ? cfg->bench_frames : (st ? st->cap : 0u);
    const char* label = (cfg && cfg->bench_label) ? cfg->bench_label : "scene";
    if (!st || st->count == 0u || !st->gpu_us || !st->wall_us) {
        if (requested == 0u) return 0;
        return (int32_t)snprintf(
            out_buf, (size_t)out_cap,
            "BENCH_SUMMARY | label=%s res=%ux%u frames=0 requested=%u status=incomplete\n",
            label, w, h, requested
        );
    }
    const uint32_t n = st->count;
    const int32_t incomplete = (requested > 0u && n < requested) ? 1 : 0;
    double* sg = (double*)malloc(n * sizeof(double));
    double* sw = (double*)malloc(n * sizeof(double));
    if (!sg || !sw) { free(sg); free(sw); return -1; }
    memcpy(sg, st->gpu_us, n * sizeof(double));
    memcpy(sw, st->wall_us, n * sizeof(double));
    qsort(sg, n, sizeof(double), cmp_double_asc);
    qsort(sw, n, sizeof(double), cmp_double_asc);

    double sum_g = 0.0, sum_w = 0.0;
    for (uint32_t i = 0u; i < n; ++i) { sum_g += sg[i]; sum_w += sw[i]; }
    const double avg_g_ms = (sum_g / (double)n) * 0.001;
    const double avg_w_ms = (sum_w / (double)n) * 0.001;
    const double p50_g_ms = pct_sorted(sg, n, 0.50) * 0.001;
    const double p95_g_ms = pct_sorted(sg, n, 0.95) * 0.001;
    const double p99_g_ms = pct_sorted(sg, n, 0.99) * 0.001;
    const double p99_w_ms = pct_sorted(sw, n, 0.99) * 0.001;
    uint32_t low_k = n / 100u;
    if (low_k == 0u) low_k = 1u;
    double worst_g = 0.0;
    for (uint32_t i = n - low_k; i < n; ++i) worst_g += sg[i];
    const double low1_g_ms  = (worst_g / (double)low_k) * 0.001;
    const double avg_gpu_fps = avg_g_ms > 1e-6 ? (1000.0 / avg_g_ms) : 0.0;
    const double low1_gpu_fps = low1_g_ms > 1e-6 ? (1000.0 / low1_g_ms) : 0.0;

    int written = 0;
    if (incomplete) {
        written = snprintf(
            out_buf, (size_t)out_cap,
            "BENCH_SUMMARY | label=%s res=%ux%u frames=%u avg_gpu_ms=%.3f p50_gpu_ms=%.3f "
            "p95_gpu_ms=%.3f p99_gpu_ms=%.3f low1_gpu_ms=%.3f avg_gpu_fps=%.1f low1_gpu_fps=%.1f "
            "avg_wall_ms=%.3f p99_wall_ms=%.3f requested=%u status=incomplete\n",
            label, w, h, n, avg_g_ms, p50_g_ms, p95_g_ms, p99_g_ms, low1_g_ms,
            avg_gpu_fps, low1_gpu_fps, avg_w_ms, p99_w_ms, requested
        );
    } else {
        written = snprintf(
            out_buf, (size_t)out_cap,
            "BENCH_SUMMARY | label=%s res=%ux%u frames=%u avg_gpu_ms=%.3f p50_gpu_ms=%.3f "
            "p95_gpu_ms=%.3f p99_gpu_ms=%.3f low1_gpu_ms=%.3f avg_gpu_fps=%.1f low1_gpu_fps=%.1f "
            "avg_wall_ms=%.3f p99_wall_ms=%.3f\n",
            label, w, h, n, avg_g_ms, p50_g_ms, p95_g_ms, p99_g_ms, low1_g_ms,
            avg_gpu_fps, low1_gpu_fps, avg_w_ms, p99_w_ms
        );
    }
    free(sg);
    free(sw);
    return (int32_t)written;
}

void malphas_bench_stats_print(const MalphasBenchStats* st, const MalphasBenchConfig* cfg, uint32_t w, uint32_t h) {
    char buf[512];
    const int32_t n = malphas_bench_stats_format(st, cfg, w, h, buf, (uint32_t)sizeof(buf));
    if (n > 0) {
        fputs(buf, stdout);
    }
}

void malphas_bench_stats_destroy(MalphasBenchStats* st) {
    if (!st) return;
    free(st->gpu_us);
    free(st->wall_us);
    memset(st, 0, sizeof(*st));
}
