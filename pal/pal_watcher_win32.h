#ifndef MALPHAS_PAL_WATCHER_WIN32_H
#define MALPHAS_PAL_WATCHER_WIN32_H

/* Internal ReadDirectoryChangesW backend included only by pal/pal_watcher.c. */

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

#endif /* MALPHAS_PAL_WATCHER_WIN32_H */
