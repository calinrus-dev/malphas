#ifndef MALPHAS_PAL_IMPORT_H
#define MALPHAS_PAL_IMPORT_H

/* Files dropped on the Workbench window, queued until the core imports them. Only the main thread of a host uses this. */
#include "malphas_abi.h"
#include "vk_bootstrap.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
  #include <windows.h>
  #include <shellapi.h>
#endif

#define PAL_IMPORT_QUEUE_CAP 8u
#define PAL_IMPORT_PATH_CAP  512u /* with the terminator */

static struct {
    void*    renderer;
    uint32_t count;
    char     paths[PAL_IMPORT_QUEUE_CAP][PAL_IMPORT_PATH_CAP];
    char     last[PAL_IMPORT_PATH_CAP];
} g_imports;

static inline void pal_import_push(const char* path, size_t length) {
    if (length == 0u || length >= PAL_IMPORT_PATH_CAP || g_imports.count == PAL_IMPORT_QUEUE_CAP) {
        fprintf(stderr, "warn: dropped file ignored (%s)\n", g_imports.count == PAL_IMPORT_QUEUE_CAP ? "too many files" : "bad path");
        return;
    }
    memcpy(g_imports.paths[g_imports.count], path, length);
    g_imports.paths[g_imports.count++][length] = '\0';
}

static inline int32_t pal_import_glb(void* ctx, uint32_t op, void* out_import_128b) {
    (void)ctx;
    if (op == 0u) return g_imports.renderer ? (int32_t)g_imports.count : 0;
    if (op == 1u && g_imports.count != 0u) {
        memcpy(g_imports.last, g_imports.paths[0], PAL_IMPORT_PATH_CAP);
        memmove(g_imports.paths[0], g_imports.paths[1], --g_imports.count * sizeof(g_imports.paths[0]));
    }
    return malphas_vk_renderer_import_glb(g_imports.renderer, g_imports.last, (MalphasGlbImport*)out_import_128b);
}

/* Queues the local files of a text/uri-list (RFC 2483), one file://host/path per line. */
static inline void pal_import_push_uri_list(const char* text, size_t size) {
    for (size_t at = 0u, end; at < size; at = end + 1u) {
        for (end = at; end < size && text[end] != '\r' && text[end] != '\n';) ++end;
        if (end - at < 8u || memcmp(text + at, "file://", 7u) != 0) continue;
        for (at += 7u; at < end && text[at] != '/';) ++at;
        char   path[PAL_IMPORT_PATH_CAP];
        size_t n = 0u;
        for (; at < end && n < sizeof(path); ++at) {
            const int escape = text[at] == '%' && at + 2u < end && isxdigit((unsigned char)text[at + 1u]) && isxdigit((unsigned char)text[at + 2u]);
            path[n++] = escape ? (char)strtol((const char[3]){ text[at + 1u], text[at + 2u], '\0' }, NULL, 16) : text[at];
            if (escape) at += 2u;
        }
        pal_import_push(path, n);
    }
}

#if defined(_WIN32)
/* The manifest sets the process code page to UTF-8, so the ANSI call returns the path the CRT opens. */
static inline void pal_import_push_hdrop(HDROP drop) {
    const UINT count = DragQueryFileA(drop, 0xFFFFFFFFu, NULL, 0u);
    for (UINT i = 0u; i < count; ++i) {
        char path[PAL_IMPORT_PATH_CAP + 1u]; /* a longer path is cut to a length that the queue rejects */
        pal_import_push(path, DragQueryFileA(drop, i, path, (UINT)sizeof(path)));
    }
    DragFinish(drop);
}
#endif

#endif /* MALPHAS_PAL_IMPORT_H */
