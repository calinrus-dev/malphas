#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_watcher.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__linux__)
  #include <errno.h>
  #include <sys/inotify.h>
  #include <sys/stat.h>
  #include <time.h>
  #include <unistd.h>
#elif defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #include <dirent.h>
  #include <sys/stat.h>
  #include <time.h>
#endif

#define WATCH_PENDING_CAP 64u
#define WATCH_RETRY_MS    500u /* a watched directory is gone and may be created again */

typedef struct PendingWatchItem {
    MalphasWatchEvent ev;
    uint64_t          last_seen_ms;
} PendingWatchItem;

typedef struct WatchCommon {
    uint32_t         dir_count;
    uint32_t         debounce_ms;
    uint32_t         pending_count;
    uint32_t         lost_dirs;   /* bit per watch id that owes a RESCAN event */
    uint32_t         broken_dirs; /* bit per watch id whose OS watch is gone */
    uint64_t         lost_ms;
    uint32_t         dir_kinds[MALPHAS_WATCH_MAX_DIRS];
    char             dir_paths[MALPHAS_WATCH_MAX_DIRS][MALPHAS_WATCH_PATH_MAX];
    PendingWatchItem pending[WATCH_PENDING_CAP];
} WatchCommon;

/* dot is the last '.' of a name and len the bytes from there; ext is lowercase. */
static inline int ext_is(const char* dot, size_t len, const char* ext) {
    if (len != strlen(ext)) return 0;
    for (size_t i = 1u; i < len; ++i) {
        if (tolower((unsigned char)dot[i]) != ext[i]) return 0;
    }
    return 1;
}

static size_t normalize_dir_path(const char* src, char* dst, size_t cap) {
    if (!src || !src[0] || !dst || cap < 2u) return 0u;
    size_t n = strlen(src);
    while (n > 1u && (src[n - 1u] == '/' || src[n - 1u] == '\\')) --n;
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
    return n;
}

uint32_t malphas_watcher_should_ignore_name(const char* name) {
    if (!name || !name[0]) return 1u;
    /* Ignore dotfiles, Emacs autosaves/locks, Vim probes, and backup/temp artifacts. */
    if (name[0] == '.' || name[0] == '#') return 1u;
    size_t len = strlen(name);
    if (name[len - 1u] == '~') return 1u;
    if (strcmp(name, "4913") == 0) return 1u;
    const char* dot = strrchr(name, '.');
    if (!dot) return 0u;
    if (strstr(name, ".tmp.") != NULL) return 1u;
    len -= (size_t)(dot - name);
    if (ext_is(dot, len, ".swp") || ext_is(dot, len, ".swo") ||
        ext_is(dot, len, ".swx") || ext_is(dot, len, ".tmp") ||
        ext_is(dot, len, ".temp") || ext_is(dot, len, ".part") ||
        ext_is(dot, len, ".crdownload") || ext_is(dot, len, ".bak") ||
        ext_is(dot, len, ".orig") || ext_is(dot, len, ".lock") ||
        ext_is(dot, len, ".new")) {
        return 1u;
    }
    return 0u;
}

uint32_t malphas_watcher_classify_path(const char* name) {
    const char* dot = name ? strrchr(name, '.') : NULL;
    if (!dot) return MALPHAS_WATCH_KIND_OTHER;
    size_t len = strlen(dot);
    if (ext_is(dot, len, ".mojo")) return MALPHAS_WATCH_KIND_SYSTEM;
    if (ext_is(dot, len, ".slang") || ext_is(dot, len, ".spv")) {
        return MALPHAS_WATCH_KIND_SHADER;
    }
    if (ext_is(dot, len, ".mscene") || ext_is(dot, len, ".mpak") ||
        ext_is(dot, len, ".glb") || ext_is(dot, len, ".gltf") ||
        ext_is(dot, len, ".png") || ext_is(dot, len, ".ktx2") ||
        ext_is(dot, len, ".hdr") || ext_is(dot, len, ".exr") ||
        ext_is(dot, len, ".wav") || ext_is(dot, len, ".ogg") ||
        ext_is(dot, len, ".mui")) {
        return MALPHAS_WATCH_KIND_ASSET;
    }
    return MALPHAS_WATCH_KIND_OTHER;
}

const char* malphas_watcher_kind_name(uint32_t kind) {
    switch (kind) {
        case MALPHAS_WATCH_KIND_SYSTEM: return "system";
        case MALPHAS_WATCH_KIND_SHADER: return "shader";
        case MALPHAS_WATCH_KIND_ASSET:  return "asset";
        default:                        return "other";
    }
}

uint64_t malphas_watcher_now_ms(void) {
#if defined(_WIN32)
    return (uint64_t)GetTickCount64();
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
#endif
}

static int32_t find_existing_dir(const WatchCommon* c, const char* norm_path) {
    for (uint32_t i = 0u; i < c->dir_count; ++i) {
        if (strcmp(c->dir_paths[i], norm_path) == 0) return (int32_t)i;
    }
    return -1;
}

static void mark_lost(WatchCommon* c, uint32_t dirs, uint64_t now_ms) {
    c->lost_dirs |= dirs;
    c->lost_ms = now_ms;
}

static uint32_t push_pending_event(
    WatchCommon* c,
    uint32_t     watch_id,
    uint32_t     mask,
    const char*  name,
    uint64_t     now_ms
) {
    if (!c || mask == 0u || malphas_watcher_should_ignore_name(name)) return 0u;
    size_t nlen = strlen(name);
    if (nlen >= MALPHAS_WATCH_NAME_MAX) nlen = MALPHAS_WATCH_NAME_MAX - 1u;

    /* Newest first: one save reports several events back to back. */
    for (uint32_t i = c->pending_count; i-- > 0u;) {
        MalphasWatchEvent* pe = &c->pending[i].ev;
        if (pe->watch_id == watch_id && pe->name_len == (uint32_t)nlen &&
            memcmp(pe->name, name, nlen) == 0) {
            pe->mask |= mask;
            c->pending[i].last_seen_ms = now_ms;
            return 1u;
        }
    }
    if (c->pending_count >= WATCH_PENDING_CAP) {
        mark_lost(c, 1u << watch_id, now_ms);
        return 1u;
    }
    PendingWatchItem* item = &c->pending[c->pending_count++];
    memset(item, 0, sizeof(*item));
    item->ev.mask     = mask;
    item->ev.kind     = malphas_watcher_classify_path(name);
    item->ev.watch_id = watch_id;
    item->ev.name_len = (uint32_t)nlen;
    memcpy(item->ev.name, name, nlen);
    item->ev.name[nlen] = '\0';
    item->last_seen_ms  = now_ms;
    return 1u;
}

static uint64_t debounce_remaining(const WatchCommon* c, uint64_t seen_ms, uint64_t now_ms) {
    const uint64_t deadline = seen_ms + (uint64_t)c->debounce_ms;
    return now_ms >= deadline ? 0ULL : deadline - now_ms;
}

static uint32_t flush_pending_events(
    WatchCommon*       c,
    uint64_t           now_ms,
    MalphasWatchEvent* out_events,
    uint32_t           cap,
    int                force_all
) {
    if (!c || !out_events || cap == 0u) return 0u;
    uint32_t emitted = 0u;
    uint32_t keep = 0u;
    for (uint32_t i = 0u; i < c->pending_count; ++i) {
        const PendingWatchItem* item = &c->pending[i];
        int ready = force_all || (c->debounce_ms == 0u);
        if (!ready && now_ms >= item->last_seen_ms &&
            (now_ms - item->last_seen_ms) >= (uint64_t)c->debounce_ms) {
            ready = 1;
        }
        if (ready && emitted < cap) {
            out_events[emitted++] = item->ev;
        } else {
            if (keep != i) c->pending[keep] = c->pending[i];
            ++keep;
        }
    }
    c->pending_count = keep;
    if (c->lost_dirs != 0u && (force_all || debounce_remaining(c, c->lost_ms, now_ms) == 0ULL)) {
        for (uint32_t d = 0u; d < c->dir_count && emitted < cap; ++d) {
            if ((c->lost_dirs & (1u << d)) == 0u) continue;
            MalphasWatchEvent* ev = &out_events[emitted++];
            memset(ev, 0, sizeof(*ev));
            ev->mask     = MALPHAS_WATCH_RESCAN;
            ev->kind     = c->dir_kinds[d];
            ev->watch_id = d;
            c->lost_dirs &= ~(1u << d);
        }
    }
    return emitted;
}

/* =========================================================================
 * Backend 1: Linux inotify (non-blocking, epoll-ready, zero polling CPU)
 * ========================================================================= */
#if defined(__linux__)

struct MalphasAssetWatcher {
    WatchCommon common;
    int         fd;
    int         wds[MALPHAS_WATCH_MAX_DIRS];
    struct stat ids[MALPHAS_WATCH_MAX_DIRS]; /* which directory each watch is on */
};

#define WATCH_ENTRY_MASK (IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO)
#define WATCH_INOTIFY_MASK (WATCH_ENTRY_MASK | IN_CLOSE_WRITE | IN_MODIFY)

/* A deleted or renamed directory can stay silent (another process may hold it open), so its parent is
 * watched too: that wakes the idle wait, and drain_os then compares what the path names. */
static int watch_dir(int fd, const char* dir, struct stat* id) {
    char parent[MALPHAS_WATCH_PATH_MAX];
    snprintf(parent, sizeof(parent), "%s", dir);
    char* slash = strrchr(parent, '/');
    if (!slash) strcpy(parent, ".");
    else slash[slash == parent] = '\0';
    (void)inotify_add_watch(fd, parent, WATCH_ENTRY_MASK | IN_MASK_ADD);
    if (stat(dir, id) != 0) return -1;
    return inotify_add_watch(fd, dir, WATCH_INOTIFY_MASK | IN_MASK_ADD);
}

const char* malphas_watcher_backend_name(void) { return "inotify"; }

int32_t malphas_watcher_wake_fd(const MalphasAssetWatcher* w) {
    return (w && w->fd >= 0) ? (int32_t)w->fd : -1;
}

MalphasAssetWatcher* malphas_watcher_create(void) {
    int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (fd < 0) return NULL;
    MalphasAssetWatcher* w = (MalphasAssetWatcher*)calloc(1u, sizeof(*w));
    if (!w) {
        close(fd);
        return NULL;
    }
    w->fd = fd;
    for (uint32_t i = 0u; i < MALPHAS_WATCH_MAX_DIRS; ++i) w->wds[i] = -1;
    return w;
}

void malphas_watcher_destroy(MalphasAssetWatcher* w) {
    if (!w) return;
    if (w->fd >= 0) close(w->fd);
    free(w);
}

int32_t malphas_watcher_add_dir_kind(MalphasAssetWatcher* w, const char* dir_path, uint32_t default_kind) {
    if (!w || !dir_path || !dir_path[0]) return -1;
    char norm[MALPHAS_WATCH_PATH_MAX];
    if (normalize_dir_path(dir_path, norm, sizeof(norm)) == 0u) return -1;
    int32_t existing = find_existing_dir(&w->common, norm);
    if (existing >= 0) {
        if (w->common.dir_kinds[existing] == MALPHAS_WATCH_KIND_OTHER && default_kind != MALPHAS_WATCH_KIND_OTHER) {
            w->common.dir_kinds[existing] = default_kind;
        }
        return existing;
    }
    if (w->common.dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    struct stat st;
    int wd = watch_dir(w->fd, norm, &st);
    if (wd < 0) return -2;
    for (uint32_t d = 0u; d < w->common.dir_count; ++d) {
        if (w->wds[d] == wd) {
            if (w->common.dir_kinds[d] == MALPHAS_WATCH_KIND_OTHER && default_kind != MALPHAS_WATCH_KIND_OTHER) {
                w->common.dir_kinds[d] = default_kind;
            }
            return (int32_t)d;
        }
    }
    uint32_t id = w->common.dir_count++;
    w->wds[id] = wd;
    w->ids[id] = st;
    w->common.dir_kinds[id] = default_kind;
    memcpy(w->common.dir_paths[id], norm, strlen(norm) + 1u);
    return (int32_t)id;
}

uint32_t malphas_watcher_drain_os(MalphasAssetWatcher* w, uint64_t now_ms) {
    if (!w || w->fd < 0) return 0u;
    uint32_t ingested = 0u;
    int woke = 0;
    union {
        struct inotify_event ev;
        uint8_t              raw[4096];
    } buf;
    for (;;) {
        ssize_t n = read(w->fd, buf.raw, sizeof(buf.raw));
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            break;
        }
        woke = 1;
        size_t off = 0u;
        while (off + sizeof(struct inotify_event) <= (size_t)n) {
            struct inotify_event ie;
            memcpy(&ie, buf.raw + off, sizeof(ie));
            size_t step = sizeof(struct inotify_event) + (size_t)ie.len;
            if (off + step > (size_t)n) break;
            if (ie.mask & IN_Q_OVERFLOW) {
                mark_lost(&w->common, (1u << w->common.dir_count) - 1u, now_ms);
                ++ingested;
            } else {
                uint32_t watch_id = UINT32_MAX;
                for (uint32_t d = 0u; d < w->common.dir_count; ++d) {
                    if (w->wds[d] == ie.wd) { watch_id = d; break; }
                }
                if (watch_id != UINT32_MAX && (ie.mask & IN_IGNORED)) {
                    /* Not left to the comparison below: a new directory can reuse the inode. */
                    w->wds[watch_id] = -1;
                    w->common.broken_dirs |= 1u << watch_id;
                } else if (watch_id != UINT32_MAX && ie.len > 0u) {
                    uint32_t m = 0u;
                    if (ie.mask & IN_CREATE)                    m |= MALPHAS_WATCH_CREATED;
                    if (ie.mask & (IN_CLOSE_WRITE | IN_MODIFY)) m |= MALPHAS_WATCH_MODIFIED;
                    if (ie.mask & IN_DELETE)                    m |= MALPHAS_WATCH_DELETED;
                    if (ie.mask & (IN_MOVED_FROM | IN_MOVED_TO)) m |= MALPHAS_WATCH_RENAMED;
                    const char* fname = (const char*)(buf.raw + off + sizeof(struct inotify_event));
                    ingested += push_pending_event(&w->common, watch_id, m, fname, now_ms);
                }
            }
            off += step;
        }
    }
    for (uint32_t d = 0u; woke && d < w->common.dir_count; ++d) {
        struct stat st;
        if (w->wds[d] < 0 || (stat(w->common.dir_paths[d], &st) == 0 &&
                              st.st_ino == w->ids[d].st_ino && st.st_dev == w->ids[d].st_dev)) continue;
        (void)inotify_rm_watch(w->fd, w->wds[d]);
        w->wds[d] = -1;
        w->common.broken_dirs |= 1u << d;
    }
    for (uint32_t d = 0u; d < w->common.dir_count; ++d) {
        if ((w->common.broken_dirs & (1u << d)) == 0u) continue;
        const int wd = watch_dir(w->fd, w->common.dir_paths[d], &w->ids[d]);
        if (wd < 0) continue;
        w->wds[d] = wd;
        w->common.broken_dirs &= ~(1u << d);
        mark_lost(&w->common, 1u << d, now_ms);
        ++ingested;
    }
    return ingested;
}

/* =========================================================================
 * Backend 2: Windows ReadDirectoryChangesW (async OVERLAPPED)
 * ========================================================================= */
#elif defined(_WIN32)

typedef struct WinWatchDir {
    HANDLE     handle;
    OVERLAPPED ov;
    uint8_t    buf[8192];
    uint32_t   pending;
} WinWatchDir;

struct MalphasAssetWatcher {
    WatchCommon common;
    WinWatchDir dirs[MALPHAS_WATCH_MAX_DIRS];
};

const char* malphas_watcher_backend_name(void) { return "ReadDirectoryChangesW"; }

int32_t malphas_watcher_wake_fd(const MalphasAssetWatcher* w) {
    (void)w;
    return -1;
}

uint32_t malphas_watcher_wait_handles(const MalphasAssetWatcher* w, void* out[MALPHAS_WATCH_MAX_DIRS]) {
    uint32_t n = 0u;
    for (uint32_t i = 0u; w && i < w->common.dir_count; ++i) {
        if (w->dirs[i].pending) out[n++] = w->dirs[i].ov.hEvent;
    }
    return n;
}

static void win_arm_watch(MalphasAssetWatcher* w, uint32_t id) {
    WinWatchDir* d = &w->dirs[id];
    memset(&d->ov, 0, sizeof(d->ov));
    d->ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!d->ov.hEvent) { d->pending = 0u; w->common.broken_dirs |= 1u << id; return; }
    DWORD notify = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE;
    BOOL ok = ReadDirectoryChangesW(d->handle, d->buf, (DWORD)sizeof(d->buf), FALSE, notify, NULL, &d->ov, NULL);
    d->pending = ok ? 1u : 0u;
    if (!ok) {
        CloseHandle(d->ov.hEvent);
        d->ov.hEvent = NULL;
        w->common.broken_dirs |= 1u << id;
    }
}

static HANDLE win_open_dir(const char* path) {
    WCHAR wpath[1024];
    if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, 1024) <= 0) return INVALID_HANDLE_VALUE;
    return CreateFileW(
        wpath, FILE_LIST_DIRECTORY,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, NULL
    );
}

MalphasAssetWatcher* malphas_watcher_create(void) {
    return (MalphasAssetWatcher*)calloc(1u, sizeof(MalphasAssetWatcher));
}

void malphas_watcher_destroy(MalphasAssetWatcher* w) {
    if (!w) return;
    for (uint32_t i = 0u; i < w->common.dir_count; ++i) {
        if (w->dirs[i].handle && w->dirs[i].handle != INVALID_HANDLE_VALUE) {
            /* The kernel writes buf and ov until the cancellation completes, so wait before free. */
            DWORD ignored = 0u;
            if (w->dirs[i].pending && CancelIoEx(w->dirs[i].handle, &w->dirs[i].ov)) {
                (void)GetOverlappedResult(w->dirs[i].handle, &w->dirs[i].ov, &ignored, TRUE);
            }
            CloseHandle(w->dirs[i].handle);
        }
        if (w->dirs[i].ov.hEvent) CloseHandle(w->dirs[i].ov.hEvent);
    }
    free(w);
}

int32_t malphas_watcher_add_dir_kind(MalphasAssetWatcher* w, const char* dir_path, uint32_t default_kind) {
    if (!w || !dir_path || !dir_path[0]) return -1;
    char norm[MALPHAS_WATCH_PATH_MAX];
    if (normalize_dir_path(dir_path, norm, sizeof(norm)) == 0u) return -1;
    int32_t existing = find_existing_dir(&w->common, norm);
    if (existing >= 0) {
        if (w->common.dir_kinds[existing] == MALPHAS_WATCH_KIND_OTHER && default_kind != MALPHAS_WATCH_KIND_OTHER) {
            w->common.dir_kinds[existing] = default_kind;
        }
        return existing;
    }
    if (w->common.dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    HANDLE h = win_open_dir(norm);
    if (h == INVALID_HANDLE_VALUE) return -3;
    uint32_t id = w->common.dir_count++;
    memset(&w->dirs[id], 0, sizeof(w->dirs[id]));
    w->dirs[id].handle = h;
    w->common.dir_kinds[id] = default_kind;
    memcpy(w->common.dir_paths[id], norm, strlen(norm) + 1u);
    win_arm_watch(w, id);
    return (int32_t)id;
}

uint32_t malphas_watcher_drain_os(MalphasAssetWatcher* w, uint64_t now_ms) {
    if (!w) return 0u;
    uint32_t ingested = 0u;
    for (uint32_t d = 0u; d < w->common.dir_count; ++d) {
        WinWatchDir* wd = &w->dirs[d];
        if (!wd->pending) {
            if (wd->handle != INVALID_HANDLE_VALUE) CloseHandle(wd->handle);
            wd->handle = win_open_dir(w->common.dir_paths[d]);
            if (wd->handle != INVALID_HANDLE_VALUE) win_arm_watch(w, d);
            if (wd->pending) {
                w->common.broken_dirs &= ~(1u << d);
                mark_lost(&w->common, 1u << d, now_ms);
                ++ingested;
            }
        }
        for (uint32_t iter = 0u; iter < 16u && wd->pending && wd->ov.hEvent; ++iter) {
            DWORD bytes = 0;
            const BOOL done = GetOverlappedResult(wd->handle, &wd->ov, &bytes, FALSE);
            if (!done && GetLastError() == ERROR_IO_INCOMPLETE) break;
            CloseHandle(wd->ov.hEvent);
            wd->ov.hEvent = NULL;
            wd->pending = 0u;
            if (!done) {
                /* The directory is gone or changes were lost: the next drain reopens it. */
                w->common.broken_dirs |= 1u << d;
                break;
            }
            if (bytes == 0u) { /* The kernel buffer overflowed. */
                mark_lost(&w->common, 1u << d, now_ms);
                ++ingested;
            }
            size_t off = 0u;
            while (bytes >= sizeof(FILE_NOTIFY_INFORMATION) && off < (size_t)bytes) {
                const FILE_NOTIFY_INFORMATION* fni = (const FILE_NOTIFY_INFORMATION*)(wd->buf + off);
                char utf8[MALPHAS_WATCH_NAME_MAX];
                int u8n = WideCharToMultiByte(
                    CP_UTF8, 0, fni->FileName, (int)(fni->FileNameLength / sizeof(WCHAR)),
                    utf8, (int)(sizeof(utf8) - 1u), NULL, NULL
                );
                if (u8n > 0) {
                    utf8[u8n] = '\0';
                    uint32_t m = 0u;
                    if (fni->Action == FILE_ACTION_ADDED)            m = MALPHAS_WATCH_CREATED;
                    else if (fni->Action == FILE_ACTION_MODIFIED)    m = MALPHAS_WATCH_MODIFIED;
                    else if (fni->Action == FILE_ACTION_REMOVED)     m = MALPHAS_WATCH_DELETED;
                    else if (fni->Action == FILE_ACTION_RENAMED_OLD_NAME || fni->Action == FILE_ACTION_RENAMED_NEW_NAME) {
                        m = MALPHAS_WATCH_RENAMED;
                    }
                    ingested += push_pending_event(&w->common, d, m, utf8, now_ms);
                }
                if (fni->NextEntryOffset == 0u) break;
                off += (size_t)fni->NextEntryOffset;
            }
            win_arm_watch(w, d);
        }
    }
    return ingested;
}

/* =========================================================================
 * Backend 3: Portable POSIX stat-snapshot diff (macOS / BSD fallback)
 * ========================================================================= */
#else

#define WATCH_SNAP_MAX 256u

typedef struct SnapEntry {
    char     name[MALPHAS_WATCH_NAME_MAX];
    int64_t  mtime_ns;
    uint64_t size;
    uint32_t seen;
} SnapEntry;

typedef struct PosixWatchDir {
    SnapEntry entries[WATCH_SNAP_MAX];
    uint32_t  count;
} PosixWatchDir;

struct MalphasAssetWatcher {
    WatchCommon   common;
    PosixWatchDir dirs[MALPHAS_WATCH_MAX_DIRS];
};

const char* malphas_watcher_backend_name(void) { return "posix-stat"; }

int32_t malphas_watcher_wake_fd(const MalphasAssetWatcher* w) {
    (void)w;
    return -1;
}

static int64_t stat_mtime_ns(const struct stat* st) {
#if defined(__APPLE__)
    return (int64_t)st->st_mtimespec.tv_sec * 1000000000LL + (int64_t)st->st_mtimespec.tv_nsec;
#else
    return (int64_t)st->st_mtim.tv_sec * 1000000000LL + (int64_t)st->st_mtim.tv_nsec;
#endif
}

static uint32_t scan_dir_diff(
    WatchCommon*   common,
    PosixWatchDir* dir,
    uint32_t       watch_id,
    uint64_t       now_ms,
    int            emit
) {
    uint32_t ingested = 0u;
    const char* dir_path = common->dir_paths[watch_id];
    for (uint32_t i = 0u; i < dir->count; ++i) dir->entries[i].seen = 0u;
    DIR* dp = opendir(dir_path);
    if (!dp) return 0u;
    struct dirent* de;
    while ((de = readdir(dp)) != NULL) {
        if (malphas_watcher_should_ignore_name(de->d_name)) continue;
        char full[768];
        if (snprintf(full, sizeof(full), "%s/%s", dir_path, de->d_name) >= (int)sizeof(full)) continue;
        struct stat st;
        if (stat(full, &st) != 0) continue;
        int64_t mt = stat_mtime_ns(&st);
        uint64_t sz = (uint64_t)st.st_size;
        uint32_t found = UINT32_MAX;
        for (uint32_t i = 0u; i < dir->count; ++i) {
            if (strcmp(dir->entries[i].name, de->d_name) == 0) { found = i; break; }
        }
        if (found != UINT32_MAX) {
            dir->entries[found].seen = 1u;
            if (dir->entries[found].mtime_ns != mt || dir->entries[found].size != sz) {
                dir->entries[found].mtime_ns = mt;
                dir->entries[found].size     = sz;
                if (emit) ingested += push_pending_event(common, watch_id, MALPHAS_WATCH_MODIFIED, de->d_name, now_ms);
            }
        } else if (dir->count < WATCH_SNAP_MAX) {
            SnapEntry* ne = &dir->entries[dir->count++];
            memset(ne, 0, sizeof(*ne));
            size_t nl = strlen(de->d_name);
            if (nl >= MALPHAS_WATCH_NAME_MAX) nl = MALPHAS_WATCH_NAME_MAX - 1u;
            memcpy(ne->name, de->d_name, nl);
            ne->mtime_ns = mt;
            ne->size     = sz;
            ne->seen     = 1u;
            if (emit) ingested += push_pending_event(common, watch_id, MALPHAS_WATCH_CREATED, de->d_name, now_ms);
        }
    }
    closedir(dp);
    uint32_t widx = 0u;
    for (uint32_t i = 0u; i < dir->count; ++i) {
        if (dir->entries[i].seen) {
            if (widx != i) dir->entries[widx] = dir->entries[i];
            ++widx;
        } else if (emit) {
            ingested += push_pending_event(common, watch_id, MALPHAS_WATCH_DELETED, dir->entries[i].name, now_ms);
        }
    }
    dir->count = widx;
    return ingested;
}

MalphasAssetWatcher* malphas_watcher_create(void) {
    return (MalphasAssetWatcher*)calloc(1u, sizeof(MalphasAssetWatcher));
}

void malphas_watcher_destroy(MalphasAssetWatcher* w) { free(w); }

int32_t malphas_watcher_add_dir_kind(MalphasAssetWatcher* w, const char* dir_path, uint32_t default_kind) {
    if (!w || !dir_path || !dir_path[0]) return -1;
    char norm[MALPHAS_WATCH_PATH_MAX];
    if (normalize_dir_path(dir_path, norm, sizeof(norm)) == 0u) return -1;
    int32_t existing = find_existing_dir(&w->common, norm);
    if (existing >= 0) {
        if (w->common.dir_kinds[existing] == MALPHAS_WATCH_KIND_OTHER && default_kind != MALPHAS_WATCH_KIND_OTHER) {
            w->common.dir_kinds[existing] = default_kind;
        }
        return existing;
    }
    if (w->common.dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    DIR* dp = opendir(norm);
    if (!dp) return -2;
    closedir(dp);
    uint32_t id = w->common.dir_count++;
    memset(&w->dirs[id], 0, sizeof(w->dirs[id]));
    w->common.dir_kinds[id] = default_kind;
    memcpy(w->common.dir_paths[id], norm, strlen(norm) + 1u);
    (void)scan_dir_diff(&w->common, &w->dirs[id], id, 0ULL, 0);
    return (int32_t)id;
}

uint32_t malphas_watcher_drain_os(MalphasAssetWatcher* w, uint64_t now_ms) {
    if (!w) return 0u;
    uint32_t ingested = 0u;
    for (uint32_t d = 0u; d < w->common.dir_count; ++d) {
        ingested += scan_dir_diff(&w->common, &w->dirs[d], d, now_ms, 1);
    }
    return ingested;
}

#endif

/* =========================================================================
 * Shared Cross-Platform Accessors & Debounced Poll Dispatch
 * ========================================================================= */

int32_t malphas_watcher_add_dir(MalphasAssetWatcher* w, const char* dir_path) {
    return malphas_watcher_add_dir_kind(w, dir_path, MALPHAS_WATCH_KIND_OTHER);
}

uint32_t malphas_watcher_dir_count(const MalphasAssetWatcher* w) {
    return w ? w->common.dir_count : 0u;
}

const char* malphas_watcher_dir_path(const MalphasAssetWatcher* w, uint32_t watch_id) {
    if (!w || watch_id >= w->common.dir_count) return NULL;
    return w->common.dir_paths[watch_id];
}

uint32_t malphas_watcher_dir_kind(const MalphasAssetWatcher* w, uint32_t watch_id) {
    if (!w || watch_id >= w->common.dir_count) return MALPHAS_WATCH_KIND_OTHER;
    return w->common.dir_kinds[watch_id];
}

int32_t malphas_watcher_join_path(
    const MalphasAssetWatcher* w,
    const MalphasWatchEvent*   ev,
    char*                      out_path,
    uint32_t                   out_cap
) {
    if (!w || !ev || !out_path || out_cap < 2u || ev->watch_id >= w->common.dir_count) return -1;
    const char* dir = w->common.dir_paths[ev->watch_id];
    int n = snprintf(out_path, (size_t)out_cap, "%s/%s", dir, ev->name);
    if (n < 0 || (uint32_t)n >= out_cap) {
        out_path[0] = '\0';
        return -2;
    }
    return (int32_t)n;
}

void malphas_watcher_set_debounce_ms(MalphasAssetWatcher* w, uint32_t debounce_ms) {
    if (w) w->common.debounce_ms = debounce_ms;
}

uint32_t malphas_watcher_debounce_ms(const MalphasAssetWatcher* w) {
    return w ? w->common.debounce_ms : 0u;
}

uint32_t malphas_watcher_pending_count(const MalphasAssetWatcher* w) {
    return w ? w->common.pending_count : 0u;
}

int32_t malphas_watcher_next_timeout_ms(const MalphasAssetWatcher* w, uint64_t now_ms) {
    if (!w) return -1;
    const WatchCommon* c = &w->common;
    uint64_t min_rem = c->broken_dirs != 0u ? WATCH_RETRY_MS : UINT64_MAX;
    for (uint32_t i = 0u; i < c->pending_count; ++i) {
        const uint64_t rem = debounce_remaining(c, c->pending[i].last_seen_ms, now_ms);
        if (rem < min_rem) min_rem = rem;
    }
    if (c->lost_dirs != 0u) {
        const uint64_t rem = debounce_remaining(c, c->lost_ms, now_ms);
        if (rem < min_rem) min_rem = rem;
    }
    if (min_rem == UINT64_MAX) return -1;
    if (min_rem > (uint64_t)INT32_MAX) return INT32_MAX;
    return (int32_t)min_rem;
}

uint32_t malphas_watcher_poll_at(
    MalphasAssetWatcher* w,
    uint64_t             now_ms,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
) {
    if (!w || !out_events || cap == 0u) return 0u;
    (void)malphas_watcher_drain_os(w, now_ms);
    return flush_pending_events(&w->common, now_ms, out_events, cap, 0);
}

uint32_t malphas_watcher_poll(
    MalphasAssetWatcher* w,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
) {
    return malphas_watcher_poll_at(w, malphas_watcher_now_ms(), out_events, cap);
}

uint32_t malphas_watcher_flush(
    MalphasAssetWatcher* w,
    MalphasWatchEvent*   out_events,
    uint32_t             cap
) {
    if (!w || !out_events || cap == 0u) return 0u;
    const uint64_t now_ms = malphas_watcher_now_ms();
    (void)malphas_watcher_drain_os(w, now_ms);
    return flush_pending_events(&w->common, now_ms, out_events, cap, 1);
}
