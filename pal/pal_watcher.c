#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_watcher.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

#if defined(__linux__)
  #include <errno.h>
  #include <sys/inotify.h>
  #include <unistd.h>
#elif defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
#else
  #include <dirent.h>
  #include <stdio.h>
  #include <sys/stat.h>
#endif

static int ends_with_ci(const char* s, size_t len, const char* ext) {
    size_t elen = strlen(ext);
    if (len < elen) return 0;
    const char* tail = s + (len - elen);
    for (size_t i = 0; i < elen; ++i) {
        if (tolower((unsigned char)tail[i]) != tolower((unsigned char)ext[i])) return 0;
    }
    return 1;
}

uint32_t malphas_watcher_classify_path(const char* name) {
    if (!name || !name[0]) return MALPHAS_WATCH_KIND_OTHER;
    size_t len = strlen(name);
    if (ends_with_ci(name, len, ".mojo")) return MALPHAS_WATCH_KIND_SYSTEM;
    if (ends_with_ci(name, len, ".slang") || ends_with_ci(name, len, ".spv")) {
        return MALPHAS_WATCH_KIND_SHADER;
    }
    if (ends_with_ci(name, len, ".mscene") || ends_with_ci(name, len, ".mpak") ||
        ends_with_ci(name, len, ".glb") || ends_with_ci(name, len, ".gltf") ||
        ends_with_ci(name, len, ".png") || ends_with_ci(name, len, ".ktx2")) {
        return MALPHAS_WATCH_KIND_ASSET;
    }
    return MALPHAS_WATCH_KIND_OTHER;
}

static void push_coalesced_event(
    MalphasWatchEvent* out,
    uint32_t*          count,
    uint32_t           cap,
    uint32_t           watch_id,
    uint32_t           mask,
    const char*        name
) {
    if (!out || !count || cap == 0u || !name || !name[0] || mask == 0u) return;
    /* Ignore editor swap/temp dotfiles */
    if (name[0] == '.') return;
    size_t nlen = strlen(name);
    if (nlen >= MALPHAS_WATCH_NAME_MAX) nlen = MALPHAS_WATCH_NAME_MAX - 1u;

    for (uint32_t i = 0u; i < *count; ++i) {
        if (out[i].watch_id == watch_id && out[i].name_len == (uint32_t)nlen &&
            memcmp(out[i].name, name, nlen) == 0) {
            out[i].mask |= mask;
            return;
        }
    }
    if (*count >= cap) return;
    MalphasWatchEvent* ev = &out[(*count)++];
    memset(ev, 0, sizeof(*ev));
    ev->mask     = mask;
    ev->kind     = malphas_watcher_classify_path(name);
    ev->watch_id = watch_id;
    ev->name_len = (uint32_t)nlen;
    memcpy(ev->name, name, nlen);
    ev->name[nlen] = '\0';
}

/* =========================================================================
 * Backend 1: Linux inotify (non-blocking, zero polling overhead)
 * ========================================================================= */
#if defined(__linux__)

struct MalphasAssetWatcher {
    int      fd;
    uint32_t dir_count;
    int      wds[MALPHAS_WATCH_MAX_DIRS];
};

const char* malphas_watcher_backend_name(void) { return "inotify"; }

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

int32_t malphas_watcher_add_dir(MalphasAssetWatcher* w, const char* dir_path) {
    if (!w || !dir_path || !dir_path[0] || w->dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    uint32_t mask = IN_CREATE | IN_CLOSE_WRITE | IN_MODIFY | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO;
    int wd = inotify_add_watch(w->fd, dir_path, mask);
    if (wd < 0) return -2;
    uint32_t id = w->dir_count++;
    w->wds[id] = wd;
    return (int32_t)id;
}

uint32_t malphas_watcher_poll(MalphasAssetWatcher* w, MalphasWatchEvent* out_events, uint32_t cap) {
    if (!w || w->fd < 0 || !out_events || cap == 0u) return 0u;
    uint32_t count = 0u;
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
        size_t off = 0u;
        while (off + sizeof(struct inotify_event) <= (size_t)n) {
            struct inotify_event ie;
            memcpy(&ie, buf.raw + off, sizeof(ie));
            size_t step = sizeof(struct inotify_event) + (size_t)ie.len;
            if (off + step > (size_t)n) break;
            if (ie.len > 0u) {
                uint32_t watch_id = UINT32_MAX;
                for (uint32_t d = 0u; d < w->dir_count; ++d) {
                    if (w->wds[d] == ie.wd) { watch_id = d; break; }
                }
                if (watch_id != UINT32_MAX) {
                    uint32_t m = 0u;
                    if (ie.mask & IN_CREATE)                    m |= MALPHAS_WATCH_CREATED;
                    if (ie.mask & (IN_CLOSE_WRITE | IN_MODIFY)) m |= MALPHAS_WATCH_MODIFIED;
                    if (ie.mask & IN_DELETE)                    m |= MALPHAS_WATCH_DELETED;
                    if (ie.mask & (IN_MOVED_FROM | IN_MOVED_TO)) m |= MALPHAS_WATCH_RENAMED;
                    const char* fname = (const char*)(buf.raw + off + sizeof(struct inotify_event));
                    push_coalesced_event(out_events, &count, cap, watch_id, m, fname);
                }
            }
            off += step;
        }
    }
    return count;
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
    uint32_t    dir_count;
    WinWatchDir dirs[MALPHAS_WATCH_MAX_DIRS];
};

const char* malphas_watcher_backend_name(void) { return "ReadDirectoryChangesW"; }

static void win_arm_watch(WinWatchDir* d) {
    memset(&d->ov, 0, sizeof(d->ov));
    d->ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!d->ov.hEvent) { d->pending = 0u; return; }
    DWORD notify = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE;
    BOOL ok = ReadDirectoryChangesW(d->handle, d->buf, (DWORD)sizeof(d->buf), FALSE, notify, NULL, &d->ov, NULL);
    d->pending = ok ? 1u : 0u;
    if (!ok) {
        CloseHandle(d->ov.hEvent);
        d->ov.hEvent = NULL;
    }
}

MalphasAssetWatcher* malphas_watcher_create(void) {
    return (MalphasAssetWatcher*)calloc(1u, sizeof(MalphasAssetWatcher));
}

void malphas_watcher_destroy(MalphasAssetWatcher* w) {
    if (!w) return;
    for (uint32_t i = 0u; i < w->dir_count; ++i) {
        if (w->dirs[i].handle && w->dirs[i].handle != INVALID_HANDLE_VALUE) {
            CancelIo(w->dirs[i].handle);
            CloseHandle(w->dirs[i].handle);
        }
        if (w->dirs[i].ov.hEvent) CloseHandle(w->dirs[i].ov.hEvent);
    }
    free(w);
}

int32_t malphas_watcher_add_dir(MalphasAssetWatcher* w, const char* dir_path) {
    if (!w || !dir_path || !dir_path[0] || w->dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    WCHAR wpath[1024];
    int wn = MultiByteToWideChar(CP_UTF8, 0, dir_path, -1, wpath, 1024);
    if (wn <= 0) return -2;
    HANDLE h = CreateFileW(
        wpath, FILE_LIST_DIRECTORY,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, NULL
    );
    if (h == INVALID_HANDLE_VALUE) return -3;
    uint32_t id = w->dir_count++;
    memset(&w->dirs[id], 0, sizeof(w->dirs[id]));
    w->dirs[id].handle = h;
    win_arm_watch(&w->dirs[id]);
    return (int32_t)id;
}

uint32_t malphas_watcher_poll(MalphasAssetWatcher* w, MalphasWatchEvent* out_events, uint32_t cap) {
    if (!w || !out_events || cap == 0u) return 0u;
    uint32_t count = 0u;
    for (uint32_t d = 0u; d < w->dir_count; ++d) {
        WinWatchDir* wd = &w->dirs[d];
        if (!wd->pending || !wd->ov.hEvent) continue;
        DWORD bytes = 0;
        if (!GetOverlappedResult(wd->handle, &wd->ov, &bytes, FALSE)) continue;
        CloseHandle(wd->ov.hEvent);
        wd->ov.hEvent = NULL;
        wd->pending = 0u;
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
                push_coalesced_event(out_events, &count, cap, d, m, utf8);
            }
            if (fni->NextEntryOffset == 0u) break;
            off += (size_t)fni->NextEntryOffset;
        }
        win_arm_watch(wd);
    }
    return count;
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
    char      path[512];
    SnapEntry entries[WATCH_SNAP_MAX];
    uint32_t  count;
} PosixWatchDir;

struct MalphasAssetWatcher {
    uint32_t      dir_count;
    PosixWatchDir dirs[MALPHAS_WATCH_MAX_DIRS];
};

const char* malphas_watcher_backend_name(void) { return "posix-stat"; }

static int64_t stat_mtime_ns(const struct stat* st) {
#if defined(__APPLE__)
    return (int64_t)st->st_mtimespec.tv_sec * 1000000000LL + (int64_t)st->st_mtimespec.tv_nsec;
#else
    return (int64_t)st->st_mtim.tv_sec * 1000000000LL + (int64_t)st->st_mtim.tv_nsec;
#endif
}

static void scan_dir_diff(
    PosixWatchDir*     dir,
    uint32_t           watch_id,
    MalphasWatchEvent* out_events,
    uint32_t*          out_count,
    uint32_t           cap,
    int                emit
) {
    for (uint32_t i = 0u; i < dir->count; ++i) dir->entries[i].seen = 0u;
    DIR* dp = opendir(dir->path);
    if (!dp) return;
    struct dirent* de;
    while ((de = readdir(dp)) != NULL) {
        if (de->d_name[0] == '.') continue;
        char full[768];
        if (snprintf(full, sizeof(full), "%s/%s", dir->path, de->d_name) >= (int)sizeof(full)) continue;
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
                if (emit) push_coalesced_event(out_events, out_count, cap, watch_id, MALPHAS_WATCH_MODIFIED, de->d_name);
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
            if (emit) push_coalesced_event(out_events, out_count, cap, watch_id, MALPHAS_WATCH_CREATED, de->d_name);
        }
    }
    closedir(dp);
    uint32_t widx = 0u;
    for (uint32_t i = 0u; i < dir->count; ++i) {
        if (dir->entries[i].seen) {
            if (widx != i) dir->entries[widx] = dir->entries[i];
            ++widx;
        } else if (emit) {
            push_coalesced_event(out_events, out_count, cap, watch_id, MALPHAS_WATCH_DELETED, dir->entries[i].name);
        }
    }
    dir->count = widx;
}

MalphasAssetWatcher* malphas_watcher_create(void) {
    return (MalphasAssetWatcher*)calloc(1u, sizeof(MalphasAssetWatcher));
}

void malphas_watcher_destroy(MalphasAssetWatcher* w) { free(w); }

int32_t malphas_watcher_add_dir(MalphasAssetWatcher* w, const char* dir_path) {
    if (!w || !dir_path || !dir_path[0] || w->dir_count >= MALPHAS_WATCH_MAX_DIRS) return -1;
    DIR* dp = opendir(dir_path);
    if (!dp) return -2;
    closedir(dp);
    uint32_t id = w->dir_count++;
    PosixWatchDir* d = &w->dirs[id];
    memset(d, 0, sizeof(*d));
    size_t pl = strlen(dir_path);
    if (pl >= sizeof(d->path)) pl = sizeof(d->path) - 1u;
    memcpy(d->path, dir_path, pl);
    scan_dir_diff(d, id, NULL, NULL, 0u, 0);
    return (int32_t)id;
}

uint32_t malphas_watcher_poll(MalphasAssetWatcher* w, MalphasWatchEvent* out_events, uint32_t cap) {
    if (!w || !out_events || cap == 0u) return 0u;
    uint32_t count = 0u;
    for (uint32_t d = 0u; d < w->dir_count; ++d) {
        scan_dir_diff(&w->dirs[d], d, out_events, &count, cap, 1);
    }
    return count;
}

#endif
