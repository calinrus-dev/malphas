#if defined(__ANDROID__)

#include <android/log.h>
#include <sys/mman.h>
#include <string.h>
#include "malphas_abi.h"
#include "vk_bootstrap.h"

static void* android_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    void* p = mmap(NULL, (size_t)size_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
}

static void android_free_pages(void* ptr, uint64_t size_bytes) {
    if (ptr && size_bytes > 0ULL) munmap(ptr, (size_t)size_bytes);
}

static void android_dispatch_jobs(void* job_fn_ptr, void* job_ctx, uint32_t item_count, uint32_t grain_size) {
    if (!job_fn_ptr || item_count == 0u) return;
    MalphasJobFn fn = (MalphasJobFn)job_fn_ptr;
    const uint32_t step = grain_size == 0u ? item_count : grain_size;
    for (uint32_t i = 0; i < item_count; i += step) {
        const uint32_t end = (i + step < item_count) ? (i + step) : item_count;
        fn(job_ctx, i, end, 0u);
    }
}

static int32_t android_register_schema(const void* schema_ptr, uint32_t count) {
    (void)schema_ptr;
    return (int32_t)count;
}

static void android_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    (void)level;
    if (utf8_ptr && byte_len > 0u) {
        __android_log_print(ANDROID_LOG_INFO, "Malphas", "%.*s", (int)byte_len, utf8_ptr);
    }
}

MALPHAS_EXPORT void malphas_android_init_host(
    MalphasHostTable* host,
    MalphasVkCaps* vk_caps,
    MalphasFrameState* frame,
    MalphasVkRuntime* vk_rt
) {
    memset(frame, 0, sizeof(*frame));
    memset(host, 0, sizeof(*host));
    malphas_vk_probe(vk_rt, vk_caps);

    host->abi_version     = MALPHAS_ABI_VERSION;
    host->platform_id     = MALPHAS_PLATFORM_ANDROID;
    host->alloc_pages     = android_alloc_pages;
    host->free_pages      = android_free_pages;
    host->dispatch_jobs   = android_dispatch_jobs;
    host->register_schema = android_register_schema;
    host->log_msg         = android_log_msg;
    host->vk_caps         = vk_caps;
    host->frame_state     = frame;
}

#else

typedef int malphas_pal_android_nonempty_tu;

#endif /* __ANDROID__ */
