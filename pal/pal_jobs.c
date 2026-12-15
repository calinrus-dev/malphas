#if !defined(_WIN32) && !defined(__ANDROID__)

#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_jobs.h"
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define JOB_POOL_MAX_WORKERS MALPHAS_JOB_POOL_MAX_WORKERS
#define JOB_POOL_MAX_THREADS MALPHAS_JOB_POOL_MAX_THREADS

_Static_assert(JOB_POOL_MAX_WORKERS == 15u, "JobPool must support 15 background workers");
_Static_assert(JOB_POOL_MAX_THREADS == JOB_POOL_MAX_WORKERS + 1u, "JobPool max threads mismatch");

static inline void pal_cpu_pause(void) {
#if defined(__x86_64__) || defined(__i386__)
    __asm__ volatile("pause" ::: "memory");
#elif defined(__aarch64__)
    __asm__ volatile("yield" ::: "memory");
#endif
}

typedef struct JobPool {
    pthread_mutex_t  mu;
    pthread_cond_t   cv_work;
    pthread_t        threads[JOB_POOL_MAX_WORKERS];
    uint32_t         worker_count;
    int              initialized;
    _Alignas(64) MalphasJobFn fn;
    void*            ctx;
    uint32_t         item_count;
    uint32_t         grain_size;
    _Atomic uint32_t shutdown;
    _Atomic uint32_t generation;
    _Alignas(64) _Atomic uint32_t sleeping;
    _Alignas(64) _Atomic uint64_t next_item;
    _Alignas(64) _Atomic uint32_t active_workers;
} JobPool;

_Static_assert(offsetof(JobPool, fn) % 64u == 0u, "JobPool broadcast line must be 64B aligned");
_Static_assert(offsetof(JobPool, sleeping) % 64u == 0u, "JobPool sleeping line must be 64B aligned");
_Static_assert(offsetof(JobPool, next_item) % 64u == 0u, "JobPool next_item line must be 64B aligned");
_Static_assert(offsetof(JobPool, active_workers) % 64u == 0u, "JobPool active_workers line must be 64B aligned");
_Static_assert(offsetof(JobPool, sleeping) - offsetof(JobPool, fn) >= 64u, "sleeping must not share generation line");
_Static_assert(offsetof(JobPool, next_item) - offsetof(JobPool, sleeping) >= 64u, "next_item must have own cache line");
_Static_assert(offsetof(JobPool, active_workers) - offsetof(JobPool, next_item) >= 64u, "active_workers must have own cache line");

static JobPool g_job_pool;

static uint32_t job_pool_desired_workers(void) {
    const char* env = getenv("MALPHAS_MAX_THREADS");
    if (env && env[0] != '\0') {
        errno = 0;
        char* end = NULL;
        long parsed = strtol(env, &end, 10);
        if (end != env && *end == '\0') {
            if (errno == ERANGE) {
                return (parsed == LONG_MAX) ? JOB_POOL_MAX_WORKERS : 0u;
            }
            if (parsed <= 1L) return 0u;
            if (parsed >= (long)JOB_POOL_MAX_THREADS) return JOB_POOL_MAX_WORKERS;
            return (uint32_t)(parsed - 1L);
        }
    }
#ifdef _SC_NPROCESSORS_ONLN
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
#else
    long ncpu = 2L;
#endif
    if (ncpu >= (long)JOB_POOL_MAX_THREADS) return JOB_POOL_MAX_WORKERS;
    return (ncpu > 1L) ? (uint32_t)(ncpu - 1L) : 1u;
}

static void* job_pool_worker(void* arg) {
    const uint32_t wid = (uint32_t)(uintptr_t)arg;
    uint32_t seen_gen = 0u;
    for (;;) {
        uint32_t g = atomic_load_explicit(&g_job_pool.generation, memory_order_acquire);
        if (g == seen_gen) {
            for (uint32_t spin = 0u; spin < 4000u; ++spin) {
                pal_cpu_pause();
                g = atomic_load_explicit(&g_job_pool.generation, memory_order_acquire);
                if (g != seen_gen || atomic_load_explicit(&g_job_pool.shutdown, memory_order_acquire)) break;
            }
            if (g == seen_gen && !atomic_load_explicit(&g_job_pool.shutdown, memory_order_acquire)) {
                pthread_mutex_lock(&g_job_pool.mu);
                atomic_fetch_add_explicit(&g_job_pool.sleeping, 1u, memory_order_seq_cst);
                while (!atomic_load_explicit(&g_job_pool.shutdown, memory_order_seq_cst) &&
                       (g = atomic_load_explicit(&g_job_pool.generation, memory_order_seq_cst)) == seen_gen) {
                    pthread_cond_wait(&g_job_pool.cv_work, &g_job_pool.mu);
                }
                atomic_fetch_sub_explicit(&g_job_pool.sleeping, 1u, memory_order_release);
                pthread_mutex_unlock(&g_job_pool.mu);
            }
        }
        if (atomic_load_explicit(&g_job_pool.shutdown, memory_order_acquire)) break;
        seen_gen = g;
        MalphasJobFn fn     = g_job_pool.fn;
        void* ctx           = g_job_pool.ctx;
        const uint64_t cnt  = (uint64_t)g_job_pool.item_count;
        const uint64_t step = (uint64_t)g_job_pool.grain_size;
        if (step == 0ULL) {
            const uint64_t nthr  = (uint64_t)g_job_pool.worker_count + 1ULL;
            const uint64_t begin = (cnt * (uint64_t)wid) / nthr;
            const uint64_t end   = (cnt * ((uint64_t)wid + 1ULL)) / nthr;
            if (begin < end) fn(ctx, (uint32_t)begin, (uint32_t)end, wid);
        } else {
            for (;;) {
                const uint64_t begin = atomic_fetch_add_explicit(&g_job_pool.next_item, step, memory_order_relaxed);
                if (begin >= cnt) break;
                uint64_t end = begin + step;
                if (end > cnt) end = cnt;
                fn(ctx, (uint32_t)begin, (uint32_t)end, wid);
            }
        }
        atomic_fetch_sub_explicit(&g_job_pool.active_workers, 1u, memory_order_acq_rel);
    }
    return NULL;
}

void malphas_job_pool_init(void) {
    if (g_job_pool.initialized) return;
    memset(&g_job_pool, 0, sizeof(g_job_pool));
    atomic_init(&g_job_pool.shutdown, 0u);
    atomic_init(&g_job_pool.generation, 0u);
    atomic_init(&g_job_pool.sleeping, 0u);
    atomic_init(&g_job_pool.next_item, 0ULL);
    atomic_init(&g_job_pool.active_workers, 0u);
    pthread_mutex_init(&g_job_pool.mu, NULL);
    pthread_cond_init(&g_job_pool.cv_work, NULL);
    const uint32_t want = job_pool_desired_workers();
    for (uint32_t i = 0u; i < want; ++i) {
        const uint32_t slot = g_job_pool.worker_count;
        if (pthread_create(&g_job_pool.threads[slot], NULL, job_pool_worker, (void*)(uintptr_t)(slot + 1u)) == 0) {
            ++g_job_pool.worker_count;
        } else {
            break;
        }
    }
    g_job_pool.initialized = 1;
}

void malphas_job_pool_shutdown(void) {
    if (!g_job_pool.initialized) return;
    atomic_store_explicit(&g_job_pool.shutdown, 1u, memory_order_seq_cst);
    pthread_mutex_lock(&g_job_pool.mu);
    pthread_cond_broadcast(&g_job_pool.cv_work);
    pthread_mutex_unlock(&g_job_pool.mu);
    for (uint32_t i = 0u; i < g_job_pool.worker_count; ++i) {
        pthread_join(g_job_pool.threads[i], NULL);
    }
    pthread_cond_destroy(&g_job_pool.cv_work);
    pthread_mutex_destroy(&g_job_pool.mu);
    g_job_pool.worker_count = 0u;
    g_job_pool.initialized = 0;
}

uint32_t malphas_job_pool_worker_count(void) {
    return g_job_pool.initialized ? g_job_pool.worker_count : 0u;
}

uint32_t malphas_job_pool_sleeping_count(void) {
    return g_job_pool.initialized
        ? atomic_load_explicit(&g_job_pool.sleeping, memory_order_acquire)
        : 0u;
}

void malphas_job_pool_dispatch(void* job_fn_ptr, void* job_ctx, uint32_t item_count, uint32_t grain_size) {
    if (!job_fn_ptr || item_count == 0u) return;
    MalphasJobFn fn = NULL;
    memcpy(&fn, &job_fn_ptr, sizeof(fn));
    if (grain_size > 0u && item_count <= grain_size) {
        fn(job_ctx, 0u, item_count, 0u);
        return;
    }
    if (grain_size == 0u && item_count <= 1u) {
        fn(job_ctx, 0u, item_count, 0u);
        return;
    }
    malphas_job_pool_init();
    if (g_job_pool.worker_count == 0u) {
        if (grain_size == 0u) {
            fn(job_ctx, 0u, item_count, 0u);
            return;
        }
        const uint64_t cnt = (uint64_t)item_count;
        const uint64_t st  = (uint64_t)grain_size;
        for (uint64_t i = 0ULL; i < cnt; i += st) {
            const uint64_t end = (i + st < cnt) ? (i + st) : cnt;
            fn(job_ctx, (uint32_t)i, (uint32_t)end, 0u);
        }
        return;
    }

    g_job_pool.fn         = fn;
    g_job_pool.ctx        = job_ctx;
    g_job_pool.item_count = item_count;
    g_job_pool.grain_size = grain_size;
    atomic_store_explicit(&g_job_pool.next_item, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_job_pool.active_workers, g_job_pool.worker_count, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_job_pool.generation, 1u, memory_order_seq_cst);
    if (atomic_load_explicit(&g_job_pool.sleeping, memory_order_seq_cst) > 0u) {
        pthread_mutex_lock(&g_job_pool.mu);
        pthread_cond_broadcast(&g_job_pool.cv_work);
        pthread_mutex_unlock(&g_job_pool.mu);
    }

    /* Main thread participates as worker 0 for zero wasted latency */
    const uint64_t cnt = (uint64_t)item_count;
    if (grain_size == 0u) {
        const uint64_t nthr = (uint64_t)g_job_pool.worker_count + 1ULL;
        const uint64_t end  = cnt / nthr;
        if (end > 0ULL) fn(job_ctx, 0u, (uint32_t)end, 0u);
    } else {
        const uint64_t st = (uint64_t)grain_size;
        for (;;) {
            const uint64_t begin = atomic_fetch_add_explicit(&g_job_pool.next_item, st, memory_order_relaxed);
            if (begin >= cnt) break;
            uint64_t end = begin + st;
            if (end > cnt) end = cnt;
            fn(job_ctx, (uint32_t)begin, (uint32_t)end, 0u);
        }
    }
    while (atomic_load_explicit(&g_job_pool.active_workers, memory_order_acquire) > 0u) {
        pal_cpu_pause();
    }
}

#else

typedef int malphas_pal_jobs_nonempty_tu;

#endif /* !_WIN32 && !__ANDROID__ */
