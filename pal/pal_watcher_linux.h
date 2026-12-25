#ifndef MALPHAS_PAL_WATCHER_LINUX_H
#define MALPHAS_PAL_WATCHER_LINUX_H

/* Internal inotify backend included only by pal/pal_watcher.c. */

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

#endif /* MALPHAS_PAL_WATCHER_LINUX_H */
