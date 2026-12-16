#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef void (*JobFn)(void*, uint32_t, uint32_t, uint32_t);
typedef struct BenchHost {
    void* (*alloc_fn)(uint64_t, uint32_t);
    void  (*free_fn)(void*, uint64_t);
    void  (*dispatch_fn)(void*, void*, uint32_t, uint32_t);
    uint64_t (*clock_ns_fn)(void);
} BenchHost;

static inline void cpu_pause(void) {
#if defined(__x86_64__) || defined(__i386__)
    __asm__ volatile("pause" ::: "memory");
#elif defined(__aarch64__)
    __asm__ volatile("yield" ::: "memory");
#endif
}

static uint64_t host_clock_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void* host_alloc(uint64_t sz, uint32_t align) {
    size_t a = align < 64u ? 64u : (size_t)align;
    void* p = NULL;
    if (posix_memalign(&p, a, (size_t)sz) != 0) return NULL;
    return p;
}

static void host_free(void* p, uint64_t sz) {
    (void)sz;
    free(p);
}

#define N_WORKERS 5u
typedef struct Pool {
    pthread_mutex_t  mu;
    pthread_cond_t   cv_work;
    pthread_t        th[N_WORKERS];
    int              init;
    JobFn            fn;
    void*            ctx;
    uint32_t         count;
    uint32_t         grain;
    _Alignas(64) _Atomic uint32_t stop;
    _Atomic uint32_t gen;
    _Atomic uint32_t sleeping;
    _Alignas(64) _Atomic uint32_t next;
    _Alignas(64) _Atomic uint32_t remaining;
} Pool;
static Pool g_pool;

static void* worker_main(void* arg) {
    uint32_t wid = (uint32_t)(uintptr_t)arg;
    uint32_t seen = 0u;
    for (;;) {
        uint32_t g = atomic_load_explicit(&g_pool.gen, memory_order_acquire);
        if (g == seen) {
            for (uint32_t spin = 0u; spin < 512u; ++spin) {
                cpu_pause();
                g = atomic_load_explicit(&g_pool.gen, memory_order_acquire);
                if (g != seen || atomic_load_explicit(&g_pool.stop, memory_order_acquire)) break;
            }
            if (g == seen && !atomic_load_explicit(&g_pool.stop, memory_order_acquire)) {
                pthread_mutex_lock(&g_pool.mu);
                atomic_fetch_add_explicit(&g_pool.sleeping, 1u, memory_order_seq_cst);
                while (!atomic_load_explicit(&g_pool.stop, memory_order_seq_cst) &&
                       (g = atomic_load_explicit(&g_pool.gen, memory_order_seq_cst)) == seen) {
                    pthread_cond_wait(&g_pool.cv_work, &g_pool.mu);
                }
                atomic_fetch_sub_explicit(&g_pool.sleeping, 1u, memory_order_relaxed);
                pthread_mutex_unlock(&g_pool.mu);
            }
        }
        if (atomic_load_explicit(&g_pool.stop, memory_order_acquire)) break;
        seen = g;
        JobFn fn = g_pool.fn;
        void* ctx = g_pool.ctx;
        uint32_t cnt = g_pool.count;
        uint32_t gr  = g_pool.grain;
        if (gr == 0u) {
            uint64_t nthr = (uint64_t)N_WORKERS + 1ULL;
            uint32_t b = (uint32_t)(((uint64_t)cnt * (uint64_t)wid) / nthr);
            uint32_t e = (uint32_t)(((uint64_t)cnt * ((uint64_t)wid + 1ULL)) / nthr);
            if (b < e) fn(ctx, b, e, wid);
        } else {
            for (;;) {
                uint32_t b = atomic_fetch_add_explicit(&g_pool.next, gr, memory_order_relaxed);
                if (b >= cnt) break;
                uint32_t e = b + gr;
                if (e > cnt) e = cnt;
                fn(ctx, b, e, wid);
            }
        }
        atomic_fetch_sub_explicit(&g_pool.remaining, 1u, memory_order_release);
    }
    return NULL;
}

static void pool_init(void) {
    if (g_pool.init) return;
    memset(&g_pool, 0, sizeof(g_pool));
    pthread_mutex_init(&g_pool.mu, NULL);
    pthread_cond_init(&g_pool.cv_work, NULL);
    for (uint32_t i = 0; i < N_WORKERS; ++i)
        pthread_create(&g_pool.th[i], NULL, worker_main, (void*)(uintptr_t)(i + 1u));
    g_pool.init = 1;
}

static void pool_fini(void) {
    if (!g_pool.init) return;
    atomic_store_explicit(&g_pool.stop, 1u, memory_order_seq_cst);
    pthread_mutex_lock(&g_pool.mu);
    pthread_cond_broadcast(&g_pool.cv_work);
    pthread_mutex_unlock(&g_pool.mu);
    for (uint32_t i = 0; i < N_WORKERS; ++i) pthread_join(g_pool.th[i], NULL);
}

static void host_dispatch(void* fn_ptr, void* ctx, uint32_t count, uint32_t grain) {
    if (!fn_ptr || !count) return;
    JobFn job_fn = NULL;
    memcpy(&job_fn, &fn_ptr, sizeof(job_fn));
    if (grain > 0u && count <= grain) { job_fn(ctx, 0u, count, 0u); return; }
    if (grain == 0u && count <= 1u) { job_fn(ctx, 0u, count, 0u); return; }
    pool_init();
    g_pool.fn = job_fn;
    g_pool.ctx = ctx;
    g_pool.count = count;
    g_pool.grain = grain;
    atomic_store_explicit(&g_pool.next, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_pool.remaining, N_WORKERS, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_pool.gen, 1u, memory_order_seq_cst);
    if (atomic_load_explicit(&g_pool.sleeping, memory_order_seq_cst) > 0u) {
        pthread_mutex_lock(&g_pool.mu);
        pthread_cond_broadcast(&g_pool.cv_work);
        pthread_mutex_unlock(&g_pool.mu);
    }
    if (grain == 0u) {
        uint64_t nthr = (uint64_t)N_WORKERS + 1ULL;
        uint32_t e = (uint32_t)((uint64_t)count / nthr);
        if (e > 0u) job_fn(ctx, 0u, e, 0u);
    } else {
        for (;;) {
            uint32_t b = atomic_fetch_add_explicit(&g_pool.next, grain, memory_order_relaxed);
            if (b >= count) break;
            uint32_t e = b + grain;
            if (e > count) e = count;
            job_fn(ctx, b, e, 0u);
        }
    }
    while (atomic_load_explicit(&g_pool.remaining, memory_order_acquire) > 0u) {
        cpu_pause();
    }
}

typedef int32_t (*BenchFn)(uint64_t, uint64_t, uint64_t, uint64_t);

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <path/to/libbench_malphas.so> [--only <bench_id>]\n", argv[0]);
        return 1;
    }
    const char* only = NULL;
    for (int i = 2; i < argc; ++i) {
        if (strcmp(argv[i], "--only") == 0 && i + 1 < argc) {
            only = argv[++i];
        }
    }
    void* lib = dlopen(argv[1], RTLD_NOW);
    if (!lib) {
        fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return 1;
    }
    BenchHost host = { host_alloc, host_free, host_dispatch, host_clock_ns };
    const char* names[24] = {
        "mb_01_simple_insert_10k",
        "mb_02_batch_insert_10k",
        "mb_03_simple_iter_10k",
        "mb_04_frag_iter_26x64",
        "mb_05_heavy_math_10k",
        "mb_06_sparse_changed_2rdrs",
        "mb_07_hierarchy_4lvl_10k",
        "mb_08_add_remove_10k",
        "mb_09_random_lookup_10k",
        "mb_10_parallel_iter_64k",
        "mb_11_dynamic_blobs_10k",
        "mb_12_sparse_dontfrag_10k",
        "mb_13_mn_relations_10k",
        "mb_14_deep_12lvl_dfs_10k",
        "mb_15_scale_iter_100k",
        "mb_16_scale_parallel_250k",
        "mb_17_sparse_changed_uniform_1pct",
        "mb_18_churn_spawn_despawn_50k",
        "mb_19_mixed_frame_sim_50k",
        "mb_20_snapshot_roundtrip_50k",
        "mb_21_complex_entity_24comp_hot_cold_50k",
        "mb_22_dirty_tile_broadphase_spatial_50k_counts",
        "mb_23_skeletal_hierarchy_skinning_2k_rigs",
        "mb_24_ecs_to_gpu_scene_mirror_100k"
    };
    const char* labels[24] = {
        "01_simple_insert_10k",
        "02_batch_insert_10k",
        "03_simple_iter_10k",
        "04_frag_iter_26x64",
        "05_heavy_math_10k",
        "06_sparse_changed_2rdrs",
        "07_hierarchy_4lvl_10k",
        "08_add_remove_10k",
        "09_random_lookup_10k",
        "10_parallel_iter_64k",
        "11_dynamic_blobs_10k",
        "12_sparse_dontfrag_10k",
        "13_mn_relations_10k",
        "14_deep_12lvl_dfs_10k",
        "15_scale_iter_100k",
        "16_scale_parallel_250k",
        "17_sparse_changed_uniform_1pct",
        "18_churn_spawn_despawn_50k",
        "19_mixed_frame_sim_50k",
        "20_snapshot_roundtrip_50k",
        "21_complex_entity_24comp_hot_cold_50k",
        "22_dirty_tile_broadphase_spatial_50k",
        "23_skeletal_hierarchy_skinning_2k_rigs",
        "24_ecs_to_gpu_scene_mirror_100k"
    };
    printf("# ENGINE malphas_ecs planar\n");
    for (int i = 0; i < 24; ++i) {
        if (only != NULL && strcmp(only, labels[i]) != 0) {
            continue;
        }
        void* sym = dlsym(lib, names[i]);
        BenchFn fn = NULL;
        memcpy(&fn, &sym, sizeof(fn));
        if (!fn) {
            fprintf(stderr, "dlsym failed for %s: %s\n", names[i], dlerror());
            pool_fini();
            dlclose(lib);
            return 1;
        }
        uint64_t ns = 0;
        double chk = 0.0;
        uint64_t extra_bytes = 0;
        uint64_t spatial_counts[3] = {0, 0, 0};
        int spatial = strcmp(labels[i], "22_dirty_tile_broadphase_spatial_50k") == 0;
        int32_t rc = fn(
            (uint64_t)(uintptr_t)&host,
            (uint64_t)(uintptr_t)&ns,
            (uint64_t)(uintptr_t)&chk,
            (uint64_t)(uintptr_t)(spatial ? spatial_counts : &extra_bytes)
        );
        if (rc != 0) {
            fprintf(stderr, "benchmark %s failed with rc=%d (chk=%.6f)\n", labels[i], rc, chk);
            pool_fini();
            dlclose(lib);
            return 1;
        }
        double us = (double)ns / 1e3;
        if (spatial) {
            printf("BENCH %s %.4f %.6f overlaps=%llu id_sum=%llu xor_sum=%llu\n",
                   labels[i], us, chk, (unsigned long long)spatial_counts[0],
                   (unsigned long long)spatial_counts[1], (unsigned long long)spatial_counts[2]);
        } else if (extra_bytes > 0) {
            if (strcmp(labels[i], "24_ecs_to_gpu_scene_mirror_100k") == 0) {
                uint64_t pkts = extra_bytes / 80ULL;
                double kib = (double)extra_bytes / 1024.0;
                printf("BENCH %s %.4f %.6f packets=%llu bytes=%llu kib_frame=%.2f\n",
                       labels[i], us, chk,
                       (unsigned long long)pkts, (unsigned long long)extra_bytes, kib);
            } else {
                double mb_s = us > 0.0 ? ((double)extra_bytes / us) : 0.0;
                printf("BENCH %s %.4f %.6f bytes=%llu mb_s=%.2f\n",
                       labels[i], us, chk, (unsigned long long)extra_bytes, mb_s);
            }
        } else {
            printf("BENCH %s %.4f %.6f\n", labels[i], us, chk);
        }
        fflush(stdout);
    }
    pool_fini();
    dlclose(lib);
    return 0;
}
