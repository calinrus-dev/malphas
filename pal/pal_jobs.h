#ifndef MALPHAS_PAL_JOBS_H
#define MALPHAS_PAL_JOBS_H

/*
 * Thin forwarding adapter over deps/stolas/pal/stolas_jobs.h.
 * Clamps Malphas pool size to [1, 16] threads and honors MALPHAS_MAX_THREADS
 * (falling back to STOLAS_MAX_THREADS or the CPU count, affinity-aware on Linux).
 */
#include "malphas_abi.h"
#include "stolas_jobs.h"
#include <stdlib.h>
#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #if defined(__linux__)
    #include <sched.h>
  #endif
  #include <unistd.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_JOB_POOL_MAX_WORKERS 15u
#define MALPHAS_JOB_POOL_MAX_THREADS 16u

static inline uint32_t malphas_parse_max_threads_env(const char* env) {
    if (!env || env[0] == '\0') return 0u;
    const char* p = env;
    while (*p == ' ' || *p == '\t') ++p;
    int32_t neg = 0;
    if (*p == '-') {
        neg = 1;
        ++p;
    } else if (*p == '+') {
        ++p;
    }
    if (*p < '0' || *p > '9') return 0u;
    uint64_t acc = 0ULL;
    while (*p >= '0' && *p <= '9') {
        if (acc < 1000000ULL) {
            acc = acc * 10ULL + (uint64_t)(*p - '0');
        }
        ++p;
    }
    if (*p != '\0') return 0u;
    if (neg || acc <= 1ULL) return 1u;
    if (acc >= (uint64_t)MALPHAS_JOB_POOL_MAX_THREADS) {
        return MALPHAS_JOB_POOL_MAX_THREADS;
    }
    return (uint32_t)acc;
}

static inline int64_t malphas_detect_cpu_count(void) {
#if defined(__linux__) && defined(CPU_COUNT)
    cpu_set_t set;
    CPU_ZERO(&set);
    if (sched_getaffinity(0, sizeof(set), &set) == 0) {
        int count = CPU_COUNT(&set);
        if (count > 0) return (int64_t)count;
    }
#endif
#if defined(_WIN32)
    return (int64_t)GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
#elif defined(_SC_NPROCESSORS_ONLN)
    return (int64_t)sysconf(_SC_NPROCESSORS_ONLN);
#else
    return 2;
#endif
}

static inline void malphas_job_pool_init(void) {
#if defined(_MSC_VER)
    /* MSVC rejects getenv under /W4 /WX (C4996). */
    char*  env = NULL;
    size_t env_len = 0u;
    (void)_dupenv_s(&env, &env_len, "MALPHAS_MAX_THREADS");
    if (!env || env[0] == '\0') {
        free(env);
        (void)_dupenv_s(&env, &env_len, "STOLAS_MAX_THREADS");
    }
    uint32_t desired = malphas_parse_max_threads_env(env);
    free(env);
#else
    const char* env = getenv("MALPHAS_MAX_THREADS");
    if (!env || env[0] == '\0') {
        env = getenv("STOLAS_MAX_THREADS");
    }
    uint32_t desired = malphas_parse_max_threads_env(env);
#endif
    if (desired == 0u) {
        int64_t ncpu = malphas_detect_cpu_count();
        if (ncpu >= (int64_t)MALPHAS_JOB_POOL_MAX_THREADS) {
            desired = MALPHAS_JOB_POOL_MAX_THREADS;
        } else if (ncpu > 1) {
            desired = (uint32_t)ncpu;
        } else {
            desired = 2u;
        }
    }
    stolas_job_pool_init_with_threads(desired);
}

static inline void malphas_job_pool_dispatch(
    void*    job_fn_ptr,
    void*    job_ctx,
    uint32_t item_count,
    uint32_t grain_size
) {
    if (stolas_job_pool_worker_count() == 0u) {
        malphas_job_pool_init();
    }
    stolas_job_pool_dispatch(job_fn_ptr, job_ctx, item_count, grain_size);
}

#define malphas_job_pool_shutdown       stolas_job_pool_shutdown
#define malphas_job_pool_worker_count   stolas_job_pool_worker_count
#define malphas_job_pool_sleeping_count stolas_job_pool_sleeping_count

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_JOBS_H */
