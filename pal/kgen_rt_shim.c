#if defined(MALPHAS_WIN64_FREESTANDING_DLL)

#include <stddef.h>
#include <stdint.h>

/*
 * Freestanding Win64 COFF runtime shim for cross-linked malphas_core.dll
 * (/NOENTRY, zero CRT/ucrtbase dependency, zero Windows SDK headers required).
 */
int _fltused = 0;

void* memcpy(void* dst, const void* src, size_t n) {
    uint8_t* d = (uint8_t*)dst;
    const uint8_t* s = (const uint8_t*)src;
    for (size_t i = 0u; i < n; ++i) d[i] = s[i];
    return dst;
}

void* memmove(void* dst, const void* src, size_t n) {
    uint8_t* d = (uint8_t*)dst;
    const uint8_t* s = (const uint8_t*)src;
    if (d < s) {
        for (size_t i = 0u; i < n; ++i) d[i] = s[i];
    } else if (d > s) {
        for (size_t i = n; i > 0u; --i) d[i - 1u] = s[i - 1u];
    }
    return dst;
}

void* memset(void* dst, int c, size_t n) {
    uint8_t* d = (uint8_t*)dst;
    const uint8_t v = (uint8_t)c;
    for (size_t i = 0u; i < n; ++i) d[i] = v;
    return dst;
}

/* Windows x64 ABI __chkstk: probes stack guard pages in 4 KiB steps without clobbering RAX/flags */
__attribute__((naked)) void __chkstk(void) {
    __asm__ volatile(
        "subq  $0x10, %rsp\n"
        "movq  %r10, (%rsp)\n"
        "movq  %r11, 8(%rsp)\n"
        "xorq  %r11, %r11\n"
        "leaq  0x18(%rsp), %r10\n"
        "subq  %rax, %r10\n"
        "cmovbq %r11, %r10\n"
        "movq  %gs:0x10, %r11\n"
        "cmpq  %r11, %r10\n"
        "jae   2f\n"
        "andq  $-4096, %r10\n"
        "1:\n"
        "leaq  -4096(%r11), %r11\n"
        "testb $0, (%r11)\n"
        "cmpq  %r10, %r11\n"
        "jne   1b\n"
        "2:\n"
        "movq  (%rsp), %r10\n"
        "movq  8(%rsp), %r11\n"
        "addq  $0x10, %rsp\n"
        "retq\n"
    );
}

#else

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

#endif /* MALPHAS_WIN64_FREESTANDING_DLL */
