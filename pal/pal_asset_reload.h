#ifndef MALPHAS_PAL_ASSET_RELOAD_H
#define MALPHAS_PAL_ASSET_RELOAD_H

/*
 * Native C11 AssetReloader helper wiring MalphasAssetWatcher into the host
 * wake loop (Linux epoll mux / poll(-1) with zero polling CPU).
 *
 * Validates SPIR-V (.spv) and MPAK0001 (.mpak) headers before dispatching
 * reload callbacks so partial or in-flight writes never crash live pipelines.
 * Strictly portable <stdint.h> types only.
 */
#include "pal_watcher.h"

#include <ctype.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#if defined(__linux__)
  #include <sys/epoll.h>
#endif

#define MALPHAS_RELOAD_NONE         0u
#define MALPHAS_RELOAD_SHADERS      1u
#define MALPHAS_RELOAD_PAK          2u
#define MALPHAS_RELOAD_ASSET        4u
#define MALPHAS_RELOAD_SYSTEM       8u
#define MALPHAS_RELOAD_SCENE        16u

#define MALPHAS_RELOADER_PATH_MAX   512u
#define MALPHAS_RELOADER_MPAK_MAGIC 0x313030304B41504DULL /* "MPAK0001" */
#define MALPHAS_RELOADER_SPV_MAGIC  0x07230203u

typedef int32_t (*MalphasReloadShadersFn)(void* user, const char* shader_dir, const char* changed_file);
typedef int32_t (*MalphasReloadPakFn)(void* user, const char* pak_path);
typedef void    (*MalphasReloadEventFn)(void* user, uint32_t kind, uint32_t mask, const char* full_path);

typedef struct MalphasAssetReloadCallbacks {
    void*                  user;
    MalphasReloadShadersFn reload_shaders;
    MalphasReloadPakFn     reload_pak;
    MalphasReloadEventFn   on_event;
} MalphasAssetReloadCallbacks;

typedef struct MalphasAssetReloaderConfig {
    const char* shader_dir;
    const char* asset_dir;
    const char* pak_path;
    const char* project_root;
    const char* systems_dir;
    uint32_t    debounce_ms;
    uint32_t    verbose_log;
} MalphasAssetReloaderConfig;

typedef struct MalphasAssetReloadStats {
    uint32_t events_seen;
    uint32_t shader_events;
    uint32_t asset_events;
    uint32_t system_events;
    uint32_t shader_reloads_ok;
    uint32_t shader_reloads_failed;
    uint32_t shader_reloads_deferred;
    uint32_t pak_reloads_ok;
    uint32_t pak_reloads_failed;
    uint32_t pak_reloads_deferred;
    uint32_t system_notices;
    uint32_t scene_notices;
    uint32_t wake_count;
} MalphasAssetReloadStats;

typedef struct MalphasAssetReloader {
    MalphasAssetWatcher*        watcher;
    MalphasAssetReloadCallbacks callbacks;
    MalphasAssetReloadStats     stats;
    int32_t                     shader_watch_id;
    int32_t                     asset_watch_id;
    int32_t                     system_watch_id;
    int32_t                     project_watch_id;
    int32_t                     stage_watch_id;
    int32_t                     systems_lib_watch_id;
    uint32_t                    verbose_log;
    char                        shader_dir[MALPHAS_RELOADER_PATH_MAX];
    char                        pak_path[MALPHAS_RELOADER_PATH_MAX];
    char                        pak_basename[MALPHAS_WATCH_NAME_MAX];
    char                        systems_lib_basename[MALPHAS_WATCH_NAME_MAX];
    char                        last_action[160];
} MalphasAssetReloader;

static inline uint32_t malphas_reloader_ends_with_ci(const char* s, const char* ext) {
    if (!s || !ext) return 0u;
    size_t slen = strlen(s);
    size_t elen = strlen(ext);
    if (slen < elen) return 0u;
    const char* tail = s + (slen - elen);
    for (size_t i = 0u; i < elen; ++i) {
        if (tolower((unsigned char)tail[i]) != tolower((unsigned char)ext[i])) return 0u;
    }
    return 1u;
}

static inline void malphas_reloader_copy_str(char* dst, size_t cap, const char* src) {
    if (!dst || cap == 0u) return;
    if (!src || !src[0]) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static inline void malphas_reloader_split_parent(
    const char* path,
    char*       out_dir,
    size_t      dir_cap,
    char*       out_base,
    size_t      base_cap
) {
    if (out_dir && dir_cap > 0u) out_dir[0] = '\0';
    if (out_base && base_cap > 0u) out_base[0] = '\0';
    if (!path || !path[0]) return;
    const char* slash = strrchr(path, '/');
    const char* bslash = strrchr(path, '\\');
    const char* sep = (bslash && (!slash || bslash > slash)) ? bslash : slash;
    if (!sep) {
        malphas_reloader_copy_str(out_dir, dir_cap, ".");
        malphas_reloader_copy_str(out_base, base_cap, path);
        return;
    }
    size_t dlen = (size_t)(sep - path);
    if (dlen == 0u) {
        malphas_reloader_copy_str(out_dir, dir_cap, "/");
    } else if (out_dir && dir_cap > 1u) {
        if (dlen >= dir_cap) dlen = dir_cap - 1u;
        memcpy(out_dir, path, dlen);
        out_dir[dlen] = '\0';
    }
    malphas_reloader_copy_str(out_base, base_cap, sep + 1);
}

static inline uint32_t malphas_reloader_file_size(const char* path, uint64_t* out_size) {
    if (!path || !path[0] || !out_size) return 0u;
    *out_size = 0ULL;
#if defined(_WIN32)
    struct __stat64 st;
    if (_stat64(path, &st) != 0 || st.st_size < 0) return 0u;
    *out_size = (uint64_t)st.st_size;
    return 1u;
#else
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) return 0u;
    *out_size = (uint64_t)st.st_size;
    return 1u;
#endif
}

static inline uint32_t malphas_reloader_validate_spv(const char* path) {
    uint64_t fsz = 0ULL;
    if (!malphas_reloader_file_size(path, &fsz)) return 0u;
    if (fsz < 20ULL || (fsz & 3ULL) != 0ULL || fsz > 64ULL * 1024ULL * 1024ULL) return 0u;
    FILE* f = fopen(path, "rb");
    if (!f) return 0u;
    uint32_t hdr[5];
    size_t got = fread(hdr, 1u, sizeof(hdr), f);
    fclose(f);
    if (got != sizeof(hdr)) return 0u;
    if (hdr[0] != MALPHAS_RELOADER_SPV_MAGIC) return 0u;
    if (((hdr[1] >> 16u) & 0xFFu) < 1u) return 0u;
    if (hdr[4] != 0u) return 0u;
    return 1u;
}

static inline uint32_t malphas_reloader_validate_mpak(const char* path) {
    uint64_t fsz = 0ULL;
    if (!malphas_reloader_file_size(path, &fsz)) return 0u;
    if (fsz < 64ULL) return 0u;
    FILE* f = fopen(path, "rb");
    if (!f) return 0u;
    uint8_t raw[64];
    size_t got = fread(raw, 1u, sizeof(raw), f);
    fclose(f);
    if (got != sizeof(raw)) return 0u;
    uint64_t magic = 0ULL;
    uint32_t ver = 0u;
    uint32_t entry_count = 0u;
    uint64_t toc_offset = 0ULL;
    uint64_t total_size = 0ULL;
    memcpy(&magic,       raw + 0u,  sizeof(magic));
    memcpy(&ver,         raw + 8u,  sizeof(ver));
    memcpy(&entry_count, raw + 16u, sizeof(entry_count));
    memcpy(&toc_offset,  raw + 24u, sizeof(toc_offset));
    memcpy(&total_size,  raw + 40u, sizeof(total_size));
    if (magic != MALPHAS_RELOADER_MPAK_MAGIC || ver != 1u || entry_count > 1048576u) return 0u;
    if (total_size < 64ULL || total_size > fsz) return 0u;
    if (toc_offset < 64ULL || toc_offset > total_size) return 0u;
    const uint64_t toc_bytes = (uint64_t)entry_count * 32ULL;
    if (toc_bytes > total_size - toc_offset) return 0u;
    return 1u;
}

static inline int32_t malphas_reloader_init(
    MalphasAssetReloader*              r,
    const MalphasAssetReloaderConfig*  cfg,
    const MalphasAssetReloadCallbacks* cbs
) {
    if (!r) return -1;
    memset(r, 0, sizeof(*r));
    r->shader_watch_id  = -1;
    r->asset_watch_id   = -1;
    r->system_watch_id  = -1;
    r->project_watch_id = -1;
    r->stage_watch_id   = -1;
    r->systems_lib_watch_id = -1;
    if (cbs) r->callbacks = *cbs;

    r->watcher = malphas_watcher_create();
    if (!r->watcher) return -2;

    if (!cfg) return 0;
    r->verbose_log = cfg->verbose_log;
    malphas_watcher_set_debounce_ms(r->watcher, cfg->debounce_ms);

    if (cfg->shader_dir && cfg->shader_dir[0]) {
        malphas_reloader_copy_str(r->shader_dir, sizeof(r->shader_dir), cfg->shader_dir);
        r->shader_watch_id = malphas_watcher_add_dir_kind(r->watcher, cfg->shader_dir, MALPHAS_WATCH_KIND_SHADER);
    }
    if (cfg->asset_dir && cfg->asset_dir[0]) {
        r->asset_watch_id = malphas_watcher_add_dir_kind(r->watcher, cfg->asset_dir, MALPHAS_WATCH_KIND_ASSET);
    }
    if (cfg->pak_path && cfg->pak_path[0]) {
        char pak_dir[MALPHAS_RELOADER_PATH_MAX];
        malphas_reloader_copy_str(r->pak_path, sizeof(r->pak_path), cfg->pak_path);
        malphas_reloader_split_parent(
            cfg->pak_path, pak_dir, sizeof(pak_dir), r->pak_basename, sizeof(r->pak_basename)
        );
        int32_t pid = malphas_watcher_add_dir_kind(r->watcher, pak_dir, MALPHAS_WATCH_KIND_ASSET);
        if (r->asset_watch_id < 0 && pid >= 0) r->asset_watch_id = pid;
    }
    if (cfg->systems_dir && cfg->systems_dir[0]) {
        r->system_watch_id = malphas_watcher_add_dir_kind(r->watcher, cfg->systems_dir, MALPHAS_WATCH_KIND_SYSTEM);
    }
    if (cfg->project_root && cfg->project_root[0]) {
        r->project_watch_id = malphas_watcher_add_dir_kind(r->watcher, cfg->project_root, MALPHAS_WATCH_KIND_ASSET);
        char sub[MALPHAS_RELOADER_PATH_MAX];
        if (r->system_watch_id < 0 &&
            snprintf(sub, sizeof(sub), "%s/systems", cfg->project_root) < (int)sizeof(sub)) {
            r->system_watch_id = malphas_watcher_add_dir_kind(r->watcher, sub, MALPHAS_WATCH_KIND_SYSTEM);
        }
        if (snprintf(sub, sizeof(sub), "%s/scenes", cfg->project_root) < (int)sizeof(sub)) {
            (void)malphas_watcher_add_dir_kind(r->watcher, sub, MALPHAS_WATCH_KIND_ASSET);
        }
        if (snprintf(sub, sizeof(sub), "%s/assets", cfg->project_root) < (int)sizeof(sub)) {
            int32_t aid = malphas_watcher_add_dir_kind(r->watcher, sub, MALPHAS_WATCH_KIND_ASSET);
            if (r->asset_watch_id < 0 && aid >= 0) r->asset_watch_id = aid;
        }
    }
    return 0;
}

static inline void malphas_reloader_watch_project_stage(
    MalphasAssetReloader* r, const char* stage_dir, const char* systems_lib_path
) {
    if (!r || !r->watcher) return;
    if (stage_dir && stage_dir[0]) {
        r->stage_watch_id = malphas_watcher_add_dir_kind(r->watcher, stage_dir, MALPHAS_WATCH_KIND_SYSTEM);
    }
    if (systems_lib_path && systems_lib_path[0]) {
        char lib_dir[MALPHAS_RELOADER_PATH_MAX];
        malphas_reloader_split_parent(
            systems_lib_path, lib_dir, sizeof(lib_dir),
            r->systems_lib_basename, sizeof(r->systems_lib_basename)
        );
        r->systems_lib_watch_id = malphas_watcher_add_dir_kind(r->watcher, lib_dir, MALPHAS_WATCH_KIND_SYSTEM);
    }
}

static inline void malphas_reloader_destroy(MalphasAssetReloader* r) {
    if (!r) return;
    if (r->watcher) malphas_watcher_destroy(r->watcher);
    memset(r, 0, sizeof(*r));
    r->shader_watch_id  = -1;
    r->asset_watch_id   = -1;
    r->system_watch_id  = -1;
    r->project_watch_id = -1;
    r->stage_watch_id   = -1;
    r->systems_lib_watch_id = -1;
}

static inline int32_t malphas_reloader_wake_fd(const MalphasAssetReloader* r) {
    return (r && r->watcher) ? malphas_watcher_wake_fd(r->watcher) : -1;
}

#if defined(__linux__)
static inline int32_t malphas_reloader_attach_epoll(const MalphasAssetReloader* r, int32_t epoll_fd) {
    const int32_t wfd = malphas_reloader_wake_fd(r);
    if (epoll_fd < 0 || wfd < 0) return -1;
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events  = EPOLLIN;
    ev.data.fd = (int)wfd;
    return epoll_ctl((int)epoll_fd, EPOLL_CTL_ADD, (int)wfd, &ev);
}
#endif

static inline void malphas_reloader_note_wake(MalphasAssetReloader* r) {
    if (!r || !r->watcher) return;
    const uint64_t now_ms = malphas_watcher_now_ms();
    if (malphas_watcher_drain_os(r->watcher, now_ms) > 0u) {
        r->stats.wake_count += 1u;
    }
}

static inline int32_t malphas_reloader_idle_timeout_ms(
    const MalphasAssetReloader* r,
    int32_t                     base_timeout_ms,
    uint64_t                    now_ms
) {
    if (!r || !r->watcher) return base_timeout_ms;
    const int32_t wt = malphas_watcher_next_timeout_ms(r->watcher, now_ms);
    if (wt < 0) return base_timeout_ms;
    if (base_timeout_ms < 0 || wt < base_timeout_ms) return wt;
    return base_timeout_ms;
}

static inline uint32_t malphas_reloader_poll_at(MalphasAssetReloader* r, uint64_t now_ms) {
    if (!r || !r->watcher) return MALPHAS_RELOAD_NONE;
    MalphasWatchEvent evs[32];
    const uint32_t count = malphas_watcher_poll_at(r->watcher, now_ms, evs, 32u);
    if (count == 0u) return MALPHAS_RELOAD_NONE;

    uint32_t actions = MALPHAS_RELOAD_NONE;
    uint32_t want_spv_reload = 0u;
    uint32_t want_pak_reload = 0u;
    uint32_t rescan = 0u;
    char spv_trigger_file[MALPHAS_WATCH_NAME_MAX];
    char spv_full_path[MALPHAS_RELOADER_PATH_MAX];
    char pak_full_path[MALPHAS_RELOADER_PATH_MAX];
    spv_trigger_file[0] = '\0';
    spv_full_path[0]    = '\0';
    pak_full_path[0]    = '\0';

    for (uint32_t i = 0u; i < count; ++i) {
        const MalphasWatchEvent* ev = &evs[i];
        char full[MALPHAS_RELOADER_PATH_MAX];
        if (malphas_watcher_join_path(r->watcher, ev, full, (uint32_t)sizeof(full)) < 0) {
            malphas_reloader_copy_str(full, sizeof(full), ev->name);
        }
        r->stats.events_seen += 1u;

        if ((ev->mask & MALPHAS_WATCH_RESCAN) != 0u) {
            /* Changes were lost, so treat everything watched as changed. */
            rescan = 1u;
            want_spv_reload = r->shader_dir[0] != '\0';
            want_pak_reload = r->pak_path[0] != '\0';
            malphas_reloader_copy_str(pak_full_path, sizeof(pak_full_path), r->pak_path);
            actions |= MALPHAS_RELOAD_SYSTEM | MALPHAS_RELOAD_SCENE | MALPHAS_RELOAD_ASSET;
            snprintf(r->last_action, sizeof(r->last_action), "rescan:%s", full);
        } else if (ev->kind == MALPHAS_WATCH_KIND_SHADER) {
            r->stats.shader_events += 1u;
            if (malphas_reloader_ends_with_ci(ev->name, ".spv") &&
                (ev->mask & (MALPHAS_WATCH_CREATED | MALPHAS_WATCH_MODIFIED | MALPHAS_WATCH_RENAMED)) != 0u) {
                want_spv_reload = 1u;
                malphas_reloader_copy_str(spv_trigger_file, sizeof(spv_trigger_file), ev->name);
                malphas_reloader_copy_str(spv_full_path, sizeof(spv_full_path), full);
            }
        } else if (ev->kind == MALPHAS_WATCH_KIND_ASSET) {
            r->stats.asset_events += 1u;
            if (malphas_reloader_ends_with_ci(ev->name, ".mpak") &&
                (ev->mask & (MALPHAS_WATCH_CREATED | MALPHAS_WATCH_MODIFIED | MALPHAS_WATCH_RENAMED)) != 0u) {
                if (!r->pak_basename[0] || strcmp(r->pak_basename, ev->name) == 0) {
                    want_pak_reload = 1u;
                    malphas_reloader_copy_str(pak_full_path, sizeof(pak_full_path), full);
                }
            } else if (malphas_reloader_ends_with_ci(ev->name, ".mscene")) {
                r->stats.scene_notices += 1u;
                actions |= MALPHAS_RELOAD_SCENE;
                snprintf(r->last_action, sizeof(r->last_action), "scene:%s", ev->name);
            } else {
                actions |= MALPHAS_RELOAD_ASSET;
                snprintf(r->last_action, sizeof(r->last_action), "asset:%s", ev->name);
            }
        } else if (ev->kind == MALPHAS_WATCH_KIND_SYSTEM ||
                   (r->stage_watch_id >= 0 && (int32_t)ev->watch_id == r->stage_watch_id) ||
                   (r->systems_lib_watch_id >= 0 && (int32_t)ev->watch_id == r->systems_lib_watch_id &&
                    (!r->systems_lib_basename[0] || strcmp(r->systems_lib_basename, ev->name) == 0))) {
            r->stats.system_events += 1u;
            r->stats.system_notices += 1u;
            actions |= MALPHAS_RELOAD_SYSTEM;
            snprintf(r->last_action, sizeof(r->last_action), "system:%s", ev->name);
        }

        if (r->callbacks.on_event) {
            r->callbacks.on_event(r->callbacks.user, ev->kind, ev->mask, full);
        }
    }

    if (want_spv_reload) {
        /* A rescan covers the whole directory, which reload_shaders validates itself. */
        if (!rescan && !malphas_reloader_validate_spv(spv_full_path)) {
            r->stats.shader_reloads_deferred += 1u;
            snprintf(r->last_action, sizeof(r->last_action), "shader-deferred:%s", spv_trigger_file);
            if (r->verbose_log) {
                fprintf(stderr, "ASSET_RELOAD | deferred partial/invalid SPIR-V '%s'\n", spv_full_path);
            }
        } else if (r->callbacks.reload_shaders && r->shader_dir[0]) {
            const int32_t rc = r->callbacks.reload_shaders(r->callbacks.user, r->shader_dir, spv_trigger_file);
            if (rc == 0) {
                r->stats.shader_reloads_ok += 1u;
                actions |= MALPHAS_RELOAD_SHADERS;
                snprintf(r->last_action, sizeof(r->last_action), "shader-ok:%s", spv_trigger_file);
                if (r->verbose_log) {
                    printf("ASSET_RELOAD | shaders reloaded dir=%s trigger=%s total=%u\n",
                           r->shader_dir, spv_trigger_file, r->stats.shader_reloads_ok);
                    fflush(stdout);
                }
            } else {
                r->stats.shader_reloads_failed += 1u;
                snprintf(r->last_action, sizeof(r->last_action), "shader-fail:%d", rc);
                if (r->verbose_log) {
                    fprintf(stderr, "ASSET_RELOAD | shader reload failed rc=%d trigger=%s\n", rc, spv_trigger_file);
                }
            }
        } else {
            actions |= MALPHAS_RELOAD_SHADERS;
            snprintf(r->last_action, sizeof(r->last_action), "shader-ready:%s", spv_trigger_file);
        }
    }

    if (want_pak_reload) {
        if (!malphas_reloader_validate_mpak(pak_full_path)) {
            r->stats.pak_reloads_deferred += 1u;
            snprintf(r->last_action, sizeof(r->last_action), "pak-deferred:%s", pak_full_path);
            if (r->verbose_log) {
                fprintf(stderr, "ASSET_RELOAD | deferred partial/invalid MPAK '%s'\n", pak_full_path);
            }
        } else if (r->callbacks.reload_pak) {
            const int32_t rc = r->callbacks.reload_pak(r->callbacks.user, pak_full_path);
            if (rc == 0) {
                r->stats.pak_reloads_ok += 1u;
                actions |= MALPHAS_RELOAD_PAK;
                snprintf(r->last_action, sizeof(r->last_action), "pak-ok:%s", pak_full_path);
                if (r->verbose_log) {
                    printf("ASSET_RELOAD | pak reloaded path=%s total=%u\n",
                           pak_full_path, r->stats.pak_reloads_ok);
                    fflush(stdout);
                }
            } else {
                r->stats.pak_reloads_failed += 1u;
                snprintf(r->last_action, sizeof(r->last_action), "pak-fail:%d", rc);
                if (r->verbose_log) {
                    fprintf(stderr, "ASSET_RELOAD | pak reload failed rc=%d path=%s\n", rc, pak_full_path);
                }
            }
        } else {
            actions |= MALPHAS_RELOAD_PAK;
            snprintf(r->last_action, sizeof(r->last_action), "pak-ready:%s", pak_full_path);
        }
    }

    if (r->verbose_log && (actions & (MALPHAS_RELOAD_SYSTEM | MALPHAS_RELOAD_SCENE | MALPHAS_RELOAD_ASSET)) != 0u) {
        printf("ASSET_RELOAD | action=%s events=%u sys=%u scene=%u\n",
               r->last_action, r->stats.events_seen, r->stats.system_notices, r->stats.scene_notices);
        fflush(stdout);
    }
    return actions;
}

static inline uint32_t malphas_reloader_poll(MalphasAssetReloader* r) {
    return malphas_reloader_poll_at(r, malphas_watcher_now_ms());
}

#endif /* MALPHAS_PAL_ASSET_RELOAD_H */
