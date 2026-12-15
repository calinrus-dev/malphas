#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "malphas_abi.h"
#include <stdlib.h>

#if defined(_WIN32)
  #include <malloc.h>
#endif

/*
 * Satisfies residual aligned heap hooks emitted by freestanding Mojo stdlib
 * containers without requiring libKGENCompilerRTShared on Win64 or Android.
 */
MALPHAS_EXPORT void* KGEN_CompilerRT_AlignedAlloc(size_t alignment, size_t size) {
    const size_t eff_align = alignment < 64u ? 64u : alignment;
    const size_t eff_size  = size == 0u ? 64u : ((size + eff_align - 1u) & ~(eff_align - 1u));
#if defined(_WIN32)
    return _aligned_malloc(eff_size, eff_align);
#else
    void* ptr = NULL;
    if (posix_memalign(&ptr, eff_align, eff_size) != 0) {
        return NULL;
    }
    return ptr;
#endif
}

MALPHAS_EXPORT void KGEN_CompilerRT_AlignedFree(void* ptr) {
    if (!ptr) {
        return;
    }
#if defined(_WIN32)
    _aligned_free(ptr);
#else
    free(ptr);
#endif
}
