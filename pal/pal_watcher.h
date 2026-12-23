#ifndef MALPHAS_PAL_WATCHER_H
#define MALPHAS_PAL_WATCHER_H

/*
 * Native non-blocking filesystem AssetWatcher in strict C11.
 *   - Linux:   inotify (IN_NONBLOCK | IN_CLOEXEC) + epoll wake fd
 *   - Windows: ReadDirectoryChangesW (OVERLAPPED async I/O)
 *   - macOS:   stat-snapshot directory diff fallback
 *
 * Drives zero-Python hot-reload for project systems (.mojo), shaders
 * (.slang/.spv), and scenes/assets (.mscene/.mpak/.glb/.gltf/.png/.ktx2).
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_WATCH_MAX_DIRS            16u
#define MALPHAS_WATCH_NAME_MAX            240u
#define MALPHAS_WATCH_PATH_MAX            512u
#define MALPHAS_WATCH_DEFAULT_DEBOUNCE_MS 40u

/* Event change bitmask */
#define MALPHAS_WATCH_CREATED             1u
#define MALPHAS_WATCH_MODIFIED            2u
#define MALPHAS_WATCH_DELETED             4u
#define MALPHAS_WATCH_RENAMED             8u
#define MALPHAS_WATCH_RESCAN              16u /* changes were lost: re-read the directory, name is empty */

/* Classified asset category */
#define MALPHAS_WATCH_KIND_OTHER          0u
#define MALPHAS_WATCH_KIND_SYSTEM         1u  /* .mojo */
#define MALPHAS_WATCH_KIND_SHADER         2u  /* .slang, .spv */
#define MALPHAS_WATCH_KIND_ASSET          3u  /* .mscene, .mpak, .glb, .gltf, .png, .ktx2, .hdr, .exr, .wav, .ogg, .mui */

typedef struct MalphasWatchEvent {
    uint32_t mask;
    uint32_t kind;
    uint32_t watch_id;
    uint32_t name_len;
    char     name[MALPHAS_WATCH_NAME_MAX];
} MalphasWatchEvent;

typedef struct MalphasAssetWatcher MalphasAssetWatcher;

MalphasAssetWatcher* malphas_watcher_create(void);
void                 malphas_watcher_destroy(MalphasAssetWatcher* w);
int32_t              malphas_watcher_add_dir(MalphasAssetWatcher* w, const char* dir_path);
int32_t              malphas_watcher_add_dir_kind(
    MalphasAssetWatcher* w,
    const char*          dir_path,
    uint32_t             default_kind
);
uint32_t             malphas_watcher_dir_count(const MalphasAssetWatcher* w);
const char*          malphas_watcher_dir_path(const MalphasAssetWatcher* w, uint32_t watch_id);
uint32_t             malphas_watcher_dir_kind(const MalphasAssetWatcher* w, uint32_t watch_id);
int32_t              malphas_watcher_join_path(
    const MalphasAssetWatcher* w,
    const MalphasWatchEvent*   ev,
    char*                      out_path,
    uint32_t                   out_cap
);
int32_t              malphas_watcher_wake_fd(const MalphasAssetWatcher* w);
void                 malphas_watcher_set_debounce_ms(MalphasAssetWatcher* w, uint32_t debounce_ms);
uint32_t             malphas_watcher_debounce_ms(const MalphasAssetWatcher* w);
uint32_t             malphas_watcher_pending_count(const MalphasAssetWatcher* w);
int32_t              malphas_watcher_next_timeout_ms(const MalphasAssetWatcher* w, uint64_t now_ms);
uint64_t             malphas_watcher_now_ms(void);
uint32_t             malphas_watcher_drain_os(MalphasAssetWatcher* w, uint64_t now_ms);
#if defined(_WIN32)
/* Event handles that signal pending changes, for the host's idle wait. Returns how many were written. */
uint32_t             malphas_watcher_wait_handles(const MalphasAssetWatcher* w, void* out[MALPHAS_WATCH_MAX_DIRS]);
#endif
uint32_t             malphas_watcher_poll_at(
    MalphasAssetWatcher* w,
    uint64_t             now_ms,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
);
uint32_t             malphas_watcher_poll(
    MalphasAssetWatcher* w,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
);
uint32_t             malphas_watcher_flush(
    MalphasAssetWatcher* w,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
);
uint32_t             malphas_watcher_should_ignore_name(const char* name);
uint32_t             malphas_watcher_classify_path(const char* name);
const char*          malphas_watcher_kind_name(uint32_t kind);
const char*          malphas_watcher_backend_name(void);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_WATCHER_H */
