#define _POSIX_C_SOURCE 200809L
#ifndef FLECS_NDEBUG
#define FLECS_NDEBUG
#endif
#include "flecs.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct { float x, y, z; } Pos;
typedef struct { float x, y, z; } Vel;
typedef struct { float x, y, z; } WorldPos;
typedef struct { float v; } DataVal;
typedef struct { float a; } Blob4;
typedef struct { float v[3]; } Blob12;
typedef struct { float v[8]; } Blob32;
typedef struct { float v[16]; } Blob64;
typedef struct { uint64_t a, b; } SparseTagData;

/* Benchmark 21: 24-component complex entity (~416 B/entity, Hot/Medium/Cold) */
typedef struct { float x, y, z, w; } RotQuat;
typedef struct { float x, y, z; } Scale;
typedef struct { float x, y, z; } AabbExt;
typedef struct { float cur, max; } Health;
typedef struct { float cur, max; } Stamina;
typedef struct { float cur, dur; } Cooldown;
typedef struct { uint32_t state, target; } AiState;
typedef struct { float slots[16]; } Inventory;
typedef struct { uint64_t bits[4]; } QuestFlags;
typedef struct { float weights[8]; } LootTable;
typedef struct { uint64_t a, b; } DialogueRef;
typedef struct { float v[4]; } AudioMeta;
typedef struct { uint64_t a, b; } NetSync;
typedef struct { uint64_t a, b; } DebugTag;
typedef struct { uint32_t v[4]; } Faction;
typedef struct { uint32_t v[4]; } Crafting;
typedef struct { uint32_t v[4]; } Equipment;
typedef struct { float v[4]; } StatusFx;
typedef struct { float v[4]; } PathCache;
typedef struct { float v[4]; } AnimMeta;
typedef struct { uint64_t a, b; } SaveMeta;

_Static_assert(sizeof(Pos) == 12 && sizeof(Vel) == 12 && sizeof(WorldPos) == 12, "Hot 12B");
_Static_assert(sizeof(RotQuat) == 16 && sizeof(Scale) == 12 && sizeof(AabbExt) == 12, "Hot ext");
_Static_assert(sizeof(Health) == 8 && sizeof(Stamina) == 8 && sizeof(Cooldown) == 8 && sizeof(AiState) == 8, "Med 8B");
_Static_assert(sizeof(Inventory) == 64 && sizeof(QuestFlags) == 32 && sizeof(LootTable) == 32, "Cold large");
_Static_assert(sizeof(DialogueRef) == 16 && sizeof(AudioMeta) == 16 && sizeof(NetSync) == 16 &&
               sizeof(DebugTag) == 16 && sizeof(Faction) == 16 && sizeof(Crafting) == 16 &&
               sizeof(Equipment) == 16 && sizeof(StatusFx) == 16 && sizeof(PathCache) == 16 &&
               sizeof(AnimMeta) == 16 && sizeof(SaveMeta) == 16, "Cold 16B");

static double now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e9 + (double)ts.tv_nsec;
}

static uint32_t xorshift32(uint32_t* s) {
    uint32_t x = *s;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *s = x;
    return x;
}

static int cmp_double(const void* a, const void* b) {
    double da = *(const double*)a, db = *(const double*)b;
    return (da > db) - (da < db);
}

static double median_us(double* samples_ns, int n) {
    qsort(samples_ns, (size_t)n, sizeof(double), cmp_double);
    return samples_ns[n / 2] / 1e3;
}

static void emit_bench(const char* name, double us, double chk) {
    printf("BENCH %s %.4f %.6f\n", name, us, chk);
    fflush(stdout);
}

static void emit_bench_packets(const char* name, double us, double chk, uint64_t packets, uint64_t bytes) {
    double kib = (double)bytes / 1024.0;
    printf("BENCH %s %.4f %.6f packets=%llu bytes=%llu kib_frame=%.2f\n",
           name, us, chk, (unsigned long long)packets, (unsigned long long)bytes, kib);
    fflush(stdout);
}

/* Identical Cody-Waite + minimax sincos polynomial used across all 3 engines (bench 05) */
static inline void fast_sincos(float x, float* out_s, float* out_c) {
    float k = nearbyintf(x * 0.63661977236758134308f);
    float r = fmaf(k, -7.549789948768648e-8f,
              fmaf(k, -4.837512969970703125e-4f,
              fmaf(k, -1.5703125f, x)));
    float r2 = r * r;
    float s_poly = fmaf(r * r2, fmaf(r2, fmaf(r2, -1.9515295891e-4f, 8.3321608736e-3f), -1.6666654611e-1f), r);
    float c_poly = fmaf(r2, fmaf(r2, fmaf(r2, fmaf(r2, 2.443315711809948e-5f, -1.388731625493765e-3f), 4.166664568298827e-2f), -0.5f), 1.0f);
    int32_t q = (int32_t)k;
    int swap = (q & 1) != 0;
    float sr = swap ? c_poly : s_poly;
    float cr = swap ? s_poly : c_poly;
    *out_s = ((q & 2) != 0) ? -sr : sr;
    *out_c = (((q + 1) & 2) != 0) ? -cr : cr;
}

static void bench_01_simple_insert_10k(void) {
    const int N = 10000, ROUNDS = 15;
    double samples[15];
    uint64_t sink = 0;
    double chk = 0.0;
    for (int it = 0; it < ROUNDS; ++it) {
        ecs_world_t* w = ecs_init();
        ECS_COMPONENT(w, Pos);
        ECS_COMPONENT(w, Vel);
        ecs_dim(w, N);
        ecs_table_t* tbl = ecs_table_add_id(w, ecs_table_add_id(w, NULL, ecs_id(Pos)), ecs_id(Vel));
        double t0 = now_ns();
        for (int i = 0; i < N; ++i) {
            ecs_entity_t e = ecs_new_w_table(w, tbl);
            *ecs_get_mut(w, e, Pos) = (Pos){ i * 0.01f, i * 0.02f, i * 0.03f };
            *ecs_get_mut(w, e, Vel) = (Vel){ 1.0f, -0.5f, 0.25f };
            sink += e;
        }
        samples[it] = now_ns() - t0;
        if (it == ROUNDS - 1) {
            ecs_query_t* q = ecs_query(w, { .terms = { { ecs_id(Pos), .inout = EcsIn } } });
            ecs_iter_t iter = ecs_query_iter(w, q);
            while (ecs_query_next(&iter)) {
                const Pos* p = ecs_field(&iter, Pos, 0);
                for (int i = 0; i < iter.count; ++i) chk += (double)p[i].x;
            }
            ecs_query_fini(q);
            if (sink == 0) chk = -1.0;
        }
        ecs_fini(w);
    }
    emit_bench("01_simple_insert_10k", median_us(samples, ROUNDS), chk);
}

static void bench_02_batch_insert_10k(void) {
    const int N = 10000, ROUNDS = 21;
    double samples[21];
    Pos* pos = malloc(sizeof(Pos) * N);
    Vel* vel = malloc(sizeof(Vel) * N);
    for (int i = 0; i < N; ++i) {
        pos[i] = (Pos){ i * 0.01f, i * 0.02f, i * 0.03f };
        vel[i] = (Vel){ 1.0f, -0.5f, 0.25f };
    }
    double chk = 0.0;
    for (int it = 0; it < ROUNDS; ++it) {
        ecs_world_t* w = ecs_init();
        ECS_COMPONENT(w, Pos);
        ECS_COMPONENT(w, Vel);
        ecs_dim(w, N);
        double t0 = now_ns();
        const ecs_entity_t* ents = ecs_bulk_init(w, &(ecs_bulk_desc_t){
            .count = N,
            .ids = { ecs_id(Pos), ecs_id(Vel) },
            .data = (void*[]){ pos, vel }
        });
        samples[it] = now_ns() - t0;
        if (it == ROUNDS - 1) {
            for (int i = 0; i < N; ++i) chk += (double)ecs_get(w, ents[i], Pos)->x;
        }
        ecs_fini(w);
    }
    free(pos);
    free(vel);
    emit_bench("02_batch_insert_10k", median_us(samples, ROUNDS), chk);
}

static void bench_03_simple_iter_10k(void) {
    const int N = 10000, ITERS = 2000;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    for (int i = 0; i < N; ++i) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Pos, { i * 0.01f, i * 0.02f, i * 0.03f });
        ecs_set(w, e, Vel, { 1.0f, -0.5f, 0.25f });
    }
    ecs_query_t* q = ecs_query(w, {
        .terms = { { ecs_id(Pos) }, { ecs_id(Vel), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < 50; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* p = ecs_field(&it, Pos, 0);
            const Vel* v = ecs_field(&it, Vel, 1);
            for (int i = 0; i < it.count; ++i) {
                p[i].x += v[i].x * 0.016f;
                p[i].y += v[i].y * 0.016f;
                p[i].z += v[i].z * 0.016f;
            }
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* restrict p = ecs_field(&it, Pos, 0);
            const Vel* restrict v = ecs_field(&it, Vel, 1);
            for (int i = 0; i < it.count; ++i) {
                p[i].x += v[i].x * 0.016f;
                p[i].y += v[i].y * 0.016f;
                p[i].z += v[i].z * 0.016f;
            }
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    ecs_iter_t it = ecs_query_iter(w, q);
    while (ecs_query_next(&it)) {
        const Pos* p = ecs_field(&it, Pos, 0);
        for (int i = 0; i < it.count; ++i) chk += (double)p[i].x;
    }
    emit_bench("03_simple_iter_10k", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_04_frag_iter_26x64(void) {
    const int ITERS = 5000;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, DataVal);
    ecs_entity_t tags[26];
    for (int t = 0; t < 26; ++t) {
        tags[t] = ecs_new(w);
        for (int i = 0; i < 64; ++i) {
            ecs_entity_t e = ecs_new(w);
            ecs_set(w, e, DataVal, { 1.0f + (float)i * 0.01f });
            ecs_add_id(w, e, tags[t]);
        }
    }
    ecs_query_t* q = ecs_query(w, { .terms = { { ecs_id(DataVal) } }, .cache_kind = EcsQueryCacheAuto });
    for (int k = 0; k < 50; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            DataVal* d = ecs_field(&it, DataVal, 0);
            for (int i = 0; i < it.count; ++i) d[i].v *= 1.0001f;
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            DataVal* restrict d = ecs_field(&it, DataVal, 0);
            for (int i = 0; i < it.count; ++i) d[i].v *= 1.0001f;
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const DataVal* d = ecs_field(&it, DataVal, 0);
            for (int i = 0; i < it.count; ++i) chk += (double)d[i].v;
        }
    }
    emit_bench("04_frag_iter_26x64", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_05_heavy_math_10k(void) {
    const int N = 10000, ITERS = 500;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    ECS_COMPONENT(w, WorldPos);
    for (int i = 0; i < N; ++i) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Pos, { i * 0.01f, i * 0.02f, i * 0.03f });
        ecs_set(w, e, Vel, { 1.0f, -0.5f, 0.25f });
        ecs_set(w, e, WorldPos, { 0, 0, 0 });
    }
    ecs_query_t* q = ecs_query(w, {
        .terms = { { ecs_id(Pos) }, { ecs_id(Vel), .inout = EcsIn }, { ecs_id(WorldPos), .inout = EcsOut } },
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < 20; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* p = ecs_field(&it, Pos, 0);
            const Vel* v = ecs_field(&it, Vel, 1);
            WorldPos* wp = ecs_field(&it, WorldPos, 2);
            for (int i = 0; i < it.count; ++i) {
                p[i].x = fmaf(v[i].x, 0.016f, p[i].x);
                p[i].y = fmaf(v[i].y, 0.016f, p[i].y);
                p[i].z = fmaf(v[i].z, 0.016f, p[i].z);
                float s, c;
                fast_sincos(fmaf(p[i].x, 0.1f, p[i].y * 0.05f), &s, &c);
                wp[i].x = fmaf(p[i].x, c, -(p[i].z * s));
                wp[i].y = p[i].y;
                wp[i].z = fmaf(p[i].x, s, p[i].z * c);
            }
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* restrict p = ecs_field(&it, Pos, 0);
            const Vel* restrict v = ecs_field(&it, Vel, 1);
            WorldPos* restrict wp = ecs_field(&it, WorldPos, 2);
            for (int i = 0; i < it.count; ++i) {
                p[i].x = fmaf(v[i].x, 0.016f, p[i].x);
                p[i].y = fmaf(v[i].y, 0.016f, p[i].y);
                p[i].z = fmaf(v[i].z, 0.016f, p[i].z);
                float s, c;
                fast_sincos(fmaf(p[i].x, 0.1f, p[i].y * 0.05f), &s, &c);
                wp[i].x = fmaf(p[i].x, c, -(p[i].z * s));
                wp[i].y = p[i].y;
                wp[i].z = fmaf(p[i].x, s, p[i].z * c);
            }
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const WorldPos* wp = ecs_field(&it, WorldPos, 2);
            for (int i = 0; i < it.count; ++i) chk += (double)wp[i].x;
        }
    }
    emit_bench("05_heavy_math_10k", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void run_sparse_changed_bench(const char* name, int uniform_scatter) {
    const int N = 10000, ITERS = 1000;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, WorldPos);
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * N);
    for (int i = 0; i < N; ++i) {
        ents[i] = ecs_new(w);
        ecs_set(w, ents[i], Pos, { i * 0.01f, i * 0.02f, i * 0.03f });
        ecs_set(w, ents[i], WorldPos, { 0, 0, 0 });
    }
    ecs_query_t* q1 = ecs_query(w, {
        .terms = { { ecs_id(Pos), .inout = EcsIn }, { ecs_id(WorldPos), .inout = EcsOut } },
        .flags = EcsQueryDetectChanges,
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q2 = ecs_query(w, {
        .terms = { { ecs_id(Pos), .inout = EcsIn }, { ecs_id(WorldPos), .inout = EcsOut } },
        .flags = EcsQueryDetectChanges,
        .cache_kind = EcsQueryCacheAuto
    });
    /* Initial full sync so WorldPos == Pos for all 10,000 entities and both readers start caught up */
    {
        ecs_iter_t it0 = ecs_query_iter(w, q1);
        while (ecs_query_next(&it0)) {
            const Pos* p = ecs_field(&it0, Pos, 0);
            WorldPos* wp = ecs_field(&it0, WorldPos, 1);
            for (int i = 0; i < it0.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
        }
        ecs_iter_t it1 = ecs_query_iter(w, q2);
        while (ecs_query_next(&it1)) {
            const Pos* p = ecs_field(&it1, Pos, 0);
            WorldPos* wp = ecs_field(&it1, WorldPos, 1);
            for (int i = 0; i < it1.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
        }
    }

    double r1_acc = 0.0, r2_acc = 0.0, total_ns = 0.0;
    for (int k = 0; k < ITERS; ++k) {
        float val = (float)(k + 1) * 0.01f;
        if (!uniform_scatter) {
            for (int i = 0; i < 100; ++i) ecs_set(w, ents[i], Pos, { val, 1.0f, 2.0f });
        } else {
            for (int i = 0; i < N; i += 100) ecs_set(w, ents[i], Pos, { val, 1.0f, 2.0f });
        }
        double t0 = now_ns();
        ecs_iter_t ia = ecs_query_iter(w, q1);
        while (ecs_query_next(&ia)) {
            if (!ecs_iter_changed(&ia)) { ecs_iter_skip(&ia); continue; }
            const Pos* restrict p = ecs_field(&ia, Pos, 0);
            WorldPos* restrict wp = ecs_field(&ia, WorldPos, 1);
            float local_sum = 0.0f;
            for (int i = 0; i < ia.count; ++i) {
                wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
                local_sum += wp[i].x;
            }
            r1_acc += (double)local_sum;
        }
        ecs_iter_t ib = ecs_query_iter(w, q2);
        while (ecs_query_next(&ib)) {
            if (!ecs_iter_changed(&ib)) { ecs_iter_skip(&ib); continue; }
            const Pos* restrict p = ecs_field(&ib, Pos, 0);
            WorldPos* restrict wp = ecs_field(&ib, WorldPos, 1);
            float local_sum = 0.0f;
            for (int i = 0; i < ib.count; ++i) {
                wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
                local_sum += wp[i].x;
            }
            r2_acc += (double)local_sum;
        }
        total_ns += (now_ns() - t0);
    }
    if (r1_acc <= 0.0 || fabs(r1_acc - r2_acc) > 1e-3 + 1e-5 * fabs(r1_acc)) {
        fprintf(stderr, "ERROR %s: non-destructive reader mismatch r1=%.6f r2=%.6f\n", name, r1_acc, r2_acc);
        exit(1);
    }
    double chk = 0.0;
    for (int i = 0; i < N; ++i) chk += (double)ecs_get(w, ents[i], WorldPos)->x;
    emit_bench(name, (total_ns / ITERS) / 1e3, chk);
    free(ents);
    ecs_query_fini(q1);
    ecs_query_fini(q2);
    ecs_fini(w);
}

static void bench_06_sparse_changed_2rdrs(void) {
    run_sparse_changed_bench("06_sparse_changed_2rdrs", 0);
}

static void bench_07_hierarchy_4lvl_10k(void) {
    const int ITERS = 200;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, WorldPos);
    ecs_entity_t d0[125], d1[625], d2[3125];
    for (int i = 0; i < 125; ++i) {
        d0[i] = ecs_new(w);
        ecs_set(w, d0[i], Pos, { 1.0f, 0.5f, -0.25f });
        ecs_set(w, d0[i], WorldPos, { 0, 0, 0 });
    }
    int idx1 = 0;
    for (int i = 0; i < 125; ++i)
        for (int c = 0; c < 5; ++c) {
            d1[idx1] = ecs_new_w_parent(w, d0[i], NULL);
            ecs_set(w, d1[idx1], Pos, { 0.2f * c, 0.1f, 0.3f });
            ecs_set(w, d1[idx1], WorldPos, { 0, 0, 0 });
            idx1++;
        }
    int idx2 = 0;
    for (int i = 0; i < 625; ++i)
        for (int c = 0; c < 5; ++c) {
            d2[idx2] = ecs_new_w_parent(w, d1[i], NULL);
            ecs_set(w, d2[idx2], Pos, { 0.1f * c, 0.2f, -0.1f });
            ecs_set(w, d2[idx2], WorldPos, { 0, 0, 0 });
            idx2++;
        }
    int c3 = 0;
    for (int i = 0; i < 3125 && c3 < 6125; ++i)
        for (int c = 0; c < 2 && c3 < 6125; ++c) {
            ecs_entity_t e = ecs_new_w_parent(w, d2[i], NULL);
            ecs_set(w, e, Pos, { 0.05f, 0.05f, 0.05f });
            ecs_set(w, e, WorldPos, { 0, 0, 0 });
            c3++;
        }
    ecs_query_t* q = ecs_query(w, {
        .terms = {
            { .id = ecs_id(Pos), .inout = EcsIn },
            { .id = ecs_id(WorldPos), .inout = EcsOut },
            { .id = ecs_id(EcsParent), .inout = EcsIn, .oper = EcsOptional }
        },
        .group_by = EcsParentDepth,
        .flags = EcsQueryGroupByOrdered,
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < 10; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Pos* restrict p = ecs_field(&it, Pos, 0);
            WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
            const EcsParent* restrict par = ecs_field(&it, EcsParent, 2);
            if (!par) {
                for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
            } else {
                ecs_entity_t last_pe = 0;
                float px = 0.0f, py = 0.0f, pz = 0.0f;
                for (int i = 0; i < it.count; ++i) {
                    ecs_entity_t pe = par[i].value;
                    if (pe != last_pe) {
                        const WorldPos* pwp = ecs_get(w, pe, WorldPos);
                        px = pwp->x; py = pwp->y; pz = pwp->z;
                        last_pe = pe;
                    }
                    wp[i] = (WorldPos){ px + p[i].x, py + p[i].y, pz + p[i].z };
                }
            }
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Pos* restrict p = ecs_field(&it, Pos, 0);
            WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
            const EcsParent* restrict par = ecs_field(&it, EcsParent, 2);
            if (!par) {
                for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
            } else {
                ecs_entity_t last_pe = 0;
                float px = 0.0f, py = 0.0f, pz = 0.0f;
                for (int i = 0; i < it.count; ++i) {
                    ecs_entity_t pe = par[i].value;
                    if (pe != last_pe) {
                        const WorldPos* pwp = ecs_get(w, pe, WorldPos);
                        px = pwp->x; py = pwp->y; pz = pwp->z;
                        last_pe = pe;
                    }
                    wp[i] = (WorldPos){ px + p[i].x, py + p[i].y, pz + p[i].z };
                }
            }
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    ecs_iter_t it = ecs_query_iter(w, q);
    while (ecs_query_next(&it)) {
        WorldPos* wp = ecs_field(&it, WorldPos, 1);
        for (int i = 0; i < it.count; ++i) chk += (double)wp[i].x;
    }
    emit_bench("07_hierarchy_4lvl_10k", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_08_add_remove_10k(void) {
    const int N = 10000, ROUNDS = 21;
    double samples[21];
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * N);
    for (int i = 0; i < N; ++i) {
        ents[i] = ecs_new(w);
        ecs_set(w, ents[i], Pos, { i * 0.01f, 0, 0 });
    }
    for (int k = 0; k < 5; ++k) {
        for (int i = 0; i < N; ++i) ecs_add(w, ents[i], Vel);
        for (int i = 0; i < N; ++i) ecs_remove(w, ents[i], Vel);
    }
    for (int k = 0; k < ROUNDS; ++k) {
        double t0 = now_ns();
        for (int i = 0; i < N; ++i) ecs_add(w, ents[i], Vel);
        for (int i = 0; i < N; ++i) ecs_remove(w, ents[i], Vel);
        samples[k] = now_ns() - t0;
    }
    double chk = 0.0;
    for (int i = 0; i < N; ++i) chk += (double)ecs_get(w, ents[i], Pos)->x;
    emit_bench("08_add_remove_10k", median_us(samples, ROUNDS), chk);
    free(ents);
    ecs_fini(w);
}

static void bench_09_random_lookup_10k(void) {
    const int N = 10000, ITERS = 500;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * N);
    uint32_t* order = malloc(sizeof(uint32_t) * N);
    uint32_t rng = 0x12345678u;
    for (int i = 0; i < N; ++i) {
        ents[i] = ecs_new(w);
        ecs_set(w, ents[i], Pos, { (float)i * 0.01f, 1.0f, 2.0f });
        order[i] = xorshift32(&rng) % (uint32_t)N;
    }
    double acc = 0.0;
    for (int k = 0; k < 20; ++k)
        for (int i = 0; i < N; ++i) {
            const Pos* p = ecs_get(w, ents[order[i]], Pos);
            acc += (double)(p->x + p->y + p->z);
        }
    acc = 0.0;
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        for (int i = 0; i < N; ++i) {
            const Pos* p = ecs_get(w, ents[order[i]], Pos);
            acc += (double)(p->x + p->y + p->z);
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    emit_bench("09_random_lookup_10k", avg / 1e3, acc);
    free(ents);
    free(order);
    ecs_fini(w);
}

/* Identical 6-thread (main + 5 workers) C11 spin-pool to bench_malphas_driver.c
 * for apples-to-apples parallel query dispatch via Flecs's official ecs_worker_iter API. */
#define FLECS_PAR_WORKERS 5u
#define FLECS_PAR_THREADS 6u
typedef void (*FlecsParFn)(void*, uint32_t, uint32_t);
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    pthread_t       th[FLECS_PAR_WORKERS];
    int             init;
    FlecsParFn      fn;
    void*           ctx;
    _Alignas(64) _Atomic uint32_t stop;
    _Atomic uint32_t gen;
    _Atomic uint32_t sleeping;
    _Alignas(64) _Atomic uint32_t remaining;
} FlecsSpinPool;
static FlecsSpinPool g_par_pool;

static inline void flecs_cpu_pause(void) {
#if defined(__x86_64__) || defined(__i386__)
    __asm__ volatile("pause" ::: "memory");
#elif defined(__aarch64__)
    __asm__ volatile("yield" ::: "memory");
#endif
}

static void* flecs_pool_worker(void* arg) {
    uint32_t tid = (uint32_t)(uintptr_t)arg;
    uint32_t seen = 0u;
    for (;;) {
        uint32_t g = atomic_load_explicit(&g_par_pool.gen, memory_order_acquire);
        if (g == seen) {
            for (uint32_t spin = 0u; spin < 512u; ++spin) {
                flecs_cpu_pause();
                g = atomic_load_explicit(&g_par_pool.gen, memory_order_acquire);
                if (g != seen || atomic_load_explicit(&g_par_pool.stop, memory_order_acquire)) break;
            }
            if (g == seen && !atomic_load_explicit(&g_par_pool.stop, memory_order_acquire)) {
                pthread_mutex_lock(&g_par_pool.mu);
                atomic_fetch_add_explicit(&g_par_pool.sleeping, 1u, memory_order_seq_cst);
                while (!atomic_load_explicit(&g_par_pool.stop, memory_order_seq_cst) &&
                       (g = atomic_load_explicit(&g_par_pool.gen, memory_order_seq_cst)) == seen) {
                    pthread_cond_wait(&g_par_pool.cv, &g_par_pool.mu);
                }
                atomic_fetch_sub_explicit(&g_par_pool.sleeping, 1u, memory_order_relaxed);
                pthread_mutex_unlock(&g_par_pool.mu);
            }
        }
        if (atomic_load_explicit(&g_par_pool.stop, memory_order_acquire)) break;
        seen = g;
        g_par_pool.fn(g_par_pool.ctx, tid, FLECS_PAR_THREADS);
        atomic_fetch_sub_explicit(&g_par_pool.remaining, 1u, memory_order_release);
    }
    return NULL;
}

static void flecs_pool_init(void) {
    if (g_par_pool.init) return;
    memset(&g_par_pool, 0, sizeof(g_par_pool));
    pthread_mutex_init(&g_par_pool.mu, NULL);
    pthread_cond_init(&g_par_pool.cv, NULL);
    for (uint32_t i = 0u; i < FLECS_PAR_WORKERS; ++i)
        pthread_create(&g_par_pool.th[i], NULL, flecs_pool_worker, (void*)(uintptr_t)(i + 1u));
    g_par_pool.init = 1;
}

static void flecs_pool_fini(void) {
    if (!g_par_pool.init) return;
    atomic_store_explicit(&g_par_pool.stop, 1u, memory_order_seq_cst);
    pthread_mutex_lock(&g_par_pool.mu);
    pthread_cond_broadcast(&g_par_pool.cv);
    pthread_mutex_unlock(&g_par_pool.mu);
    for (uint32_t i = 0u; i < FLECS_PAR_WORKERS; ++i) pthread_join(g_par_pool.th[i], NULL);
    g_par_pool.init = 0;
}

static void flecs_pool_dispatch(FlecsParFn fn, void* ctx) {
    flecs_pool_init();
    g_par_pool.fn = fn;
    g_par_pool.ctx = ctx;
    atomic_store_explicit(&g_par_pool.remaining, FLECS_PAR_WORKERS, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_par_pool.gen, 1u, memory_order_seq_cst);
    if (atomic_load_explicit(&g_par_pool.sleeping, memory_order_seq_cst) > 0u) {
        pthread_mutex_lock(&g_par_pool.mu);
        pthread_cond_broadcast(&g_par_pool.cv);
        pthread_mutex_unlock(&g_par_pool.mu);
    }
    fn(ctx, 0u, FLECS_PAR_THREADS);
    while (atomic_load_explicit(&g_par_pool.remaining, memory_order_acquire) > 0u) {
        flecs_cpu_pause();
    }
}

typedef struct { ecs_world_t* w; ecs_query_t* q; } ParMoveCtx;
static void flecs_par_move_worker(void* arg, uint32_t tid, uint32_t nthreads) {
    ParMoveCtx* c = (ParMoveCtx*)arg;
    ecs_world_t* st = ecs_get_stage(c->w, (int32_t)tid);
    ecs_iter_t qit = ecs_query_iter(st, c->q);
    ecs_iter_t wit = ecs_worker_iter(&qit, (int32_t)tid, (int32_t)nthreads);
    while (ecs_worker_next(&wit)) {
        Pos* restrict p = ecs_field(&wit, Pos, 0);
        const Vel* restrict v = ecs_field(&wit, Vel, 1);
        for (int i = 0; i < wit.count; ++i) {
            p[i].x += v[i].x * 0.016f;
            p[i].y += v[i].y * 0.016f;
            p[i].z += v[i].z * 0.016f;
        }
    }
}

static void run_parallel_bench(const char* name, int n_entities, int warmup, int iters) {
    ecs_world_t* w = ecs_init();
    ecs_set_stage_count(w, (int32_t)FLECS_PAR_THREADS);
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    Pos* pos = malloc(sizeof(Pos) * (size_t)n_entities);
    Vel* vel = malloc(sizeof(Vel) * (size_t)n_entities);
    for (int i = 0; i < n_entities; ++i) {
        pos[i] = (Pos){ i * 0.01f, i * 0.02f, i * 0.03f };
        vel[i] = (Vel){ 1.0f, -0.5f, 0.25f };
    }
    ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = n_entities,
        .ids = { ecs_id(Pos), ecs_id(Vel) },
        .data = (void*[]){ pos, vel }
    });
    free(pos);
    free(vel);
    ecs_query_t* q = ecs_query(w, {
        .terms = { { ecs_id(Pos) }, { ecs_id(Vel), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    ParMoveCtx pctx = { w, q };
    for (int k = 0; k < warmup; ++k) flecs_pool_dispatch(flecs_par_move_worker, &pctx);
    double t0 = now_ns();
    for (int k = 0; k < iters; ++k) flecs_pool_dispatch(flecs_par_move_worker, &pctx);
    double avg = (now_ns() - t0) / (double)iters;
    double chk = 0.0;
    ecs_iter_t it = ecs_query_iter(w, q);
    while (ecs_query_next(&it)) {
        const Pos* p = ecs_field(&it, Pos, 0);
        for (int i = 0; i < it.count; ++i) chk += (double)p[i].x;
    }
    emit_bench(name, avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_10_parallel_iter_64k(void) {
    run_parallel_bench("10_parallel_iter_64k", 65536, 20, 400);
}

static void bench_11_dynamic_blobs_10k(void) {
    const int N = 10000, ITERS = 500;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Blob4);
    ECS_COMPONENT(w, Blob12);
    ECS_COMPONENT(w, Blob32);
    ECS_COMPONENT(w, Blob64);
    for (int i = 0; i < N; ++i) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Blob4, { 1.0f + i * 0.001f });
        ecs_set(w, e, Blob64, { .v = { 0.5f } });
        if ((i & 1) == 0) ecs_set(w, e, Blob12, { .v = { 1.0f, 2.0f, 3.0f } });
        if ((i & 2) == 0) ecs_set(w, e, Blob32, { .v = { 4.0f } });
    }
    ecs_query_t* q = ecs_query(w, {
        .terms = { { ecs_id(Blob4) }, { ecs_id(Blob64), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < 20; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Blob4* a = ecs_field(&it, Blob4, 0);
            const Blob64* b = ecs_field(&it, Blob64, 1);
            for (int i = 0; i < it.count; ++i) a[i].a += b[i].v[0];
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Blob4* restrict a = ecs_field(&it, Blob4, 0);
            const Blob64* restrict b = ecs_field(&it, Blob64, 1);
            for (int i = 0; i < it.count; ++i) a[i].a += b[i].v[0];
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Blob4* a = ecs_field(&it, Blob4, 0);
            for (int i = 0; i < it.count; ++i) chk += (double)a[i].a;
        }
    }
    emit_bench("11_dynamic_blobs_10k", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_12_sparse_dontfrag_10k(void) {
    const int N = 10000, ROUNDS = 21;
    double samples[21];
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    ECS_COMPONENT(w, WorldPos);
    ECS_COMPONENT(w, SparseTagData);
    ecs_add_id(w, ecs_id(SparseTagData), EcsDontFragment);
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * N);
    for (int i = 0; i < N; ++i) {
        ents[i] = ecs_new(w);
        ecs_set(w, ents[i], Pos, { i * 0.01f, 0, 0 });
        ecs_set(w, ents[i], Vel, { 1, 2, 3 });
        ecs_set(w, ents[i], WorldPos, { 0, 0, 0 });
    }
    for (int k = 0; k < 5; ++k) {
        for (int i = 0; i < N; ++i) *ecs_ensure(w, ents[i], SparseTagData) = (SparseTagData){ (uint64_t)i, 7 };
        for (int i = 0; i < N; ++i) ecs_remove(w, ents[i], SparseTagData);
    }
    uint64_t chk = 0;
    for (int k = 0; k < ROUNDS; ++k) {
        double t0 = now_ns();
        for (int i = 0; i < N; ++i) *ecs_ensure(w, ents[i], SparseTagData) = (SparseTagData){ (uint64_t)i, (uint64_t)k };
        for (int i = 0; i < N; ++i) {
            const SparseTagData* s = (const SparseTagData*)ecs_get_sparse_id(
                w, ents[i], ecs_id(SparseTagData), sizeof(SparseTagData));
            chk += s->a;
        }
        for (int i = 0; i < N; ++i) ecs_remove(w, ents[i], SparseTagData);
        samples[k] = now_ns() - t0;
    }
    emit_bench("12_sparse_dontfrag_10k", median_us(samples, ROUNDS), (double)(chk & 0xFFFF));
    free(ents);
    ecs_fini(w);
}

static inline void add_likes(ecs_world_t* w, ecs_entity_t likes, const ecs_entity_t* srcs,
                             const ecs_entity_t* tgts, int n, int nt) {
    for (int i = 0; i < n; ++i) {
        ecs_add_pair(w, srcs[i], likes, tgts[i % nt]);
        ecs_add_pair(w, srcs[i], likes, tgts[(i * 7 + 3) % nt]);
    }
}

static int check_likes(ecs_world_t* w, ecs_entity_t likes, const ecs_entity_t* srcs,
                       const ecs_entity_t* tgts, int n, int nt, int removed) {
    int sources = 0, edges = 0;
    for (int j = 0; j < nt; ++j) {
        if (ecs_is_alive(w, tgts[j]) != (j >= removed)) return -1;
    }
    for (int i = 0; i < n; ++i) {
        if (!ecs_is_alive(w, srcs[i])) return -1;
        int a = i % nt, b = (i * 7 + 3) % nt;
        int expected = (a >= removed) + (b >= removed);
        if (ecs_get_target(w, srcs[i], likes, expected) != 0) return -1;
        ecs_entity_t prev = 0;
        for (int k = 0; k < expected; ++k) {
            ecs_entity_t t = ecs_get_target(w, srcs[i], likes, k);
            if (!t || t == prev || (t != tgts[a] && t != tgts[b]) || !ecs_is_alive(w, t)) return -1;
            prev = t;
            edges++;
        }
        if (expected) sources++;
    }
    return edges == (removed ? 15000 : 20000) ? sources : -1;
}

static void bench_13_mn_relations_10k(void) {
    const int N = 10000, NT = 2000, ROUNDS = 11;
    double samples[11];
    int pre_cnt = 0, post_cnt = 0;
    /* Replay insertion alone after all 11 timed rounds to verify the original graph. */
    for (int r = 0; r <= ROUNDS; ++r) {
        ecs_world_t* w = ecs_init();
        ecs_dim(w, N + NT);
        ecs_entity_t Likes = ecs_new(w);
        ecs_add_id(w, Likes, EcsDontFragment);
        ecs_entity_t* tgts = malloc(sizeof(ecs_entity_t) * NT);
        ecs_entity_t* srcs = malloc(sizeof(ecs_entity_t) * N);
        for (int i = 0; i < NT; ++i) tgts[i] = ecs_new(w);
        for (int i = 0; i < N; ++i) srcs[i] = ecs_new(w);
        if (r == ROUNDS) {
            add_likes(w, Likes, srcs, tgts, N, NT);
            pre_cnt = check_likes(w, Likes, srcs, tgts, N, NT, 0);
            if (pre_cnt != N) {
                fprintf(stderr, "ERROR 13_mn: invalid graph before deletion\n");
                exit(1);
            }
        } else {
            uint64_t r_pre = 0;
            double t0 = now_ns();
            add_likes(w, Likes, srcs, tgts, N, NT);
            for (int i = 0; i < N; ++i) {
                if (ecs_get_target(w, srcs[i], Likes, 0) != 0) r_pre++;
            }
            for (int i = 0; i < 500; ++i) ecs_delete(w, tgts[i]);
            samples[r] = now_ns() - t0;
            post_cnt = check_likes(w, Likes, srcs, tgts, N, NT, 500);
            if (r_pre != (uint64_t)N || post_cnt != 9290) {
                fprintf(stderr, "ERROR 13_mn: invalid graph in round %d\n", r);
                exit(1);
            }
        }
        free(tgts);
        free(srcs);
        ecs_fini(w);
    }
    emit_bench("13_mn_relations_10k", median_us(samples, ROUNDS), (double)(pre_cnt + post_cnt));
}

static void bench_14_deep_12lvl_dfs_10k(void) {
    const int ITERS = 100;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, WorldPos);
    ecs_entity_t* all = malloc(sizeof(ecs_entity_t) * 10000);
    int created = 0;
    for (int ch = 0; ch < 833; ++ch) {
        ecs_entity_t par = 0;
        for (int lv = 0; lv < 12; ++lv) {
            ecs_entity_t e = par ? ecs_new_w_parent(w, par, NULL) : ecs_new(w);
            ecs_set(w, e, Pos, { 1.0f, 0.25f, -0.1f });
            ecs_set(w, e, WorldPos, { 0, 0, 0 });
            all[created++] = e;
            par = e;
        }
    }
    while (created < 10000) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Pos, { 1.0f, 0.25f, -0.1f });
        ecs_set(w, e, WorldPos, { 0, 0, 0 });
        all[created++] = e;
    }
    for (int k = 0; k < 100; ++k) {
        ecs_set(w, all[k * 12 + 6], EcsParent, { all[((k + 1) % 833) * 12 + 1] });
    }
    ecs_query_t* q = ecs_query(w, {
        .terms = {
            { .id = ecs_id(Pos), .inout = EcsIn },
            { .id = ecs_id(WorldPos), .inout = EcsOut },
            { .id = ecs_id(EcsParent), .inout = EcsIn, .oper = EcsOptional }
        },
        .group_by = EcsParentDepth,
        .flags = EcsQueryGroupByOrdered,
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < 5; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Pos* restrict p = ecs_field(&it, Pos, 0);
            WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
            const EcsParent* restrict par = ecs_field(&it, EcsParent, 2);
            if (!par) {
                for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
            } else {
                ecs_entity_t last_pe = 0;
                float px = 0.0f, py = 0.0f, pz = 0.0f;
                for (int i = 0; i < it.count; ++i) {
                    ecs_entity_t pe = par[i].value;
                    if (pe != last_pe) {
                        const WorldPos* pwp = ecs_get(w, pe, WorldPos);
                        px = pwp->x; py = pwp->y; pz = pwp->z;
                        last_pe = pe;
                    }
                    wp[i] = (WorldPos){ px + p[i].x, py + p[i].y, pz + p[i].z };
                }
            }
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Pos* restrict p = ecs_field(&it, Pos, 0);
            WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
            const EcsParent* restrict par = ecs_field(&it, EcsParent, 2);
            if (!par) {
                for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
            } else {
                ecs_entity_t last_pe = 0;
                float px = 0.0f, py = 0.0f, pz = 0.0f;
                for (int i = 0; i < it.count; ++i) {
                    ecs_entity_t pe = par[i].value;
                    if (pe != last_pe) {
                        const WorldPos* pwp = ecs_get(w, pe, WorldPos);
                        px = pwp->x; py = pwp->y; pz = pwp->z;
                        last_pe = pe;
                    }
                    wp[i] = (WorldPos){ px + p[i].x, py + p[i].y, pz + p[i].z };
                }
            }
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    ecs_iter_t it = ecs_query_iter(w, q);
    while (ecs_query_next(&it)) {
        WorldPos* wp = ecs_field(&it, WorldPos, 1);
        for (int i = 0; i < it.count; ++i) chk += (double)wp[i].x;
    }
    emit_bench("14_deep_12lvl_dfs_10k", avg / 1e3, chk);
    free(all);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_15_scale_iter_100k(void) {
    const int N = 100000, WARMUP = 20, ITERS = 300;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    Pos* pos = malloc(sizeof(Pos) * N);
    Vel* vel = malloc(sizeof(Vel) * N);
    for (int i = 0; i < N; ++i) {
        pos[i] = (Pos){ i * 0.01f, i * 0.02f, i * 0.03f };
        vel[i] = (Vel){ 1.0f, -0.5f, 0.25f };
    }
    ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = N,
        .ids = { ecs_id(Pos), ecs_id(Vel) },
        .data = (void*[]){ pos, vel }
    });
    free(pos);
    free(vel);
    ecs_query_t* q = ecs_query(w, {
        .terms = { { ecs_id(Pos) }, { ecs_id(Vel), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    for (int k = 0; k < WARMUP; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* p = ecs_field(&it, Pos, 0);
            const Vel* v = ecs_field(&it, Vel, 1);
            for (int i = 0; i < it.count; ++i) {
                p[i].x += v[i].x * 0.016f;
                p[i].y += v[i].y * 0.016f;
                p[i].z += v[i].z * 0.016f;
            }
        }
    }
    double t0 = now_ns();
    for (int k = 0; k < ITERS; ++k) {
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            Pos* restrict p = ecs_field(&it, Pos, 0);
            const Vel* restrict v = ecs_field(&it, Vel, 1);
            for (int i = 0; i < it.count; ++i) {
                p[i].x += v[i].x * 0.016f;
                p[i].y += v[i].y * 0.016f;
                p[i].z += v[i].z * 0.016f;
            }
        }
    }
    double avg = (now_ns() - t0) / (double)ITERS;
    double chk = 0.0;
    ecs_iter_t it = ecs_query_iter(w, q);
    while (ecs_query_next(&it)) {
        const Pos* p = ecs_field(&it, Pos, 0);
        for (int i = 0; i < it.count; ++i) chk += (double)p[i].x;
    }
    emit_bench("15_scale_iter_100k", avg / 1e3, chk);
    ecs_query_fini(q);
    ecs_fini(w);
}

static void bench_16_scale_parallel_250k(void) {
    run_parallel_bench("16_scale_parallel_250k", 250000, 10, 150);
}

static void bench_17_sparse_changed_uniform_1pct(void) {
    run_sparse_changed_bench("17_sparse_changed_uniform_1pct", 1);
}

static void bench_18_churn_spawn_despawn_50k(void) {
    const int N = 50000, ROUNDS = 11;
    double samples[11];
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * N);
    double chk = 0.0;
    for (int r = 0; r < ROUNDS; ++r) {
        ecs_world_t* w = ecs_init();
        ECS_COMPONENT(w, Pos);
        ECS_COMPONENT(w, Vel);
        ecs_dim(w, N);
        ecs_table_t* tbl = ecs_table_add_id(w, ecs_table_add_id(w, NULL, ecs_id(Pos)), ecs_id(Vel));
        ecs_query_t* q = ecs_query(w, {
            .terms = { { ecs_id(Pos), .inout = EcsIn }, { ecs_id(Vel), .inout = EcsIn } },
            .cache_kind = EcsQueryCacheAuto
        });
        double t0 = now_ns();
        for (int i = 0; i < N; ++i) {
            ecs_entity_t e = ecs_new_w_table(w, tbl);
            *ecs_get_mut(w, e, Pos) = (Pos){ i * 0.01f, 0.0f, 0.0f };
            *ecs_get_mut(w, e, Vel) = (Vel){ 1.0f, -0.5f, 0.25f };
            ents[i] = e;
        }
        for (int i = 0; i < N; i += 2) {
            ecs_delete(w, ents[i]);
        }
        for (int j = 0; j < N / 2; ++j) {
            ecs_entity_t e = ecs_new_w_table(w, tbl);
            *ecs_get_mut(w, e, Pos) = (Pos){ (float)(N + j) * 0.01f, 0.0f, 0.0f };
            *ecs_get_mut(w, e, Vel) = (Vel){ 1.0f, -0.5f, 0.25f };
            ents[j * 2] = e;
        }
        double round_chk = 0.0;
        int alive = 0;
        ecs_iter_t it = ecs_query_iter(w, q);
        while (ecs_query_next(&it)) {
            const Pos* p = ecs_field(&it, Pos, 0);
            for (int i = 0; i < it.count; ++i) round_chk += (double)p[i].x;
            alive += it.count;
        }
        samples[r] = now_ns() - t0;
        if (alive != N) {
            fprintf(stderr, "ERROR 18_churn: expected %d alive, got %d\n", N, alive);
            exit(1);
        }
        chk = round_chk;
        ecs_query_fini(q);
        ecs_fini(w);
    }
    free(ents);
    emit_bench("18_churn_spawn_despawn_50k", median_us(samples, ROUNDS), chk);
}

static void bench_19_mixed_frame_sim_50k(void) {
    const int N_MOVE = 30000, N_SENS = 10000;
    const int WARMUP = 4, FRAMES = 100;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    ECS_COMPONENT(w, WorldPos);
    ECS_COMPONENT(w, DataVal);
    ecs_entity_t HierTag = ecs_new(w);
    ecs_entity_t SensorTag = ecs_new(w);

    /* Group A: 30,000 moving entities (first 1,000 start with DataVal) */
    ecs_entity_t* moving = malloc(sizeof(ecs_entity_t) * N_MOVE);
    for (int i = 0; i < N_MOVE; ++i) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Pos, { i * 0.01f, i * 0.02f, i * 0.03f });
        ecs_set(w, e, Vel, { 1.0f, -0.5f, 0.25f });
        if (i < 1000) ecs_set(w, e, DataVal, { 1.0f });
        moving[i] = e;
    }

    /* Group B: 10,000 4-level hierarchical entities (125 -> 625 -> 3125 -> 6125) */
    ecs_entity_t d0[125], d1[625], d2[3125];
    for (int i = 0; i < 125; ++i) {
        d0[i] = ecs_new(w);
        ecs_set(w, d0[i], Pos, { 1.0f, 0.5f, -0.25f });
        ecs_set(w, d0[i], WorldPos, { 0, 0, 0 });
        ecs_add_id(w, d0[i], HierTag);
    }
    int idx1 = 0;
    for (int i = 0; i < 125; ++i)
        for (int c = 0; c < 5; ++c) {
            d1[idx1] = ecs_new_w_parent(w, d0[i], NULL);
            ecs_set(w, d1[idx1], Pos, { 0.2f * c, 0.1f, 0.3f });
            ecs_set(w, d1[idx1], WorldPos, { 0, 0, 0 });
            ecs_add_id(w, d1[idx1], HierTag);
            idx1++;
        }
    int idx2 = 0;
    for (int i = 0; i < 625; ++i)
        for (int c = 0; c < 5; ++c) {
            d2[idx2] = ecs_new_w_parent(w, d1[i], NULL);
            ecs_set(w, d2[idx2], Pos, { 0.1f * c, 0.2f, -0.1f });
            ecs_set(w, d2[idx2], WorldPos, { 0, 0, 0 });
            ecs_add_id(w, d2[idx2], HierTag);
            idx2++;
        }
    int c3 = 0;
    for (int i = 0; i < 3125 && c3 < 6125; ++i)
        for (int c = 0; c < 2 && c3 < 6125; ++c) {
            ecs_entity_t e = ecs_new_w_parent(w, d2[i], NULL);
            ecs_set(w, e, Pos, { 0.05f, 0.05f, 0.05f });
            ecs_set(w, e, WorldPos, { 0, 0, 0 });
            ecs_add_id(w, e, HierTag);
            c3++;
        }

    /* Group C: 10,000 sparse-monitored sensor entities */
    ecs_entity_t* sensors = malloc(sizeof(ecs_entity_t) * N_SENS);
    for (int i = 0; i < N_SENS; ++i) {
        ecs_entity_t e = ecs_new(w);
        ecs_set(w, e, Pos, { i * 0.01f, i * 0.02f, i * 0.03f });
        ecs_set(w, e, WorldPos, { 0, 0, 0 });
        ecs_add_id(w, e, SensorTag);
        sensors[i] = e;
    }

    ecs_query_t* q_move = ecs_query(w, {
        .terms = { { ecs_id(Pos) }, { ecs_id(Vel), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q_hier = ecs_query(w, {
        .terms = {
            { .id = ecs_id(Pos), .inout = EcsIn },
            { .id = ecs_id(WorldPos), .inout = EcsOut },
            { .id = ecs_id(EcsParent), .inout = EcsIn, .oper = EcsOptional },
            { .id = HierTag, .inout = EcsInOutNone }
        },
        .group_by = EcsParentDepth,
        .flags = EcsQueryGroupByOrdered,
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q_sens = ecs_query(w, {
        .terms = {
            { ecs_id(Pos), .inout = EcsIn },
            { ecs_id(WorldPos), .inout = EcsOut },
            { SensorTag, .inout = EcsInOutNone }
        },
        .flags = EcsQueryDetectChanges,
        .cache_kind = EcsQueryCacheAuto
    });

    /* Initial sensor sync so all 10k start with WorldPos == Pos */
    {
        ecs_iter_t it = ecs_query_iter(w, q_sens);
        while (ecs_query_next(&it)) {
            const Pos* p = ecs_field(&it, Pos, 0);
            WorldPos* wp = ecs_field(&it, WorldPos, 1);
            for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
        }
    }

    ecs_set_stage_count(w, 1);
    ecs_world_t* stage = ecs_get_stage(w, 0);

    double sensor_sink = 0.0;
    double t0 = 0.0;
    for (int f = 0; f < WARMUP + FRAMES; ++f) {
        if (f == WARMUP) t0 = now_ns();

        /* Phase 1: Integrate 30k moving entities */
        {
            ecs_iter_t it = ecs_query_iter(w, q_move);
            while (ecs_query_next(&it)) {
                Pos* p = ecs_field(&it, Pos, 0);
                const Vel* v = ecs_field(&it, Vel, 1);
                for (int i = 0; i < it.count; ++i) {
                    p[i].x += v[i].x * 0.016f;
                    p[i].y += v[i].y * 0.016f;
                    p[i].z += v[i].z * 0.016f;
                }
            }
        }

        /* Phase 2: Propagate 4-level hierarchy (10k) */
        {
            ecs_iter_t it = ecs_query_iter(w, q_hier);
            while (ecs_query_next(&it)) {
                const Pos* restrict p = ecs_field(&it, Pos, 0);
                WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
                const EcsParent* restrict par = ecs_field(&it, EcsParent, 2);
                if (!par) {
                    for (int i = 0; i < it.count; ++i) wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
                } else {
                    ecs_entity_t last_pe = 0;
                    float px = 0.0f, py = 0.0f, pz = 0.0f;
                    for (int i = 0; i < it.count; ++i) {
                        ecs_entity_t pe = par[i].value;
                        if (pe != last_pe) {
                            const WorldPos* pwp = ecs_get(w, pe, WorldPos);
                            px = pwp->x; py = pwp->y; pz = pwp->z;
                            last_pe = pe;
                        }
                        wp[i] = (WorldPos){ px + p[i].x, py + p[i].y, pz + p[i].z };
                    }
                }
            }
        }

        /* Phase 3: Mutate 1% rotating sensors (100 of 10k) + sparse changed read */
        {
            int base = (f % 100) * 100;
            float val = (float)(f + 1) * 0.01f;
            for (int j = 0; j < 100; ++j) {
                ecs_set(w, sensors[base + j], Pos, { val, 1.0f, 2.0f });
            }
            ecs_iter_t it = ecs_query_iter(w, q_sens);
            while (ecs_query_next(&it)) {
                if (!ecs_iter_changed(&it)) { ecs_iter_skip(&it); continue; }
                const Pos* restrict p = ecs_field(&it, Pos, 0);
                WorldPos* restrict wp = ecs_field(&it, WorldPos, 1);
                float local_sum = 0.0f;
                for (int i = 0; i < it.count; ++i) {
                    wp[i] = (WorldPos){ p[i].x, p[i].y, p[i].z };
                    local_sum += wp[i].x;
                }
                sensor_sink += (double)local_sum;
            }
        }

        /* Phase 4: Push & flush 2,000 deferred structural commands on 2,000 distinct entities */
        {
            ecs_readonly_begin(w, false);
            if ((f & 1) == 0) {
                for (int i = 0; i < 1000; ++i) ecs_remove(stage, moving[i], DataVal);
                for (int i = 1000; i < 2000; ++i) ecs_add(stage, moving[i], DataVal);
            } else {
                for (int i = 0; i < 1000; ++i) ecs_add(stage, moving[i], DataVal);
                for (int i = 1000; i < 2000; ++i) ecs_remove(stage, moving[i], DataVal);
            }
            ecs_readonly_end(w);
        }
    }
    double avg = (now_ns() - t0) / (double)FRAMES;
    if (sensor_sink <= 0.0) {
        fprintf(stderr, "ERROR 19_mixed: sensor_sink=%.6f\n", sensor_sink);
        exit(1);
    }

    double chk = 0.0;
    {
        ecs_iter_t it = ecs_query_iter(w, q_move);
        while (ecs_query_next(&it)) {
            const Pos* p = ecs_field(&it, Pos, 0);
            for (int i = 0; i < it.count; ++i) chk += (double)p[i].x;
        }
    }
    {
        ecs_iter_t it = ecs_query_iter(w, q_hier);
        while (ecs_query_next(&it)) {
            const WorldPos* wp = ecs_field(&it, WorldPos, 1);
            for (int i = 0; i < it.count; ++i) chk += (double)wp[i].x;
        }
    }
    for (int i = 0; i < N_SENS; ++i) chk += (double)ecs_get(w, sensors[i], WorldPos)->x;
    {
        ecs_query_t* q_dv = ecs_query(w, { .terms = { { ecs_id(DataVal), .inout = EcsIn } } });
        ecs_iter_t it = ecs_query_iter(w, q_dv);
        int dv_cnt = 0;
        while (ecs_query_next(&it)) dv_cnt += it.count;
        chk += (double)dv_cnt;
        ecs_query_fini(q_dv);
    }

    emit_bench("19_mixed_frame_sim_50k", avg / 1e3, chk);
    free(moving);
    free(sensors);
    ecs_query_fini(q_move);
    ecs_query_fini(q_hier);
    ecs_query_fini(q_sens);
    ecs_fini(w);
}

static void bench_21_complex_entity_24comp_hot_cold_50k(void) {
    const int N = 50000;
    const int WARMUP = 10;
    const int FRAMES = 100;
    ecs_world_t* w = ecs_init();

    /* 6 Hot components (76 B) */
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, Vel);
    ECS_COMPONENT(w, WorldPos);
    ECS_COMPONENT(w, RotQuat);
    ECS_COMPONENT(w, Scale);
    ECS_COMPONENT(w, AabbExt);
    /* 4 Medium gameplay components (32 B) */
    ECS_COMPONENT(w, Health);
    ECS_COMPONENT(w, Stamina);
    ECS_COMPONENT(w, Cooldown);
    ECS_COMPONENT(w, AiState);
    /* 14 Cold components (304 B) */
    ECS_COMPONENT(w, Inventory);
    ECS_COMPONENT(w, QuestFlags);
    ECS_COMPONENT(w, LootTable);
    ECS_COMPONENT(w, DialogueRef);
    ECS_COMPONENT(w, AudioMeta);
    ECS_COMPONENT(w, NetSync);
    ECS_COMPONENT(w, DebugTag);
    ECS_COMPONENT(w, Faction);
    ECS_COMPONENT(w, Crafting);
    ECS_COMPONENT(w, Equipment);
    ECS_COMPONENT(w, StatusFx);
    ECS_COMPONENT(w, PathCache);
    ECS_COMPONENT(w, AnimMeta);
    ECS_COMPONENT(w, SaveMeta);

    Pos* pos = calloc((size_t)N, sizeof(Pos));
    Vel* vel = calloc((size_t)N, sizeof(Vel));
    WorldPos* wp = calloc((size_t)N, sizeof(WorldPos));
    RotQuat* rq = calloc((size_t)N, sizeof(RotQuat));
    Scale* sc = calloc((size_t)N, sizeof(Scale));
    AabbExt* aabb = calloc((size_t)N, sizeof(AabbExt));
    Health* hp = calloc((size_t)N, sizeof(Health));
    Stamina* stam = calloc((size_t)N, sizeof(Stamina));
    Cooldown* cd = calloc((size_t)N, sizeof(Cooldown));
    AiState* ai = calloc((size_t)N, sizeof(AiState));
    Inventory* inv = calloc((size_t)N, sizeof(Inventory));
    QuestFlags* qf = calloc((size_t)N, sizeof(QuestFlags));
    LootTable* lt = calloc((size_t)N, sizeof(LootTable));
    DialogueRef* dr = calloc((size_t)N, sizeof(DialogueRef));
    AudioMeta* am = calloc((size_t)N, sizeof(AudioMeta));
    NetSync* ns = calloc((size_t)N, sizeof(NetSync));
    DebugTag* dt_c = calloc((size_t)N, sizeof(DebugTag));
    Faction* fac = calloc((size_t)N, sizeof(Faction));
    Crafting* cr = calloc((size_t)N, sizeof(Crafting));
    Equipment* eq = calloc((size_t)N, sizeof(Equipment));
    StatusFx* sfx = calloc((size_t)N, sizeof(StatusFx));
    PathCache* pc = calloc((size_t)N, sizeof(PathCache));
    AnimMeta* anm = calloc((size_t)N, sizeof(AnimMeta));
    SaveMeta* sm = calloc((size_t)N, sizeof(SaveMeta));

    for (int i = 0; i < N; ++i) {
        pos[i] = (Pos){ (float)i * 0.01f, (float)i * 0.02f, (float)i * 0.03f };
        vel[i] = (Vel){ 1.0f, -0.5f, 0.25f };
        wp[i] = (WorldPos){ 0.0f, 0.0f, 0.0f };
        rq[i] = (RotQuat){ 0.0f, 0.0f, 0.0f, 1.0f };
        sc[i] = (Scale){ 1.0f, 1.0f, 1.0f };
        aabb[i] = (AabbExt){ 0.5f + (float)(i & 7) * 0.25f, 1.0f, 0.5f };

        hp[i] = (Health){ 100.0f + (float)(i & 31) * 0.5f, 200.0f };
        stam[i] = (Stamina){ 50.0f + (float)(i & 15) * 0.25f, 100.0f };
        cd[i] = (Cooldown){ 0.0f, 2.0f };
        ai[i] = (AiState){ (uint32_t)(i & 3), (uint32_t)i };

        inv[i].slots[0] = (float)(i & 63) * 0.5f;
        qf[i].bits[0] = (uint64_t)(i + 1);
        lt[i].weights[0] = 1.0f;
        dr[i].a = (uint64_t)(i + 1);
        am[i].v[0] = 1.0f;
        ns[i].a = (uint64_t)(i + 1);
        dt_c[i].a = (uint64_t)(i + 1);
        fac[i].v[0] = (uint32_t)(i & 7) + 1u;
        cr[i].v[0] = (uint32_t)(i & 15) + 1u;
        eq[i].v[0] = (uint32_t)(i & 31) + 1u;
        sfx[i].v[0] = 1.0f;
        pc[i].v[0] = 1.0f;
        anm[i].v[0] = 1.0f;
        sm[i].a = (uint64_t)(i + 1);
    }

    ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = N,
        .ids = {
            ecs_id(Pos), ecs_id(Vel), ecs_id(WorldPos), ecs_id(RotQuat), ecs_id(Scale), ecs_id(AabbExt),
            ecs_id(Health), ecs_id(Stamina), ecs_id(Cooldown), ecs_id(AiState),
            ecs_id(Inventory), ecs_id(QuestFlags), ecs_id(LootTable), ecs_id(DialogueRef),
            ecs_id(AudioMeta), ecs_id(NetSync), ecs_id(DebugTag), ecs_id(Faction),
            ecs_id(Crafting), ecs_id(Equipment), ecs_id(StatusFx), ecs_id(PathCache),
            ecs_id(AnimMeta), ecs_id(SaveMeta)
        },
        .data = (void*[]){
            pos, vel, wp, rq, sc, aabb,
            hp, stam, cd, ai,
            inv, qf, lt, dr, am, ns, dt_c, fac, cr, eq, sfx, pc, anm, sm
        }
    });

    free(pos); free(vel); free(wp); free(rq); free(sc); free(aabb);
    free(hp); free(stam); free(cd); free(ai);
    free(inv); free(qf); free(lt); free(dr); free(am); free(ns);
    free(dt_c); free(fac); free(cr); free(eq); free(sfx); free(pc); free(anm); free(sm);

    ecs_query_t* q_hot = ecs_query(w, {
        .terms = {
            { ecs_id(Pos) },
            { ecs_id(Vel), .inout = EcsIn },
            { ecs_id(WorldPos), .inout = EcsOut },
            { ecs_id(AabbExt), .inout = EcsIn }
        },
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q_med = ecs_query(w, {
        .terms = {
            { ecs_id(Health) },
            { ecs_id(Stamina), .inout = EcsIn }
        },
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q_cold = ecs_query(w, {
        .terms = { { ecs_id(Inventory) } },
        .cache_kind = EcsQueryCacheAuto
    });

    double t0 = 0.0;
    for (int f = 0; f < WARMUP + FRAMES; ++f) {
        if (f == WARMUP) t0 = now_ns();

        /* (a) 100% hot spatial/kinematic update across all 50,000 entities */
        {
            ecs_iter_t it = ecs_query_iter(w, q_hot);
            while (ecs_query_next(&it)) {
                Pos* restrict p = ecs_field(&it, Pos, 0);
                const Vel* restrict v = ecs_field(&it, Vel, 1);
                WorldPos* restrict wpos = ecs_field(&it, WorldPos, 2);
                const AabbExt* restrict ext = ecs_field(&it, AabbExt, 3);
                for (int i = 0; i < it.count; ++i) {
                    p[i].x += v[i].x * 0.016f;
                    p[i].y += v[i].y * 0.016f;
                    p[i].z += v[i].z * 0.016f;
                    wpos[i].x = p[i].x + ext[i].x * 0.5f;
                    wpos[i].y = p[i].y + ext[i].y * 0.5f;
                    wpos[i].z = p[i].z + ext[i].z * 0.5f;
                }
            }
        }

        /* (b) 10% medium gameplay update (every 10th entity) */
        {
            int base = 0;
            ecs_iter_t it = ecs_query_iter(w, q_med);
            while (ecs_query_next(&it)) {
                Health* h = ecs_field(&it, Health, 0);
                const Stamina* s = ecs_field(&it, Stamina, 1);
                int rem = base % 10;
                int start = (rem == 0) ? 0 : (10 - rem);
                for (int i = start; i < it.count; i += 10) {
                    h[i].cur += s[i].cur * 0.001f;
                }
                base += it.count;
            }
        }

        /* (c) 0.5% cold update (every 200th entity) */
        {
            int base = 0;
            ecs_iter_t it = ecs_query_iter(w, q_cold);
            while (ecs_query_next(&it)) {
                Inventory* in = ecs_field(&it, Inventory, 0);
                int rem = base % 200;
                int start = (rem == 0) ? 0 : (200 - rem);
                for (int i = start; i < it.count; i += 200) {
                    in[i].slots[0] += 1.0f;
                }
                base += it.count;
            }
        }
    }
    double avg = (now_ns() - t0) / (double)FRAMES;

    double chk = 0.0;
    int cnt_hot = 0, cnt_med = 0, cnt_cold = 0;
    {
        ecs_iter_t it = ecs_query_iter(w, q_hot);
        while (ecs_query_next(&it)) {
            const WorldPos* wpos = ecs_field(&it, WorldPos, 2);
            for (int i = 0; i < it.count; ++i) chk += (double)wpos[i].x;
            cnt_hot += it.count;
        }
    }
    {
        ecs_iter_t it = ecs_query_iter(w, q_med);
        while (ecs_query_next(&it)) {
            const Health* h = ecs_field(&it, Health, 0);
            for (int i = 0; i < it.count; ++i) chk += (double)h[i].cur;
            cnt_med += it.count;
        }
    }
    {
        ecs_iter_t it = ecs_query_iter(w, q_cold);
        while (ecs_query_next(&it)) {
            const Inventory* in = ecs_field(&it, Inventory, 0);
            for (int i = 0; i < it.count; ++i) chk += (double)in[i].slots[0];
            cnt_cold += it.count;
        }
    }
    if (cnt_hot != N || cnt_med != N || cnt_cold != N) {
        fprintf(stderr, "ERROR 21_complex: counts %d/%d/%d != %d\n", cnt_hot, cnt_med, cnt_cold, N);
        exit(1);
    }

    emit_bench("21_complex_entity_24comp_hot_cold_50k", avg / 1e3, chk);
    ecs_query_fini(q_hot);
    ecs_query_fini(q_med);
    ecs_query_fini(q_cold);
    ecs_fini(w);
}

/* =========================================================================
 * Benchmark 22: Incremental Spatial Broadphase + 2,000 Overlap Queries (50k)
 * ========================================================================= */
typedef struct { float x, y, z; } HalfExtent;
typedef struct { uint32_t slot; } SpatialSlot;
typedef struct { uint8_t dirty; } DirtyMark;

#define SP_N_ENTS     50000
#define SP_N_QUERIES  2000
#define SP_HASH_BITS  17
#define SP_HASH_SIZE  (1u << SP_HASH_BITS)
#define SP_HASH_MASK  (SP_HASH_SIZE - 1u)
#define SP_CELL_SIZE  4.0f
#define SP_INV_CELL   0.25f
#define SP_FAT_MARGIN 0.15f
#define SP_MAX_NODES  (SP_N_ENTS * 8)

typedef struct {
    float min_x, min_y, min_z;
    float max_x, max_y, max_z;
    uint32_t user_id;
    uint32_t stamp;
} SpTightEntry;
_Static_assert(sizeof(SpTightEntry) == 32, "SpTightEntry fits half cache line");

typedef struct {
    float fat_min_x, fat_min_y, fat_min_z;
    float fat_max_x, fat_max_y, fat_max_z;
    int32_t cmin_x, cmin_y, cmin_z;
    int32_t cmax_x, cmax_y, cmax_z;
} SpFatEntry;

typedef struct {
    SpTightEntry* tight;
    SpFatEntry* fat;
    uint32_t cur_stamp;
    int32_t* bucket_head;
    uint32_t* node_slot;
    int32_t* node_next;
    int32_t node_count;
    int32_t free_head;
} FlecsSpatialGrid;

static inline int32_t sp_cell_coord(float v) {
    return (int32_t)floorf(v * SP_INV_CELL);
}

static inline uint32_t sp_cell_hash(int32_t cx, int32_t cy, int32_t cz) {
    uint32_t h = ((uint32_t)cx * 73856093u) ^ ((uint32_t)cy * 19349663u) ^ ((uint32_t)cz * 83492791u);
    return (h ^ (h >> 16)) & SP_HASH_MASK;
}

static void sp_grid_init(FlecsSpatialGrid* g, int n) {
    g->tight = calloc((size_t)n, sizeof(SpTightEntry));
    g->fat = calloc((size_t)n, sizeof(SpFatEntry));
    g->cur_stamp = 0u;
    g->bucket_head = malloc(sizeof(int32_t) * SP_HASH_SIZE);
    for (uint32_t i = 0; i < SP_HASH_SIZE; ++i) g->bucket_head[i] = -1;
    g->node_slot = malloc(sizeof(uint32_t) * SP_MAX_NODES);
    g->node_next = malloc(sizeof(int32_t) * SP_MAX_NODES);
    g->node_count = 0;
    g->free_head = -1;
}

static void sp_grid_fini(FlecsSpatialGrid* g) {
    free(g->tight);
    free(g->fat);
    free(g->bucket_head);
    free(g->node_slot);
    free(g->node_next);
}

static inline int32_t sp_alloc_node(FlecsSpatialGrid* g) {
    if (g->free_head >= 0) {
        int32_t idx = g->free_head;
        g->free_head = g->node_next[idx];
        return idx;
    }
    return g->node_count++;
}

static inline void sp_insert_cells(FlecsSpatialGrid* g, uint32_t s,
                                   int32_t x0, int32_t y0, int32_t z0,
                                   int32_t x1, int32_t y1, int32_t z1) {
    SpFatEntry* f = &g->fat[s];
    f->cmin_x = x0; f->cmin_y = y0; f->cmin_z = z0;
    f->cmax_x = x1; f->cmax_y = y1; f->cmax_z = z1;
    for (int32_t cz = z0; cz <= z1; ++cz) {
        for (int32_t cy = y0; cy <= y1; ++cy) {
            for (int32_t cx = x0; cx <= x1; ++cx) {
                uint32_t b = sp_cell_hash(cx, cy, cz);
                int32_t nidx = sp_alloc_node(g);
                g->node_slot[nidx] = s;
                g->node_next[nidx] = g->bucket_head[b];
                g->bucket_head[b] = nidx;
            }
        }
    }
}

static inline void sp_remove_cells(FlecsSpatialGrid* g, uint32_t s) {
    const SpFatEntry* f = &g->fat[s];
    int32_t x0 = f->cmin_x, y0 = f->cmin_y, z0 = f->cmin_z;
    int32_t x1 = f->cmax_x, y1 = f->cmax_y, z1 = f->cmax_z;
    for (int32_t cz = z0; cz <= z1; ++cz) {
        for (int32_t cy = y0; cy <= y1; ++cy) {
            for (int32_t cx = x0; cx <= x1; ++cx) {
                uint32_t b = sp_cell_hash(cx, cy, cz);
                int32_t prev = -1;
                int32_t cur = g->bucket_head[b];
                while (cur >= 0) {
                    if (g->node_slot[cur] == s) {
                        int32_t nxt = g->node_next[cur];
                        if (prev < 0) g->bucket_head[b] = nxt;
                        else g->node_next[prev] = nxt;
                        g->node_next[cur] = g->free_head;
                        g->free_head = cur;
                        break;
                    }
                    prev = cur;
                    cur = g->node_next[cur];
                }
            }
        }
    }
}

static void sp_grid_insert(FlecsSpatialGrid* g, uint32_t s, uint32_t uid, Pos p, HalfExtent he) {
    float minx = p.x - he.x, maxx = p.x + he.x;
    float miny = p.y - he.y, maxy = p.y + he.y;
    float minz = p.z - he.z, maxz = p.z + he.z;
    float px = (maxx - minx) * SP_FAT_MARGIN + 1e-4f;
    float py = (maxy - miny) * SP_FAT_MARGIN + 1e-4f;
    float pz = (maxz - minz) * SP_FAT_MARGIN + 1e-4f;
    g->tight[s] = (SpTightEntry){ minx, miny, minz, maxx, maxy, maxz, uid, 0u };
    SpFatEntry* f = &g->fat[s];
    f->fat_min_x = minx - px; f->fat_min_y = miny - py; f->fat_min_z = minz - pz;
    f->fat_max_x = maxx + px; f->fat_max_y = maxy + py; f->fat_max_z = maxz + pz;
    sp_insert_cells(g, s,
                    sp_cell_coord(f->fat_min_x), sp_cell_coord(f->fat_min_y), sp_cell_coord(f->fat_min_z),
                    sp_cell_coord(f->fat_max_x), sp_cell_coord(f->fat_max_y), sp_cell_coord(f->fat_max_z));
}

static inline void sp_grid_update(FlecsSpatialGrid* g, uint32_t s, Pos p, HalfExtent he) {
    float minx = p.x - he.x, maxx = p.x + he.x;
    float miny = p.y - he.y, maxy = p.y + he.y;
    float minz = p.z - he.z, maxz = p.z + he.z;
    SpTightEntry* t = &g->tight[s];
    SpFatEntry* f = &g->fat[s];
    if (minx >= f->fat_min_x && maxx <= f->fat_max_x &&
        miny >= f->fat_min_y && maxy <= f->fat_max_y &&
        minz >= f->fat_min_z && maxz <= f->fat_max_z) {
        t->min_x = minx; t->min_y = miny; t->min_z = minz;
        t->max_x = maxx; t->max_y = maxy; t->max_z = maxz;
        return;
    }
    float dx = ((minx + maxx) - (t->min_x + t->max_x)) * 0.5f;
    float dy = ((miny + maxy) - (t->min_y + t->max_y)) * 0.5f;
    float dz = ((minz + maxz) - (t->min_z + t->max_z)) * 0.5f;
    t->min_x = minx; t->min_y = miny; t->min_z = minz;
    t->max_x = maxx; t->max_y = maxy; t->max_z = maxz;
    sp_remove_cells(g, s);
    float px = (maxx - minx) * SP_FAT_MARGIN + 1e-4f;
    float py = (maxy - miny) * SP_FAT_MARGIN + 1e-4f;
    float pz = (maxz - minz) * SP_FAT_MARGIN + 1e-4f;
    float vx = fabsf(dx) * 2.0f; if (vx > SP_CELL_SIZE) vx = SP_CELL_SIZE;
    float vy = fabsf(dy) * 2.0f; if (vy > SP_CELL_SIZE) vy = SP_CELL_SIZE;
    float vz = fabsf(dz) * 2.0f; if (vz > SP_CELL_SIZE) vz = SP_CELL_SIZE;
    f->fat_min_x = minx - px - (dx < 0.0f ? vx : 0.0f);
    f->fat_max_x = maxx + px + (dx > 0.0f ? vx : 0.0f);
    f->fat_min_y = miny - py - (dy < 0.0f ? vy : 0.0f);
    f->fat_max_y = maxy + py + (dy > 0.0f ? vy : 0.0f);
    f->fat_min_z = minz - pz - (dz < 0.0f ? vz : 0.0f);
    f->fat_max_z = maxz + pz + (dz > 0.0f ? vz : 0.0f);
    sp_insert_cells(g, s,
                    sp_cell_coord(f->fat_min_x), sp_cell_coord(f->fat_min_y), sp_cell_coord(f->fat_min_z),
                    sp_cell_coord(f->fat_max_x), sp_cell_coord(f->fat_max_y), sp_cell_coord(f->fat_max_z));
}

static inline uint32_t sp_grid_query_aabb(
    FlecsSpatialGrid* g,
    float minx, float miny, float minz,
    float maxx, float maxy, float maxz,
    uint32_t* out_ids, uint32_t max_out
) {
    uint32_t st = ++g->cur_stamp;
    int32_t x0 = sp_cell_coord(minx), y0 = sp_cell_coord(miny), z0 = sp_cell_coord(minz);
    int32_t x1 = sp_cell_coord(maxx), y1 = sp_cell_coord(maxy), z1 = sp_cell_coord(maxz);
    uint32_t cnt = 0;
    SpTightEntry* tight = g->tight;
    for (int32_t cz = z0; cz <= z1; ++cz) {
        for (int32_t cy = y0; cy <= y1; ++cy) {
            for (int32_t cx = x0; cx <= x1; ++cx) {
                uint32_t b = sp_cell_hash(cx, cy, cz);
                int32_t cur = g->bucket_head[b];
                while (cur >= 0) {
                    uint32_t s = g->node_slot[cur];
                    cur = g->node_next[cur];
                    SpTightEntry* t = &tight[s];
                    if (t->stamp == st) continue;
                    t->stamp = st;
                    if (t->min_x <= maxx && t->max_x >= minx &&
                        t->min_y <= maxy && t->max_y >= miny &&
                        t->min_z <= maxz && t->max_z >= minz) {
                        if (cnt < max_out) out_ids[cnt++] = t->user_id;
                    }
                }
            }
        }
    }
    return cnt;
}

static void bench_22_dirty_tile_broadphase_spatial_50k(void) {
    const int N = SP_N_ENTS;
    const int BATCH = 2500;
    const int WARMUP = 5;
    const int FRAMES = 30;
    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, Pos);
    ECS_COMPONENT(w, HalfExtent);
    ECS_COMPONENT(w, SpatialSlot);
    ECS_COMPONENT(w, DirtyMark);

    Pos* pos_in = malloc(sizeof(Pos) * (size_t)N);
    HalfExtent* he_in = malloc(sizeof(HalfExtent) * (size_t)N);
    SpatialSlot* sl_in = malloc(sizeof(SpatialSlot) * (size_t)N);
    DirtyMark* dm_in = calloc((size_t)N, sizeof(DirtyMark));

    FlecsSpatialGrid grid;
    sp_grid_init(&grid, N);

    uint32_t rng = 0x5A17B221u;
    for (int i = 0; i < N; ++i) {
        pos_in[i].x = (float)(xorshift32(&rng) & 0xFFFFFFu) * (200.0f / 16777216.0f);
        pos_in[i].y = (float)(xorshift32(&rng) & 0xFFFFFFu) * (200.0f / 16777216.0f);
        pos_in[i].z = (float)(xorshift32(&rng) & 0xFFFFFFu) * (200.0f / 16777216.0f);
        he_in[i].x = 0.5f + (float)(xorshift32(&rng) & 0xFFFFu) * (1.0f / 65536.0f);
        he_in[i].y = 0.5f + (float)(xorshift32(&rng) & 0xFFFFu) * (1.0f / 65536.0f);
        he_in[i].z = 0.5f + (float)(xorshift32(&rng) & 0xFFFFu) * (1.0f / 65536.0f);
        sl_in[i].slot = (uint32_t)i;
        sp_grid_insert(&grid, (uint32_t)i, (uint32_t)(i + 1), pos_in[i], he_in[i]);
    }

    const ecs_entity_t* bulk_ents = ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = N,
        .ids = { ecs_id(Pos), ecs_id(HalfExtent), ecs_id(SpatialSlot), ecs_id(DirtyMark) },
        .data = (void*[]){ pos_in, he_in, sl_in, dm_in }
    });
    ecs_entity_t* ents = malloc(sizeof(ecs_entity_t) * (size_t)N);
    memcpy(ents, bulk_ents, sizeof(ecs_entity_t) * (size_t)N);
    free(pos_in); free(he_in); free(sl_in); free(dm_in);

    float* q_min_x = malloc(sizeof(float) * SP_N_QUERIES);
    float* q_min_y = malloc(sizeof(float) * SP_N_QUERIES);
    float* q_min_z = malloc(sizeof(float) * SP_N_QUERIES);
    uint32_t qrng = 0x9E3779B9u;
    for (int q = 0; q < SP_N_QUERIES; ++q) {
        q_min_x[q] = (float)(xorshift32(&qrng) & 0xFFFFFFu) * (196.0f / 16777216.0f);
        q_min_y[q] = (float)(xorshift32(&qrng) & 0xFFFFFFu) * (196.0f / 16777216.0f);
        q_min_z[q] = (float)(xorshift32(&qrng) & 0xFFFFFFu) * (196.0f / 16777216.0f);
    }

    ecs_query_t* q_sync = ecs_query(w, {
        .terms = {
            { ecs_id(Pos), .inout = EcsIn },
            { ecs_id(HalfExtent), .inout = EcsIn },
            { ecs_id(SpatialSlot), .inout = EcsIn },
            { ecs_id(DirtyMark), .inout = EcsInOut }
        },
        .flags = EcsQueryDetectChanges,
        .cache_kind = EcsQueryCacheAuto
    });
    /* Consume initial change detection state */
    {
        ecs_iter_t it = ecs_query_iter(w, q_sync);
        while (ecs_query_next(&it)) { (void)ecs_iter_changed(&it); }
    }

    uint32_t out_ids[512];
    uint64_t total_overlaps = 0, id_sum = 0, xor_sum = 0, warmup_sink = 0;
    double t0 = 0.0;

    for (int f = 0; f < WARMUP + FRAMES; ++f) {
        if (f == WARMUP) t0 = now_ns();

        int base = (f % 20) * BATCH;
        for (int i = 0; i < BATCH; ++i) {
            ecs_entity_t e = ents[base + i];
            Pos* p = ecs_get_mut(w, e, Pos);
            p->x += 0.05f;
            p->y -= 0.03f;
            p->z += 0.04f;
            ecs_get_mut(w, e, DirtyMark)->dirty = 1;
        }
        ecs_modified(w, ents[base], Pos);

        int updated = 0;
        ecs_iter_t it = ecs_query_iter(w, q_sync);
        while (ecs_query_next(&it)) {
            if (!ecs_iter_changed(&it)) { ecs_iter_skip(&it); continue; }
            const Pos* p = ecs_field(&it, Pos, 0);
            const HalfExtent* he = ecs_field(&it, HalfExtent, 1);
            const SpatialSlot* sp = ecs_field(&it, SpatialSlot, 2);
            DirtyMark* dm = ecs_field(&it, DirtyMark, 3);
            for (int i = 0; i < it.count; ++i) {
                if (dm[i].dirty) {
                    dm[i].dirty = 0;
                    sp_grid_update(&grid, sp[i].slot, p[i], he[i]);
                    updated++;
                }
            }
        }
        if (updated != BATCH) {
            fprintf(stderr, "ERROR 22_spatial: frame %d updated %d != %d\n", f, updated, BATCH);
            exit(1);
        }

        for (int q = 0; q < SP_N_QUERIES; ++q) {
            float x0 = q_min_x[q], y0 = q_min_y[q], z0 = q_min_z[q];
            uint32_t cnt = sp_grid_query_aabb(&grid, x0, y0, z0, x0 + 4.0f, y0 + 4.0f, z0 + 4.0f, out_ids, 512);
            if (f >= WARMUP) {
                total_overlaps += cnt;
                uint64_t qx = 0;
                for (uint32_t k = 0; k < cnt; ++k) {
                    uint64_t uid = out_ids[k];
                    id_sum += uid;
                    qx ^= uid;
                }
                xor_sum += qx;
            } else {
                warmup_sink += cnt;
            }
        }
    }
    double avg = (now_ns() - t0) / (double)FRAMES;
    if (warmup_sink == 0 || total_overlaps == 0) {
        fprintf(stderr, "ERROR 22_spatial: zero overlaps\n");
        exit(1);
    }
    double chk = (double)total_overlaps + (double)id_sum + (double)xor_sum;
    printf("BENCH 22_dirty_tile_broadphase_spatial_50k %.4f %.6f overlaps=%llu id_sum=%llu xor_sum=%llu\n",
           avg / 1e3, chk, (unsigned long long)total_overlaps,
           (unsigned long long)id_sum, (unsigned long long)xor_sum);
    fflush(stdout);

    free(ents); free(q_min_x); free(q_min_y); free(q_min_z);
    sp_grid_fini(&grid);
    ecs_query_fini(q_sync);
    ecs_fini(w);
}

/* =========================================================================
 * Benchmark 23: Skeletal Hierarchy Skinning (2,000 Rigs x 64 Bones + Frustum)
 * ========================================================================= */
typedef struct { float time; uint32_t clip_id; uint8_t visible; } AnimRigComp;
typedef struct { float min_x, min_y, min_z, max_x, max_y, max_z; } RigBoundsComp;
typedef struct {
    float c0x, c0y, c0z;
    float c1x, c1y, c1z;
    float c2x, c2y, c2z;
    float c3x, c3y, c3z;
} Mat3x4;
_Static_assert(sizeof(Mat3x4) == 48, "Mat3x4 must be 48B");

typedef struct { float nx, ny, nz, d; } FrustumPlane;

static inline Mat3x4 quat_trs_to_mat3x4(
    float qx, float qy, float qz, float qw,
    float px, float py, float pz,
    float sx, float sy, float sz
) {
    float xx = qx * qx, yy = qy * qy, zz = qz * qz;
    float xy = qx * qy, xz = qx * qz, yz = qy * qz;
    float wx = qw * qx, wy = qw * qy, wz = qw * qz;
    Mat3x4 m;
    m.c0x = (1.0f - 2.0f * (yy + zz)) * sx;
    m.c0y = (2.0f * (xy + wz)) * sx;
    m.c0z = (2.0f * (xz - wy)) * sx;
    m.c1x = (2.0f * (xy - wz)) * sy;
    m.c1y = (1.0f - 2.0f * (xx + zz)) * sy;
    m.c1z = (2.0f * (yz + wx)) * sy;
    m.c2x = (2.0f * (xz + wy)) * sz;
    m.c2y = (2.0f * (yz - wx)) * sz;
    m.c2z = (1.0f - 2.0f * (xx + yy)) * sz;
    m.c3x = px;
    m.c3y = py;
    m.c3z = pz;
    return m;
}

static inline Mat3x4 mat3x4_mul(Mat3x4 p, Mat3x4 l) {
    Mat3x4 r;
    r.c0x = p.c0x * l.c0x + p.c1x * l.c0y + p.c2x * l.c0z;
    r.c0y = p.c0y * l.c0x + p.c1y * l.c0y + p.c2y * l.c0z;
    r.c0z = p.c0z * l.c0x + p.c1z * l.c0y + p.c2z * l.c0z;

    r.c1x = p.c0x * l.c1x + p.c1x * l.c1y + p.c2x * l.c1z;
    r.c1y = p.c0y * l.c1x + p.c1y * l.c1y + p.c2y * l.c1z;
    r.c1z = p.c0z * l.c1x + p.c1z * l.c1y + p.c2z * l.c1z;

    r.c2x = p.c0x * l.c2x + p.c1x * l.c2y + p.c2x * l.c2z;
    r.c2y = p.c0y * l.c2x + p.c1y * l.c2y + p.c2y * l.c2z;
    r.c2z = p.c0z * l.c2x + p.c1z * l.c2y + p.c2z * l.c2z;

    r.c3x = p.c0x * l.c3x + p.c1x * l.c3y + p.c2x * l.c3z + p.c3x;
    r.c3y = p.c0y * l.c3x + p.c1y * l.c3y + p.c2y * l.c3z + p.c3y;
    r.c3z = p.c0z * l.c3x + p.c1z * l.c3y + p.c2z * l.c3z + p.c3z;
    return r;
}

static void init_bench23_skeleton(int16_t parent[64], uint8_t is_leaf[64]) {
    parent[0] = -1;
    for (int b = 1; b <= 11; ++b) parent[b] = (int16_t)(b - 1);
    parent[12] = 5;
    for (int b = 13; b <= 15; ++b) parent[b] = (int16_t)(b - 1);
    for (int fg = 0; fg < 5; ++fg) {
        int base = 16 + fg * 2;
        parent[base] = 15;
        parent[base + 1] = (int16_t)base;
    }
    parent[26] = 5;
    for (int b = 27; b <= 29; ++b) parent[b] = (int16_t)(b - 1);
    for (int fg = 0; fg < 5; ++fg) {
        int base = 30 + fg * 2;
        parent[base] = 29;
        parent[base + 1] = (int16_t)base;
    }
    parent[40] = 0;
    for (int b = 41; b <= 47; ++b) parent[b] = (int16_t)(b - 1);
    parent[48] = 0;
    for (int b = 49; b <= 55; ++b) parent[b] = (int16_t)(b - 1);
    parent[56] = 2;
    for (int b = 57; b <= 63; ++b) parent[b] = (int16_t)(b - 1);

    for (int b = 0; b < 64; ++b) is_leaf[b] = 1;
    for (int b = 1; b < 64; ++b) is_leaf[parent[b]] = 0;
}

static void bench_23_skeletal_hierarchy_skinning_2k_rigs(void) {
    const int N_RIGS = 2000;
    const int N_BONES = 64;
    const int WARMUP = 5;
    const int FRAMES = 50;

    int16_t parent[64];
    uint8_t is_leaf[64];
    init_bench23_skeleton(parent, is_leaf);

    float k0_px[64], k0_py[64], k0_pz[64], k1_px[64], k1_py[64], k1_pz[64];
    float k0_qx[64], k0_qy[64], k0_qz[64], k0_qw[64];
    float k1_qx[64], k1_qy[64], k1_qz[64], k1_qw[64];
    float k0_sx[64], k0_sy[64], k0_sz[64], k1_sx[64], k1_sy[64], k1_sz[64];
    for (int b = 0; b < N_BONES; ++b) {
        if (b == 0) {
            k0_px[b] = 0.0f; k0_py[b] = 0.0f; k0_pz[b] = 0.0f;
            k1_px[b] = 0.1f; k1_py[b] = 0.05f; k1_pz[b] = -0.05f;
        } else {
            k0_px[b] = 0.05f + (float)(b & 3) * 0.02f;
            k0_py[b] = 0.15f;
            k0_pz[b] = (float)((b & 7) - 3) * 0.01f;
            k1_px[b] = 0.06f + (float)(b & 3) * 0.02f;
            k1_py[b] = 0.16f;
            k1_pz[b] = (float)((b & 7) - 3) * 0.01f + 0.02f;
        }
        float qx0 = 0.05f * (float)((b % 5) - 2);
        float qy0 = 0.07f * (float)((b % 7) - 3);
        float qz0 = 0.03f * (float)((b % 3) - 1);
        float qw0 = 1.0f;
        float inv0 = 1.0f / sqrtf(qx0 * qx0 + qy0 * qy0 + qz0 * qz0 + qw0 * qw0);
        k0_qx[b] = qx0 * inv0; k0_qy[b] = qy0 * inv0; k0_qz[b] = qz0 * inv0; k0_qw[b] = qw0 * inv0;

        float qx1 = 0.08f * (float)(((b + 1) % 5) - 2);
        float qy1 = 0.06f * (float)(((b + 2) % 7) - 3);
        float qz1 = -0.04f * (float)(((b + 1) % 3) - 1);
        float qw1 = 0.95f;
        float inv1 = 1.0f / sqrtf(qx1 * qx1 + qy1 * qy1 + qz1 * qz1 + qw1 * qw1);
        float sgn = (b & 1) ? -1.0f : 1.0f;
        k1_qx[b] = qx1 * inv1 * sgn; k1_qy[b] = qy1 * inv1 * sgn;
        k1_qz[b] = qz1 * inv1 * sgn; k1_qw[b] = qw1 * inv1 * sgn;

        k0_sx[b] = 1.0f; k0_sy[b] = 1.0f; k0_sz[b] = 1.0f;
        k1_sx[b] = 1.0f + (float)(b & 3) * 0.01f;
        k1_sy[b] = 1.0f;
        k1_sz[b] = 1.0f - (float)(b & 3) * 0.005f;
    }

    const float INV_SQRT2 = 0.7071067811865475244f;
    const FrustumPlane planes[6] = {
        { 0.0f, 0.0f, 1.0f, -1.0f },
        { 0.0f, 0.0f, -1.0f, 100.0f },
        { INV_SQRT2, 0.0f, INV_SQRT2, 0.0f },
        { -INV_SQRT2, 0.0f, INV_SQRT2, 0.0f },
        { 0.0f, INV_SQRT2, INV_SQRT2, 0.0f },
        { 0.0f, -INV_SQRT2, INV_SQRT2, 0.0f }
    };

    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, AnimRigComp);
    ECS_COMPONENT(w, RigBoundsComp);

    AnimRigComp* rigs_in = malloc(sizeof(AnimRigComp) * (size_t)N_RIGS);
    RigBoundsComp* bnds_in = malloc(sizeof(RigBoundsComp) * (size_t)N_RIGS);
    for (int i = 0; i < N_RIGS; ++i) {
        rigs_in[i] = (AnimRigComp){ (float)(i % 100) * 0.01f, 0u, 0u };
        float cx, cy, cz;
        if ((i % 5) < 3) {
            cx = (float)(((i * 17) % 15) - 7);
            cy = (float)(((i * 13) % 9) - 4);
            cz = 10.0f + (float)(i % 80);
        } else {
            int mode = (i / 5) & 3;
            if (mode == 0)      { cx = 0.0f; cy = 0.0f; cz = -15.0f; }
            else if (mode == 1) { cx = 0.0f; cy = 0.0f; cz = 120.0f; }
            else if (mode == 2) { cx = -120.0f; cy = 0.0f; cz = 30.0f; }
            else                { cx = 120.0f; cy = 0.0f; cz = 30.0f; }
        }
        bnds_in[i] = (RigBoundsComp){ cx - 1.0f, cy - 1.0f, cz - 1.0f, cx + 1.0f, cy + 1.0f, cz + 1.0f };
    }
    ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = N_RIGS,
        .ids = { ecs_id(AnimRigComp), ecs_id(RigBoundsComp) },
        .data = (void*[]){ rigs_in, bnds_in }
    });
    free(rigs_in);
    free(bnds_in);

    ecs_query_t* q_cull = ecs_query(w, {
        .terms = { { ecs_id(AnimRigComp) }, { ecs_id(RigBoundsComp), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });
    ecs_query_t* q_eval = ecs_query(w, {
        .terms = { { ecs_id(AnimRigComp), .inout = EcsIn } },
        .cache_kind = EcsQueryCacheAuto
    });

    Mat3x4* palettes = NULL;
    if (posix_memalign((void**)&palettes, 64, sizeof(Mat3x4) * (size_t)(N_RIGS * N_BONES)) != 0) {
        fprintf(stderr, "ERROR 23_anim: alloc failed\n");
        exit(1);
    }

    int last_vis = 0;
    double t0 = 0.0;
    for (int f = 0; f < WARMUP + FRAMES; ++f) {
        if (f == WARMUP) t0 = now_ns();

        /* Phase 1: Advance rig time + 6-plane frustum cull */
        {
            ecs_iter_t it = ecs_query_iter(w, q_cull);
            while (ecs_query_next(&it)) {
                AnimRigComp* r = ecs_field(&it, AnimRigComp, 0);
                const RigBoundsComp* bd = ecs_field(&it, RigBoundsComp, 1);
                for (int i = 0; i < it.count; ++i) {
                    float t = r[i].time + 0.016f;
                    if (t >= 1.0f) t -= 1.0f;
                    r[i].time = t;
                    uint8_t vis = 1;
                    for (int p = 0; p < 6; ++p) {
                        float px = (planes[p].nx >= 0.0f) ? bd[i].max_x : bd[i].min_x;
                        float py = (planes[p].ny >= 0.0f) ? bd[i].max_y : bd[i].min_y;
                        float pz = (planes[p].nz >= 0.0f) ? bd[i].max_z : bd[i].min_z;
                        if (planes[p].nx * px + planes[p].ny * py + planes[p].nz * pz + planes[p].d < 0.0f) {
                            vis = 0;
                            break;
                        }
                    }
                    r[i].visible = vis;
                }
            }
        }

        /* Phase 2: Evaluate visible rigs (64-bone topological NLERP + Mat3x4 palette) */
        int vis_idx = 0;
        {
            ecs_iter_t it = ecs_query_iter(w, q_eval);
            while (ecs_query_next(&it)) {
                const AnimRigComp* r = ecs_field(&it, AnimRigComp, 0);
                for (int i = 0; i < it.count; ++i) {
                    if (!r[i].visible) continue;
                    float alpha = r[i].time;
                    float inv_a = 1.0f - alpha;
                    Mat3x4* out = palettes + (size_t)vis_idx * N_BONES;
                    for (int b = 0; b < N_BONES; ++b) {
                        float px = k0_px[b] * inv_a + k1_px[b] * alpha;
                        float py = k0_py[b] * inv_a + k1_py[b] * alpha;
                        float pz = k0_pz[b] * inv_a + k1_pz[b] * alpha;
                        float sx = k0_sx[b] * inv_a + k1_sx[b] * alpha;
                        float sy = k0_sy[b] * inv_a + k1_sy[b] * alpha;
                        float sz = k0_sz[b] * inv_a + k1_sz[b] * alpha;

                        float q0x = k0_qx[b], q0y = k0_qy[b], q0z = k0_qz[b], q0w = k0_qw[b];
                        float q1x = k1_qx[b], q1y = k1_qy[b], q1z = k1_qz[b], q1w = k1_qw[b];
                        float dot = q0x * q1x + q0y * q1y + q0z * q1z + q0w * q1w;
                        if (dot < 0.0f) { q1x = -q1x; q1y = -q1y; q1z = -q1z; q1w = -q1w; }
                        float qx = q0x * inv_a + q1x * alpha;
                        float qy = q0y * inv_a + q1y * alpha;
                        float qz = q0z * inv_a + q1z * alpha;
                        float qw = q0w * inv_a + q1w * alpha;
                        float inv_l = 1.0f / sqrtf(qx * qx + qy * qy + qz * qz + qw * qw);
                        qx *= inv_l; qy *= inv_l; qz *= inv_l; qw *= inv_l;

                        Mat3x4 local = quat_trs_to_mat3x4(qx, qy, qz, qw, px, py, pz, sx, sy, sz);
                        int16_t par = parent[b];
                        out[b] = (par < 0) ? local : mat3x4_mul(out[par], local);
                    }
                    vis_idx++;
                }
            }
        }
        last_vis = vis_idx;
        __asm__ volatile("" : : "r"(palettes), "r"(vis_idx) : "memory");
    }
    double avg = (now_ns() - t0) / (double)FRAMES;
    if (last_vis != 1200) {
        fprintf(stderr, "ERROR 23_anim: expected 1200 visible rigs, got %d\n", last_vis);
        exit(1);
    }

    double chk = 0.0;
    for (int r = 0; r < last_vis; ++r) {
        const Mat3x4* pal = palettes + (size_t)r * N_BONES;
        for (int b = 0; b < N_BONES; ++b) {
            if (is_leaf[b]) {
                chk += (double)pal[b].c0x + (double)pal[b].c1y + (double)pal[b].c2z + (double)pal[b].c3x;
            }
        }
    }
    emit_bench("23_skeletal_hierarchy_skinning_2k_rigs", avg / 1e3, chk);
    free(palettes);
    ecs_query_fini(q_cull);
    ecs_query_fini(q_eval);
    ecs_fini(w);
}

/* =========================================================================
 * Benchmark 24: ECS-to-GPU Scene Mirror (100k Renderables, 2% Move + 200 Churn)
 * ========================================================================= */
typedef struct {
    float x, y, z;
    float yaw;
    float sx, sy, sz;
} RenderTransform;

typedef struct {
    uint32_t gpu_slot;
    uint32_t mesh_id;
    uint32_t mat_id;
} GpuRenderMeta;

typedef struct {
    float c0x, c0y, c0z;
    float c1x, c1y, c1z;
    float c2x, c2y, c2z;
    float c3x, c3y, c3z;
    float bs_x, bs_y, bs_z, bs_r;
    uint32_t gpu_slot;
    uint32_t mesh_asset_id;
    uint32_t material_id;
    uint32_t entity_id;
} DirtyXformPacket;
_Static_assert(sizeof(DirtyXformPacket) == 80, "DirtyXformPacket must be 80B");

static void bench_24_ecs_to_gpu_scene_mirror_100k(void) {
    const int N_PERSIST = 99900;
    const int N_CHURN = 100;
    const int MUT_BATCH = 2000;
    const int WARMUP = 5;
    const int FRAMES = 50;
    const uint32_t RING_CAP = 4096u;

    ecs_world_t* w = ecs_init();
    ECS_COMPONENT(w, RenderTransform);
    ECS_COMPONENT(w, GpuRenderMeta);
    ECS_COMPONENT(w, DirtyMark);
    ecs_entity_t TransientTag = ecs_new(w);

    RenderTransform* rt_in = malloc(sizeof(RenderTransform) * (size_t)N_PERSIST);
    GpuRenderMeta* gm_in = malloc(sizeof(GpuRenderMeta) * (size_t)N_PERSIST);
    DirtyMark* dm_in = calloc((size_t)N_PERSIST, sizeof(DirtyMark));
    for (int i = 0; i < N_PERSIST; ++i) {
        rt_in[i] = (RenderTransform){
            (float)i * 0.01f, (float)(i & 255) * 0.1f, (float)(i >> 8) * 0.1f,
            (float)(i & 1023) * 0.006f,
            1.0f + (float)(i & 7) * 0.05f, 1.0f, 1.0f + (float)((i >> 3) & 7) * 0.05f
        };
        gm_in[i] = (GpuRenderMeta){ (uint32_t)i, (uint32_t)(i & 15), (uint32_t)(i & 63) };
    }
    const ecs_entity_t* p_bulk = ecs_bulk_init(w, &(ecs_bulk_desc_t){
        .count = N_PERSIST,
        .ids = { ecs_id(RenderTransform), ecs_id(GpuRenderMeta), ecs_id(DirtyMark) },
        .data = (void*[]){ rt_in, gm_in, dm_in }
    });
    ecs_entity_t* persist = malloc(sizeof(ecs_entity_t) * (size_t)N_PERSIST);
    memcpy(persist, p_bulk, sizeof(ecs_entity_t) * (size_t)N_PERSIST);
    free(rt_in); free(gm_in); free(dm_in);

    ecs_table_t* trans_tbl = ecs_table_add_id(
        w,
        ecs_table_add_id(
            w,
            ecs_table_add_id(
                w,
                ecs_table_add_id(w, NULL, ecs_id(RenderTransform)),
                ecs_id(GpuRenderMeta)),
            ecs_id(DirtyMark)),
        TransientTag);
    ecs_entity_t transient[100];
    for (int j = 0; j < N_CHURN; ++j) {
        int idx = N_PERSIST + j;
        ecs_entity_t e = ecs_new_w_table(w, trans_tbl);
        *ecs_get_mut(w, e, RenderTransform) = (RenderTransform){
            (float)idx * 0.01f, (float)(idx & 255) * 0.1f, (float)(idx >> 8) * 0.1f,
            (float)(idx & 1023) * 0.006f,
            1.0f + (float)(idx & 7) * 0.05f, 1.0f, 1.0f + (float)((idx >> 3) & 7) * 0.05f
        };
        *ecs_get_mut(w, e, GpuRenderMeta) = (GpuRenderMeta){ (uint32_t)idx, (uint32_t)(idx & 15), (uint32_t)(idx & 63) };
        ecs_get_mut(w, e, DirtyMark)->dirty = 0;
        transient[j] = e;
    }

    ecs_query_t* q_dirty = ecs_query(w, {
        .terms = {
            { ecs_id(RenderTransform), .inout = EcsIn },
            { ecs_id(GpuRenderMeta), .inout = EcsIn },
            { ecs_id(DirtyMark), .inout = EcsInOut }
        },
        .flags = EcsQueryDetectChanges,
        .cache_kind = EcsQueryCacheAuto
    });
    /* Consume initial dirty state */
    {
        ecs_iter_t it = ecs_query_iter(w, q_dirty);
        while (ecs_query_next(&it)) { (void)ecs_iter_changed(&it); }
    }

    DirtyXformPacket* rings[2] = { NULL, NULL };
    if (posix_memalign((void**)&rings[0], 64, sizeof(DirtyXformPacket) * RING_CAP) != 0 ||
        posix_memalign((void**)&rings[1], 64, sizeof(DirtyXformPacket) * RING_CAP) != 0) {
        fprintf(stderr, "ERROR 24_gpu_mirror: alloc failed\n");
        exit(1);
    }

    uint32_t ring_counts[2] = { 0u, 0u };
    uint64_t total_emitted = 0;
    double t0 = 0.0;

    for (int f = 0; f < WARMUP + FRAMES; ++f) {
        if (f == WARMUP) t0 = now_ns();

        /* 1. Mutate 2% persistent entities (2,000 rotating 8-aligned batch) */
        int base = (f % 49) * MUT_BATCH;
        for (int k = 0; k < MUT_BATCH; ++k) {
            ecs_entity_t e = persist[base + k];
            RenderTransform* rt = ecs_get_mut(w, e, RenderTransform);
            rt->x += 0.05f;
            rt->y -= 0.02f;
            rt->z += 0.03f;
            rt->yaw += 0.015f;
            ecs_get_mut(w, e, DirtyMark)->dirty = 1;
        }
        ecs_modified(w, persist[base], RenderTransform);

        /* 2. Despawn 100 & respawn 100 transient renderables */
        for (int j = 0; j < N_CHURN; ++j) {
            ecs_delete(w, transient[j]);
        }
        for (int j = 0; j < N_CHURN; ++j) {
            int idx = N_PERSIST + j;
            ecs_entity_t e = ecs_new_w_table(w, trans_tbl);
            *ecs_get_mut(w, e, RenderTransform) = (RenderTransform){
                (float)idx * 0.01f + (float)(f + 1) * 0.1f,
                (float)(idx & 255) * 0.1f,
                (float)(idx >> 8) * 0.1f,
                (float)((idx + f) & 1023) * 0.006f,
                1.0f + (float)(idx & 7) * 0.05f, 1.0f, 1.0f + (float)((idx >> 3) & 7) * 0.05f
            };
            *ecs_get_mut(w, e, GpuRenderMeta) = (GpuRenderMeta){ (uint32_t)idx, (uint32_t)(idx & 15), (uint32_t)(idx & 63) };
            ecs_get_mut(w, e, DirtyMark)->dirty = 1;
            transient[j] = e;
        }
        ecs_modified(w, transient[0], RenderTransform);

        /* 3. Extract/pack all dirty entities write-only sequentially into UploadRing[f & 1] */
        DirtyXformPacket* dst = rings[f & 1];
        uint32_t emitted = 0;
        ecs_iter_t it = ecs_query_iter(w, q_dirty);
        while (ecs_query_next(&it)) {
            if (!ecs_iter_changed(&it)) { ecs_iter_skip(&it); continue; }
            const RenderTransform* rt = ecs_field(&it, RenderTransform, 0);
            const GpuRenderMeta* gm = ecs_field(&it, GpuRenderMeta, 1);
            DirtyMark* dm = ecs_field(&it, DirtyMark, 2);
            for (int i = 0; i < it.count; ++i) {
                if (!dm[i].dirty) continue;
                dm[i].dirty = 0;
                if (emitted < RING_CAP) {
                    float s, c;
                    fast_sincos(rt[i].yaw, &s, &c);
                    float sx = rt[i].sx, sy = rt[i].sy, sz = rt[i].sz;
                    float rad = sqrtf(sx * sx + sy * sy + sz * sz) * 0.5f;
                    dst[emitted++] = (DirtyXformPacket){
                        c * sx, 0.0f, -s * sx,
                        0.0f, sy, 0.0f,
                        s * sz, 0.0f, c * sz,
                        rt[i].x, rt[i].y, rt[i].z,
                        rt[i].x, rt[i].y, rt[i].z, rad,
                        gm[i].gpu_slot, gm[i].mesh_id, gm[i].mat_id, (uint32_t)(it.entities[i] & 0xFFFFFFFFu)
                    };
                }
            }
        }
        ring_counts[f & 1] = emitted;
        if (f >= WARMUP) total_emitted += emitted;
        __asm__ volatile("" : : "r"(dst), "r"(emitted) : "memory");
    }
    double avg = (now_ns() - t0) / (double)FRAMES;
    if (total_emitted != (uint64_t)FRAMES * 2100u || ring_counts[0] != 2100u || ring_counts[1] != 2100u) {
        fprintf(stderr, "ERROR 24_gpu_mirror: expected %llu packets, got %llu (r0=%u r1=%u)\n",
                (unsigned long long)((uint64_t)FRAMES * 2100u),
                (unsigned long long)total_emitted, ring_counts[0], ring_counts[1]);
        exit(1);
    }

    double chk = 0.0;
    for (int buf = 0; buf < 2; ++buf) {
        const DirtyXformPacket* src = rings[buf];
        for (uint32_t i = 0; i < ring_counts[buf]; ++i) {
            chk += (double)src[i].c0x + (double)src[i].c2z + (double)src[i].c3x;
        }
    }
    uint64_t pkts_per_frame = total_emitted / (uint64_t)FRAMES;
    emit_bench_packets("24_ecs_to_gpu_scene_mirror_100k", avg / 1e3, chk,
                       pkts_per_frame, pkts_per_frame * sizeof(DirtyXformPacket));

    free(rings[0]); free(rings[1]); free(persist);
    ecs_query_fini(q_dirty);
    ecs_fini(w);
}

static int should_run(const char* only, const char* id) {
    return (only == NULL) || (strcmp(only, id) == 0);
}

int main(int argc, char** argv) {
    const char* only = NULL;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--only") == 0 && i + 1 < argc) {
            only = argv[++i];
        }
    }
    printf("# ENGINE flecs v4.2.0\n");
    if (should_run(only, "01_simple_insert_10k")) bench_01_simple_insert_10k();
    if (should_run(only, "02_batch_insert_10k")) bench_02_batch_insert_10k();
    if (should_run(only, "03_simple_iter_10k")) bench_03_simple_iter_10k();
    if (should_run(only, "04_frag_iter_26x64")) bench_04_frag_iter_26x64();
    if (should_run(only, "05_heavy_math_10k")) bench_05_heavy_math_10k();
    if (should_run(only, "06_sparse_changed_2rdrs")) bench_06_sparse_changed_2rdrs();
    if (should_run(only, "07_hierarchy_4lvl_10k")) bench_07_hierarchy_4lvl_10k();
    if (should_run(only, "08_add_remove_10k")) bench_08_add_remove_10k();
    if (should_run(only, "09_random_lookup_10k")) bench_09_random_lookup_10k();
    if (should_run(only, "10_parallel_iter_64k")) bench_10_parallel_iter_64k();
    if (should_run(only, "11_dynamic_blobs_10k")) bench_11_dynamic_blobs_10k();
    if (should_run(only, "12_sparse_dontfrag_10k")) bench_12_sparse_dontfrag_10k();
    if (should_run(only, "13_mn_relations_10k")) bench_13_mn_relations_10k();
    if (should_run(only, "14_deep_12lvl_dfs_10k")) bench_14_deep_12lvl_dfs_10k();
    if (should_run(only, "15_scale_iter_100k")) bench_15_scale_iter_100k();
    if (should_run(only, "16_scale_parallel_250k")) bench_16_scale_parallel_250k();
    if (should_run(only, "17_sparse_changed_uniform_1pct")) bench_17_sparse_changed_uniform_1pct();
    if (should_run(only, "18_churn_spawn_despawn_50k")) bench_18_churn_spawn_despawn_50k();
    if (should_run(only, "19_mixed_frame_sim_50k")) bench_19_mixed_frame_sim_50k();
    if (should_run(only, "21_complex_entity_24comp_hot_cold_50k")) bench_21_complex_entity_24comp_hot_cold_50k();
    if (should_run(only, "22_dirty_tile_broadphase_spatial_50k")) bench_22_dirty_tile_broadphase_spatial_50k();
    if (should_run(only, "23_skeletal_hierarchy_skinning_2k_rigs")) bench_23_skeletal_hierarchy_skinning_2k_rigs();
    if (should_run(only, "24_ecs_to_gpu_scene_mirror_100k")) bench_24_ecs_to_gpu_scene_mirror_100k();
    flecs_pool_fini();
    return 0;
}
