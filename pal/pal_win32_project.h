#ifndef MALPHAS_PAL_WIN32_PROJECT_H
#define MALPHAS_PAL_WIN32_PROJECT_H

/*
 * Portable C11 Win32 ProjectIo + native systems DLL hot-reload state machine.
 * Mirrors pal/pal_project.h (560-byte ABI, request at offset 152) and works
 * directly with pal_watcher (ReadDirectoryChangesW) without Python.
 * Strictly portable <stdint.h> types; tested on Linux/macOS and Win64 MSVC /W4 /WX.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "malphas_abi.h"
#include "pal_asset_reload.h"
#include "vk_bootstrap.h"

#ifdef __cplusplus
extern "C" {
#endif

#define WIN32_PROJECT_UPDATES_FLAG 32u
#define WIN32_PROJECT_PATH_CAP     512u

typedef int32_t (*Win32ProjectTickFn)(uint64_t, uint64_t, uint32_t, uint64_t);

typedef struct Win32ProjectUpdateResult {
    uint8_t can_apply;
    uint8_t notice;
    char    lines[5][80];
} Win32ProjectUpdateResult;

typedef struct Win32ProjectIo {
    MalphasHostIoTable       base;
    const char*              root;
    Win32ProjectTickFn       tick;
    uint32_t                 generation;
    int32_t                  status; /* The values of ProjectIo in pal_project.h. */
    char                     message[80];
    uint8_t                  request;
    uint8_t                  busy;
    uint8_t                  changed;
    Win32ProjectUpdateResult updates;
} Win32ProjectIo;

_Static_assert(offsetof(Win32ProjectIo, request) == 152, "Win32 ProjectIo prefix mismatch");
_Static_assert(sizeof(Win32ProjectUpdateResult) == 402 && sizeof(Win32ProjectIo) == 560, "Win32 ProjectIo layout mismatch");

typedef struct Win32AssetReloadCtx {
    void*                vk_renderer;
    const MalphasVkCaps* vk_caps;
} Win32AssetReloadCtx;

static inline int32_t win32_reload_shaders_cb(void* user, const char* shader_dir, const char* changed_file) {
    (void)changed_file;
    const Win32AssetReloadCtx* ctx = (const Win32AssetReloadCtx*)user;
    return malphas_vk_renderer_reload_shaders(ctx->vk_renderer, ctx->vk_caps, shader_dir);
}

static inline int32_t win32_reload_pak_cb(void* user, const char* pak_path) {
    const Win32AssetReloadCtx* ctx = (const Win32AssetReloadCtx*)user;
    return malphas_vk_renderer_load_pak(ctx->vk_renderer, pak_path);
}

static inline MalphasAssetReloadCallbacks win32_asset_reload_callbacks(Win32AssetReloadCtx* ctx) {
    MalphasAssetReloadCallbacks cbs;
    cbs.user           = ctx;
    cbs.reload_shaders = win32_reload_shaders_cb;
    cbs.reload_pak     = win32_reload_pak_cb;
    cbs.on_event       = NULL;
    return cbs;
}

typedef struct Win32ProjectOps {
    int32_t (*stat_file)(void* ctx, const char* path, uint64_t* out_mtime, uint64_t* out_size);
    int32_t (*stage_and_load)(
        void*       ctx,
        const char* src_path,
        uint32_t    gen,
        void**      out_handle,
        char*       out_staged,
        uint32_t    staged_cap
    );
    void*   (*resolve_sym)(void* ctx, void* handle, const char* sym_name);
    void    (*unload_module)(void* ctx, void* handle, const char* staged_path);
} Win32ProjectOps;

typedef struct Win32ProjectSystems {
    struct Win32ProjectSystems* older; /* The build that this one replaced */
    void*    handle;
    uint64_t mtime;
    uint64_t file_size;
    uint32_t next_gen;
    char     staged_path[WIN32_PROJECT_PATH_CAP];
} Win32ProjectSystems;

static inline void win32_project_unload(
    Win32ProjectIo* io, Win32ProjectSystems* sys, const Win32ProjectOps* ops, void* ops_ctx
) {
    if (sys) {
        Win32ProjectSystems* older = sys->older;
        if (ops && ops->unload_module && (sys->handle || sys->staged_path[0] != '\0')) {
            ops->unload_module(ops_ctx, sys->handle, sys->staged_path);
        }
        memset(sys, 0, sizeof(*sys));
        if (older) win32_project_unload(NULL, older, ops, ops_ctx);
        free(older);
    }
    if (io) io->tick = NULL;
}

/*
 * Loads and validates a replacement project systems DLL (malphas_reload + malphas_system_tick)
 * and keeps the one that it replaces open until win32_project_unload, because state in the world can
 * need its code to free what it owns.
 */
static inline int32_t win32_project_load_library(
    Win32ProjectIo*        io,
    Win32ProjectSystems*   sys,
    const char*            dll_path,
    MalphasHostTable*      host,
    const Win32ProjectOps* ops,
    void*                  ops_ctx
) {
    if (!io || !sys || !dll_path || dll_path[0] == '\0' || !host || !host->frame_state ||
        !ops || !ops->stat_file || !ops->stage_and_load || !ops->resolve_sym || !ops->unload_module) {
        return -1;
    }
    uint64_t mtime = 0ULL, fsize = 0ULL;
    if (ops->stat_file(ops_ctx, dll_path, &mtime, &fsize) != 0 || fsize == 0ULL) {
        return -1;
    }

    void* next_handle = NULL;
    char next_staged[WIN32_PROJECT_PATH_CAP];
    memset(next_staged, 0, sizeof(next_staged));
    const uint32_t gen = sys->next_gen++;
    if (ops->stage_and_load(ops_ctx, dll_path, gen, &next_handle, next_staged, WIN32_PROJECT_PATH_CAP) != 0 ||
        !next_handle) {
        if (next_handle || next_staged[0] != '\0') {
            ops->unload_module(ops_ctx, next_handle, next_staged);
        }
        io->status = -2;
        return -2;
    }

    void* s_reload = ops->resolve_sym(ops_ctx, next_handle, "malphas_reload");
    void* s_tick   = ops->resolve_sym(ops_ctx, next_handle, "malphas_system_tick");
    if (!s_reload || !s_tick) {
        ops->unload_module(ops_ctx, next_handle, next_staged);
        io->status = -2;
        return -3;
    }

    MalphasReloadFn reload_fn;
    Win32ProjectTickFn tick_fn;
    memcpy(&reload_fn, &s_reload, sizeof(reload_fn));
    memcpy(&tick_fn, &s_tick, sizeof(tick_fn));
    if (reload_fn(host, host->frame_state->world_state_ptr) != 0) {
        ops->unload_module(ops_ctx, next_handle, next_staged);
        io->status = -2;
        return -4;
    }

    if (sys->handle) {
        Win32ProjectSystems* older = (Win32ProjectSystems*)malloc(sizeof(*older));
        if (older) *older = *sys; /* Without memory, the DLL stays open and its copy on disk */
        sys->older = older;
    }
    sys->handle    = next_handle;
    sys->mtime     = mtime;
    sys->file_size = fsize;
    memcpy(sys->staged_path, next_staged, sizeof(sys->staged_path));
    io->generation += 1u;
    io->tick        = tick_fn;
    io->status      = 0;
    return 0;
}

/* Hot-reloads dll_path only when its stat mtime/size changed (returns 1 swapped, 0 unchanged, <0 rejected). */
static inline int32_t win32_project_try_reload_library(
    Win32ProjectIo*        io,
    Win32ProjectSystems*   sys,
    const char*            dll_path,
    MalphasHostTable*      host,
    const Win32ProjectOps* ops,
    void*                  ops_ctx
) {
    if (!io || !sys || !dll_path || dll_path[0] == '\0' || !ops || !ops->stat_file) return 0;
    uint64_t mtime = 0ULL, fsize = 0ULL;
    if (ops->stat_file(ops_ctx, dll_path, &mtime, &fsize) != 0 || fsize == 0ULL) return 0;
    if (sys->handle && mtime == sys->mtime && fsize == sys->file_size) return 0;
    const int32_t rc = win32_project_load_library(io, sys, dll_path, host, ops, ops_ctx);
    return (rc == 0) ? 1 : rc;
}

/* Refreshes a staged systems directory (`<stage>/ready` + `<stage>/systems-<gen>.dll`). */
static inline int32_t win32_project_refresh_stage(
    Win32ProjectIo*        io,
    Win32ProjectSystems*   sys,
    const char*            stage,
    MalphasHostTable*      host,
    const Win32ProjectOps* ops,
    void*                  ops_ctx
) {
    if (!io || !sys || !stage || stage[0] == '\0') return 0;
    if (io->generation == 0u) io->status = 1;
    char path[WIN32_PROJECT_PATH_CAP];
    if (snprintf(path, sizeof(path), "%s/ready", stage) >= (int)sizeof(path)) return 0;
    FILE* file = fopen(path, "r");
    if (!file) return 0;
    uint32_t generation = 0u;
    int32_t st = 0;
    if (fscanf(file, "%u %d\n", &generation, &st) != 2 || generation <= io->generation) {
        fclose(file);
        return 0;
    }
    if (!fgets(io->message, (int)sizeof(io->message), file)) io->message[0] = '\0';
    io->message[strcspn(io->message, "\r\n")] = '\0';
    fclose(file);
    if (st != 0) {
        io->generation = generation;
        io->status = -1;
        return -1;
    }
    if (snprintf(path, sizeof(path), "%s/systems-%u.dll", stage, generation) >= (int)sizeof(path)) {
        io->generation = generation;
        io->status = -2;
        return -2;
    }
    io->status = -2; /* A missing DLL returns before load_library sets a status. */
    const int32_t rc = win32_project_load_library(io, sys, path, host, ops, ops_ctx);
    io->generation = generation;
    return (rc == 0) ? 1 : rc;
}

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_WIN32_PROJECT_H */
