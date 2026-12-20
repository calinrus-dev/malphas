#ifndef MALPHAS_PAL_WATCHER_H
#define MALPHAS_PAL_WATCHER_H

/*
 * Native non-blocking filesystem AssetWatcher in strict C11.
 *   - Linux:   inotify (IN_NONBLOCK | IN_CLOEXEC)
 *   - Windows: ReadDirectoryChangesW (OVERLAPPED async I/O)
 *   - macOS:   stat-snapshot directory diff fallback
 *
 * Designed to drive zero-Python hot-reload for project systems (.mojo),
 * shaders (.slang/.spv), and scenes/assets (.mscene/.mpak/.glb/.gltf).
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MALPHAS_WATCH_MAX_DIRS      16u
#define MALPHAS_WATCH_NAME_MAX      240u

/* Event change bitmask */
#define MALPHAS_WATCH_CREATED       1u
#define MALPHAS_WATCH_MODIFIED      2u
#define MALPHAS_WATCH_DELETED       4u
#define MALPHAS_WATCH_RENAMED       8u

/* Classified asset category */
#define MALPHAS_WATCH_KIND_OTHER    0u
#define MALPHAS_WATCH_KIND_SYSTEM   1u  /* .mojo */
#define MALPHAS_WATCH_KIND_SHADER   2u  /* .slang, .spv */
#define MALPHAS_WATCH_KIND_ASSET    3u  /* .mscene, .mpak, .glb, .gltf, .png, .ktx2 */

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
uint32_t             malphas_watcher_poll(
    MalphasAssetWatcher* w,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
);
uint32_t             malphas_watcher_classify_path(const char* name);
const char*          malphas_watcher_backend_name(void);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_WATCHER_H */
