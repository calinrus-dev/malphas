#ifndef MALPHAS_PAL_JOBS_H
#define MALPHAS_PAL_JOBS_H

#include "malphas_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Lock-free atomic work-stealing POSIX job pool with spin-then-park Dekker wakeup.
 * Supports up to 16 threads (15 background workers + calling thread = worker 0).
 * Optional MALPHAS_MAX_THREADS env var clamps total threads to [1, 16].
 * malphas_job_pool_dispatch matches MalphasDispatchJobsFn directly.
 */
#define MALPHAS_JOB_POOL_MAX_WORKERS 15u
#define MALPHAS_JOB_POOL_MAX_THREADS 16u

void     malphas_job_pool_init(void);
void     malphas_job_pool_dispatch(void* job_fn_ptr, void* job_ctx, uint32_t item_count, uint32_t grain_size);
void     malphas_job_pool_shutdown(void);
uint32_t malphas_job_pool_worker_count(void);
uint32_t malphas_job_pool_sleeping_count(void);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_JOBS_H */
