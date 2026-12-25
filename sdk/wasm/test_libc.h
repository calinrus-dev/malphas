/* The libc subset used by the SDK C tests. `run_c_test.mjs` prints. */
#pragma once
#include <stddef.h>
#include <stdint.h>

#define NAN __builtin_nanf("")
#define INFINITY __builtin_inff()
#define fabsf __builtin_fabsf
#define memcpy __builtin_memcpy
#define memset __builtin_memset

void *malphas_alloc(uint64_t bytes);
void malphas_free(void *ptr);
void host_log(const char *format, __builtin_va_list args);

#define malloc(bytes) malphas_alloc(bytes)
#define aligned_alloc(align, bytes) ((align) <= 64 ? malphas_alloc(bytes) : NULL)
#define free malphas_free

#define fprintf(stream, ...) log_line(__VA_ARGS__)
#define printf log_line

__attribute__((format(__printf__, 1, 2))) static inline void log_line(const char *format, ...)
{
    __builtin_va_list args;
    __builtin_va_start(args, format);
    host_log(format, args);
    __builtin_va_end(args);
}

static inline int memcmp(const void *a, const void *b, size_t bytes)
{
    const unsigned char *x = a, *y = b;
    for (size_t i = 0; i < bytes; i++) {
        if (x[i] != y[i]) return x[i] - y[i];
    }
    return 0;
}

static inline int strcmp(const char *a, const char *b)
{
    while (*a && *a == *b) a++, b++;
    return (unsigned char)*a - (unsigned char)*b;
}

static uint32_t rand_state = 1;

static inline void srand(uint32_t seed)
{
    rand_state = seed;
}

static inline int rand(void)
{
    rand_state = rand_state * 1103515245u + 12345u;
    return (int)(rand_state >> 16 & 0x7fff);
}
