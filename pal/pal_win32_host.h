/*
 * pal_win32_host.h: Win32 host callbacks for pages, schemas, log and file reads.
 */
#ifndef PAL_WIN32_HOST_H
#define PAL_WIN32_HOST_H

#include <windows.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include "malphas_abi.h"
#include "pal_resource.h"

#define WIN32_MAX_REGISTERED_SCHEMAS 32u

static MalphasComponentSchema g_win32_schemas[WIN32_MAX_REGISTERED_SCHEMAS];
static uint32_t g_win32_schema_count = 0u;
static int32_t  g_win32_schema_validating_reload = 0;
static MalphasResourceRoots g_resources = { NULL, NULL };

/* Pages held by the core and the project systems, which allocate from any thread. */
static volatile LONG64 g_live_page_allocs;
static volatile LONG64 g_live_page_bytes;
static volatile LONG64 g_total_page_allocs;
static volatile LONG64 g_total_page_frees;

static inline void* host_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    void* p = VirtualAlloc(NULL, (SIZE_T)size_bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!p) return NULL;
    (void)InterlockedIncrement64(&g_total_page_allocs);
    (void)InterlockedIncrement64(&g_live_page_allocs);
    (void)InterlockedExchangeAdd64(&g_live_page_bytes, (LONG64)size_bytes);
    return p;
}

static inline void host_free_pages(void* ptr, uint64_t size_bytes) {
    if (!ptr || !VirtualFree(ptr, 0, MEM_RELEASE)) return;
    (void)InterlockedIncrement64(&g_total_page_frees);
    (void)InterlockedDecrement64(&g_live_page_allocs);
    (void)InterlockedExchangeAdd64(&g_live_page_bytes, -(LONG64)size_bytes);
}

/* Same check and exit code as in pal_posix_host.h. */
static inline int32_t host_check_page_leaks(const char* strict) {
    const int64_t allocs = g_live_page_allocs, bytes = g_live_page_bytes;
    if (allocs == 0 && bytes == 0) return 0;
    fprintf(stderr, "LEAK PAL PAGES | live_allocs=%" PRId64 " live_bytes=%" PRId64 " allocs=%" PRId64 " frees=%" PRId64 "\n",
            allocs, bytes, (int64_t)g_total_page_allocs, (int64_t)g_total_page_frees);
    return strict && strcmp(strict, "1") == 0 ? 6 : 0;
}

static inline int32_t host_register_schema(const void* schema_ptr, uint32_t count) {
    if (!schema_ptr || count == 0u || count > WIN32_MAX_REGISTERED_SCHEMAS) return -1;
    const MalphasComponentSchema* incoming = (const MalphasComponentSchema*)schema_ptr;
    for (uint32_t i = 0u; i < count; ++i) {
        if (incoming[i].schema_hash == 0ULL || incoming[i].element_size == 0u) return -1;
    }
    if (g_win32_schema_validating_reload && g_win32_schema_count > 0u) {
        if (count != g_win32_schema_count) return -2;
        for (uint32_t i = 0u; i < count; ++i) {
            if (incoming[i].schema_hash != g_win32_schemas[i].schema_hash ||
                incoming[i].element_size != g_win32_schemas[i].element_size ||
                incoming[i].alignment != g_win32_schemas[i].alignment) {
                return -2;
            }
        }
        return (int32_t)count;
    }
    memcpy(g_win32_schemas, incoming, (size_t)count * sizeof(MalphasComponentSchema));
    g_win32_schema_count = count;
    return (int32_t)count;
}

static inline void host_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    (void)level;
    if (utf8_ptr && byte_len > 0u) {
        fwrite(utf8_ptr, 1u, (size_t)byte_len, stdout);
        fputc('\n', stdout);
        fflush(stdout);
    }
}

static inline HANDLE host_open_readonly(const char* path) {
    return CreateFileA(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
}

static inline HANDLE host_open_readonly_resource(const char* path) {
    HANDLE h = host_open_readonly(path);
    char alt[MALPHAS_RESOURCE_PATH_CAP];
    for (uint32_t n = 0u; h == INVALID_HANDLE_VALUE && n < 2u; ++n) {
        if (malphas_resource_candidate(&g_resources, path, n, alt)) h = host_open_readonly(alt);
    }
    return h;
}

static inline int32_t host_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    HANDLE h = host_open_readonly_resource(path);
    if (h == INVALID_HANDLE_VALUE) return -1;
    LARGE_INTEGER li;
    if (!GetFileSizeEx(h, &li) || li.QuadPart < 0) {
        CloseHandle(h);
        return -1;
    }
    const uint64_t fsz = (uint64_t)li.QuadPart;
    *out_size = fsz;
    if (!out_buf) {
        CloseHandle(h);
        return 0;
    }
    if (fsz > max_bytes) {
        CloseHandle(h);
        return -2;
    }
    uint8_t* dst = (uint8_t*)out_buf;
    uint64_t off = 0ULL;
    while (off < fsz) {
        const DWORD chunk = (fsz - off > 0x40000000ULL) ? 0x40000000u : (DWORD)(fsz - off);
        DWORD got = 0u;
        if (!ReadFile(h, dst + off, chunk, &got, NULL)) {
            CloseHandle(h);
            return -3;
        }
        if (got == 0u) break;
        off += (uint64_t)got;
    }
    CloseHandle(h);
    *out_size = off;
    return (off == fsz) ? 0 : -4;
}

#endif /* PAL_WIN32_HOST_H */
