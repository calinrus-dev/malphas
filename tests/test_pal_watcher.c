/*
 * Native C11 AssetWatcher & AssetReloader test suite:
 *   - Path classification (.mojo / .slang / .spv / .mpak / .mscene / .glb)
 *   - Editor swap/temp/dotfile filtering
 *   - Multi-directory watching + deduplication
 *   - Deterministic debounce window & burst coalescing
 *   - MalphasAssetReloader lifecycle, Linux epoll wake, and partial-write guards
 * Compiled and executed under ASan/UBSan via scripts/verify_abi.py --compile-pal.
 */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_asset_reload.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
  #include <direct.h>
  #include <windows.h>
  #define MKDIR_TMP(p) _mkdir(p)
  #define RMDIR_TMP(p) _rmdir(p)
  static void tiny_sleep_ms(uint32_t ms) { Sleep(ms); }
#else
  #include <fcntl.h>
  #include <poll.h>
  #include <sys/stat.h>
  #include <time.h>
  #include <unistd.h>
  #define MKDIR_TMP(p) mkdir((p), 0700)
  #define RMDIR_TMP(p) rmdir(p)
  static void tiny_sleep_ms(uint32_t ms) {
      struct timespec ts;
      ts.tv_sec  = (time_t)(ms / 1000u);
      ts.tv_nsec = (long)((ms % 1000u) * 1000000u);
      nanosleep(&ts, NULL);
  }
#endif

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, msg);                        \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

static int write_bytes_file(const char* path, const void* data, size_t len) {
    FILE* f = fopen(path, "wb");
    if (!f) return -1;
    size_t w = (len > 0u) ? fwrite(data, 1u, len, f) : 0u;
    fclose(f);
    return (w == len) ? 0 : -2;
}

static int write_text_file(const char* path, const char* text) {
    return write_bytes_file(path, text, strlen(text));
}

static int write_valid_spv(const char* path, uint32_t bound) {
    uint32_t words[5] = { 0x07230203u, 0x00010500u, 0u, bound, 0u };
    return write_bytes_file(path, words, sizeof(words));
}

static int write_valid_mpak(const char* path, uint32_t flags) {
    uint8_t hdr[64];
    memset(hdr, 0, sizeof(hdr));
    uint64_t magic = MALPHAS_RELOADER_MPAK_MAGIC;
    uint32_t ver = 1u;
    uint32_t entries = 0u;
    uint64_t off = 64ULL;
    memcpy(hdr + 0u,  &magic,   sizeof(magic));
    memcpy(hdr + 8u,  &ver,     sizeof(ver));
    memcpy(hdr + 12u, &flags,   sizeof(flags));
    memcpy(hdr + 16u, &entries, sizeof(entries));
    memcpy(hdr + 24u, &off,     sizeof(off));
    memcpy(hdr + 32u, &off,     sizeof(off));
    memcpy(hdr + 40u, &off,     sizeof(off));
    return write_bytes_file(path, hdr, sizeof(hdr));
}

static uint32_t poll_with_retries(MalphasAssetWatcher* w, MalphasWatchEvent* evs, uint32_t cap) {
    for (int attempt = 0; attempt < 25; ++attempt) {
        uint32_t n = malphas_watcher_poll(w, evs, cap);
        if (n > 0u) return n;
        tiny_sleep_ms(10u);
    }
    return 0u;
}

static uint32_t drain_with_retries(MalphasAssetWatcher* w, uint64_t now_ms) {
    for (int attempt = 0; attempt < 40; ++attempt) {
        uint32_t n = malphas_watcher_drain_os(w, now_ms);
        if (n > 0u) return n;
        tiny_sleep_ms(10u);
    }
    return 0u;
}

typedef struct ReloadSpy {
    uint32_t shader_calls;
    uint32_t pak_calls;
    uint32_t event_calls;
    int32_t  fail_next_shader;
    char     last_shader_file[MALPHAS_WATCH_NAME_MAX];
    char     last_pak_path[MALPHAS_RELOADER_PATH_MAX];
} ReloadSpy;

static int32_t spy_reload_shaders(void* user, const char* shader_dir, const char* changed_file) {
    (void)shader_dir;
    ReloadSpy* s = (ReloadSpy*)user;
    s->shader_calls += 1u;
    malphas_reloader_copy_str(s->last_shader_file, sizeof(s->last_shader_file), changed_file);
    if (s->fail_next_shader) {
        s->fail_next_shader = 0;
        return -7;
    }
    return 0;
}

static int32_t spy_reload_pak(void* user, const char* pak_path) {
    ReloadSpy* s = (ReloadSpy*)user;
    s->pak_calls += 1u;
    malphas_reloader_copy_str(s->last_pak_path, sizeof(s->last_pak_path), pak_path);
    return 0;
}

static void spy_on_event(void* user, uint32_t kind, uint32_t mask, const char* full_path) {
    (void)kind; (void)mask; (void)full_path;
    ReloadSpy* s = (ReloadSpy*)user;
    s->event_calls += 1u;
}

static int test_classification_and_filters(void) {
    CHECK(malphas_watcher_classify_path("player.mojo") == MALPHAS_WATCH_KIND_SYSTEM, "classify .mojo");
    CHECK(malphas_watcher_classify_path("tonemap.slang") == MALPHAS_WATCH_KIND_SHADER, "classify .slang");
    CHECK(malphas_watcher_classify_path("vis.spv") == MALPHAS_WATCH_KIND_SHADER, "classify .spv");
    CHECK(malphas_watcher_classify_path("VIS.SPV") == MALPHAS_WATCH_KIND_SHADER, "classify .SPV case-insensitive");
    CHECK(malphas_watcher_classify_path("sanctum.mscene") == MALPHAS_WATCH_KIND_ASSET, "classify .mscene");
    CHECK(malphas_watcher_classify_path("showcase.mpak") == MALPHAS_WATCH_KIND_ASSET, "classify .mpak");
    CHECK(malphas_watcher_classify_path("hero.GLB") == MALPHAS_WATCH_KIND_ASSET, "classify .GLB case-insensitive");
    CHECK(malphas_watcher_classify_path("sky.hdr") == MALPHAS_WATCH_KIND_ASSET, "classify .hdr");
    CHECK(malphas_watcher_classify_path("ui_atlas.mui") == MALPHAS_WATCH_KIND_ASSET, "classify .mui");
    CHECK(malphas_watcher_classify_path("readme.txt") == MALPHAS_WATCH_KIND_OTHER, "classify .txt");
    CHECK(malphas_watcher_classify_path("") == MALPHAS_WATCH_KIND_OTHER, "classify empty");
    CHECK(malphas_watcher_classify_path(NULL) == MALPHAS_WATCH_KIND_OTHER, "classify NULL");

    CHECK(strcmp(malphas_watcher_kind_name(MALPHAS_WATCH_KIND_SYSTEM), "system") == 0, "kind_name system");
    CHECK(strcmp(malphas_watcher_kind_name(MALPHAS_WATCH_KIND_SHADER), "shader") == 0, "kind_name shader");
    CHECK(strcmp(malphas_watcher_kind_name(MALPHAS_WATCH_KIND_ASSET), "asset") == 0, "kind_name asset");
    CHECK(strcmp(malphas_watcher_kind_name(MALPHAS_WATCH_KIND_OTHER), "other") == 0, "kind_name other");

    /* Ignored editor swap/temp/dot files */
    CHECK(malphas_watcher_should_ignore_name(NULL) == 1u, "ignore NULL");
    CHECK(malphas_watcher_should_ignore_name("") == 1u, "ignore empty");
    CHECK(malphas_watcher_should_ignore_name(".swap.tmp") == 1u, "ignore dotfile");
    CHECK(malphas_watcher_should_ignore_name(".#move.mojo") == 1u, "ignore emacs lock");
    CHECK(malphas_watcher_should_ignore_name("#move.mojo#") == 1u, "ignore emacs autosave");
    CHECK(malphas_watcher_should_ignore_name("move.mojo~") == 1u, "ignore tilde backup");
    CHECK(malphas_watcher_should_ignore_name("4913") == 1u, "ignore vim probe");
    CHECK(malphas_watcher_should_ignore_name("vis.spv.tmp") == 1u, "ignore .tmp");
    CHECK(malphas_watcher_should_ignore_name("vis.spv.tmp.8812") == 1u, "ignore atomic .tmp.pid");
    CHECK(malphas_watcher_should_ignore_name("showcase.mpak.part") == 1u, "ignore .part");
    CHECK(malphas_watcher_should_ignore_name("level.mscene.swp") == 1u, "ignore .swp");
    CHECK(malphas_watcher_should_ignore_name("move.mojo.bak") == 1u, "ignore .bak");
    CHECK(malphas_watcher_should_ignore_name("move.mojo") == 0u, "keep .mojo");
    CHECK(malphas_watcher_should_ignore_name("visibility.vert.spv") == 0u, "keep .spv");
    CHECK(malphas_watcher_should_ignore_name("showcase.mpak") == 0u, "keep .mpak");
    return 0;
}

static int test_multi_dir_and_debounce(const char* root) {
    char d_sh[320], d_as[320], d_sy[320], d_sh_slash[324];
    snprintf(d_sh, sizeof(d_sh), "%s/shaders", root);
    snprintf(d_as, sizeof(d_as), "%s/assets", root);
    snprintf(d_sy, sizeof(d_sy), "%s/systems", root);
    snprintf(d_sh_slash, sizeof(d_sh_slash), "%s/shaders/", root);
    CHECK(MKDIR_TMP(d_sh) == 0 && MKDIR_TMP(d_as) == 0 && MKDIR_TMP(d_sy) == 0, "mkdir multi-dir");

    MalphasAssetWatcher* w = malphas_watcher_create();
    CHECK(w != NULL, "watcher create");
    int32_t wid_sh = malphas_watcher_add_dir_kind(w, d_sh, MALPHAS_WATCH_KIND_SHADER);
    int32_t wid_as = malphas_watcher_add_dir_kind(w, d_as, MALPHAS_WATCH_KIND_ASSET);
    int32_t wid_sy = malphas_watcher_add_dir_kind(w, d_sy, MALPHAS_WATCH_KIND_SYSTEM);
    CHECK(wid_sh == 0 && wid_as == 1 && wid_sy == 2, "add 3 typed watch dirs");
    CHECK(malphas_watcher_add_dir_kind(w, d_sh_slash, MALPHAS_WATCH_KIND_SHADER) == wid_sh, "dedupe dir with trailing slash");
    CHECK(malphas_watcher_dir_count(w) == 3u, "dir_count == 3");
    CHECK(malphas_watcher_dir_kind(w, (uint32_t)wid_sh) == MALPHAS_WATCH_KIND_SHADER, "dir_kind shader");
    CHECK(malphas_watcher_dir_kind(w, (uint32_t)wid_as) == MALPHAS_WATCH_KIND_ASSET, "dir_kind asset");
    CHECK(malphas_watcher_dir_kind(w, (uint32_t)wid_sy) == MALPHAS_WATCH_KIND_SYSTEM, "dir_kind system");
    CHECK(malphas_watcher_add_dir(w, "/nonexistent_malphas_dir_xyz_999") < 0, "reject missing dir");
    CHECK(malphas_watcher_next_timeout_ms(w, 1000ULL) == -1, "idle watcher timeout == -1");

    /* 1. Multi-dir creates + swap/dot/temp filter */
    char p_spv[384], p_scn[384], p_sys[384], p_dot[384], p_tmp[384], p_bak[384];
    snprintf(p_spv, sizeof(p_spv), "%s/vis.spv", d_sh);
    snprintf(p_scn, sizeof(p_scn), "%s/level.mscene", d_as);
    snprintf(p_sys, sizeof(p_sys), "%s/move.mojo", d_sy);
    snprintf(p_dot, sizeof(p_dot), "%s/.swap.tmp", d_sy);
    snprintf(p_tmp, sizeof(p_tmp), "%s/vis.spv.tmp", d_sh);
    snprintf(p_bak, sizeof(p_bak), "%s/move.mojo~", d_sy);

    CHECK(write_valid_spv(p_spv, 1u) == 0, "write vis.spv");
    CHECK(write_text_file(p_scn, "mscene-data\n") == 0, "write level.mscene");
    CHECK(write_text_file(p_sys, "def tick(): pass\n") == 0, "write move.mojo");
    CHECK(write_text_file(p_dot, "ignored\n") == 0, "write .swap.tmp");
    CHECK(write_text_file(p_tmp, "ignored\n") == 0, "write vis.spv.tmp");
    CHECK(write_text_file(p_bak, "ignored\n") == 0, "write move.mojo~");

    MalphasWatchEvent evs[16];
    uint32_t seen_sh = 0u, seen_as = 0u, seen_sy = 0u, seen_ignored = 0u;
    for (int round = 0; round < 20 && !(seen_sh && seen_as && seen_sy); ++round) {
        uint32_t n = poll_with_retries(w, evs, 16u);
        for (uint32_t i = 0u; i < n; ++i) {
            if (strcmp(evs[i].name, "vis.spv") == 0) {
                CHECK(evs[i].watch_id == (uint32_t)wid_sh, "vis.spv watch_id");
                CHECK(evs[i].kind == MALPHAS_WATCH_KIND_SHADER, "vis.spv kind SHADER");
                char joined[512];
                CHECK(malphas_watcher_join_path(w, &evs[i], joined, (uint32_t)sizeof(joined)) > 0, "join_path");
                CHECK(strcmp(joined, p_spv) == 0, "join_path exact match");
                seen_sh = 1u;
            } else if (strcmp(evs[i].name, "level.mscene") == 0) {
                CHECK(evs[i].watch_id == (uint32_t)wid_as, "level.mscene watch_id");
                CHECK(evs[i].kind == MALPHAS_WATCH_KIND_ASSET, "level.mscene kind ASSET");
                seen_as = 1u;
            } else if (strcmp(evs[i].name, "move.mojo") == 0) {
                CHECK(evs[i].watch_id == (uint32_t)wid_sy, "move.mojo watch_id");
                CHECK(evs[i].kind == MALPHAS_WATCH_KIND_SYSTEM, "move.mojo kind SYSTEM");
                seen_sy = 1u;
            } else {
                seen_ignored = 1u;
            }
        }
    }
    CHECK(seen_sh && seen_as && seen_sy && !seen_ignored, "multi-dir shader+asset+system events & filters");

    /* 2. Deterministic debounce & burst coalescing
     * Drain any trailing close/size notifications from section 1 before arming the debounce window. */
    tiny_sleep_ms(30u);
    (void)malphas_watcher_flush(w, evs, 16u);
    malphas_watcher_set_debounce_ms(w, 60u);
    CHECK(malphas_watcher_debounce_ms(w) == 60u, "debounce_ms == 60");
    CHECK(write_text_file(p_sys, "def tick(): return 1\n") == 0, "burst modify #1");
    CHECK(drain_with_retries(w, 1000ULL) > 0u, "drain burst #1");
    CHECK(malphas_watcher_pending_count(w) == 1u, "single event queued during debounce");
    CHECK(malphas_watcher_poll_at(w, 1020ULL, evs, 16u) == 0u, "no premature flush before 60ms");
    int32_t tmo = malphas_watcher_next_timeout_ms(w, 1020ULL);
    CHECK(tmo > 0 && tmo <= 60, "remaining debounce timeout in (0, 60]");

    /* Second burst resets debounce deadline to 1030 + 60 = 1090 */
    CHECK(write_text_file(p_sys, "def tick(): return 22\n") == 0, "burst modify #2");
    CHECK(drain_with_retries(w, 1030ULL) > 0u, "drain burst #2");
    CHECK(malphas_watcher_poll_at(w, 1070ULL, evs, 16u) == 0u, "deadline extended by second burst");

    uint32_t n_deb = malphas_watcher_poll_at(w, 1100ULL, evs, 16u);
    CHECK(n_deb == 1u, "burst coalesced into exactly 1 debounced event");
    CHECK(strcmp(evs[0].name, "move.mojo") == 0, "debounced event name");
    CHECK((evs[0].mask & MALPHAS_WATCH_MODIFIED) != 0u, "debounced event MODIFIED");
    CHECK(malphas_watcher_pending_count(w) == 0u, "pending empty after flush");
    CHECK(malphas_watcher_next_timeout_ms(w, 1100ULL) == -1, "timeout returns to -1 when idle");

    /* 3. Delete event + flush */
    malphas_watcher_set_debounce_ms(w, 0u);
    CHECK(remove(p_scn) == 0, "remove level.mscene");
    uint32_t del_hit = 0u;
    for (int round = 0; round < 20 && !del_hit; ++round) {
        uint32_t n_del = poll_with_retries(w, evs, 16u);
        for (uint32_t i = 0u; i < n_del; ++i) {
            if (strcmp(evs[i].name, "level.mscene") == 0 && (evs[i].mask & MALPHAS_WATCH_DELETED) != 0u) {
                del_hit = 1u;
            }
        }
    }
    CHECK(del_hit == 1u, "received DELETED event");

    malphas_watcher_destroy(w);
    (void)remove(p_spv);
    (void)remove(p_sys);
    (void)remove(p_dot);
    (void)remove(p_tmp);
    (void)remove(p_bak);
    (void)RMDIR_TMP(d_sh);
    (void)RMDIR_TMP(d_as);
    (void)RMDIR_TMP(d_sy);
    return 0;
}

static int test_asset_reloader_lifecycle(const char* root) {
    char d_sh[320], d_as[320], d_pr[320], d_sy[320], d_sc[320];
    snprintf(d_sh, sizeof(d_sh), "%s/r_shaders", root);
    snprintf(d_as, sizeof(d_as), "%s/r_assets", root);
    snprintf(d_pr, sizeof(d_pr), "%s/r_proj", root);
    snprintf(d_sy, sizeof(d_sy), "%s/r_proj/systems", root);
    snprintf(d_sc, sizeof(d_sc), "%s/r_proj/scenes", root);
    CHECK(MKDIR_TMP(d_sh) == 0 && MKDIR_TMP(d_as) == 0 && MKDIR_TMP(d_pr) == 0 &&
          MKDIR_TMP(d_sy) == 0 && MKDIR_TMP(d_sc) == 0, "mkdir reloader dirs");

    char p_spv[384], p_pak[384], p_sys[384], p_scn[384];
    snprintf(p_spv, sizeof(p_spv), "%s/visibility.vert.spv", d_sh);
    snprintf(p_pak, sizeof(p_pak), "%s/showcase.mpak", d_as);
    snprintf(p_sys, sizeof(p_sys), "%s/player.mojo", d_sy);
    snprintf(p_scn, sizeof(p_scn), "%s/sanctum.mscene", d_sc);

    ReloadSpy spy;
    memset(&spy, 0, sizeof(spy));
    MalphasAssetReloader rel;
    const MalphasAssetReloaderConfig cfg = { d_sh, d_as, p_pak, d_pr, NULL, 50u, 0u };
    const MalphasAssetReloadCallbacks cbs = { &spy, spy_reload_shaders, spy_reload_pak, spy_on_event };
    CHECK(malphas_reloader_init(&rel, &cfg, &cbs) == 0, "reloader init");
    CHECK(malphas_watcher_dir_count(rel.watcher) >= 4u, "reloader watches shaders+assets+proj+systems+scenes");
    CHECK(malphas_reloader_idle_timeout_ms(&rel, -1, 1000ULL) == -1, "reloader idle timeout == -1");

#if defined(__linux__)
    int epfd = epoll_create1(EPOLL_CLOEXEC);
    CHECK(epfd >= 0, "epoll_create1");
    CHECK(malphas_reloader_attach_epoll(&rel, epfd) == 0, "attach reloader to epoll");
    struct epoll_event eev;
    CHECK(epoll_wait(epfd, &eev, 1, 0) == 0, "epoll quiet when idle");
#endif

    /* 1. Partial/corrupt SPIR-V write must be deferred safely without calling reload_shaders */
    uint8_t partial_spv[8] = { 0x03, 0x02, 0x23, 0x07, 0, 0, 0, 0 };
    CHECK(write_bytes_file(p_spv, partial_spv, sizeof(partial_spv)) == 0, "write partial .spv");
#if defined(__linux__)
    CHECK(epoll_wait(epfd, &eev, 1, 200) == 1, "epoll woke on .spv write");
    CHECK(eev.data.fd == malphas_reloader_wake_fd(&rel), "epoll fd matches watcher wake_fd");
    malphas_reloader_note_wake(&rel);
    CHECK(rel.stats.wake_count >= 1u, "wake_count incremented");
    CHECK(epoll_wait(epfd, &eev, 1, 0) == 0, "inotify drained so epoll does not spin");
#else
    drain_with_retries(rel.watcher, malphas_watcher_now_ms());
#endif
    uint64_t t_after = malphas_watcher_now_ms() + 100ULL;
    uint32_t act = malphas_reloader_poll_at(&rel, t_after);
    CHECK((act & MALPHAS_RELOAD_SHADERS) == 0u, "partial spv did not trigger shader reload");
    CHECK(spy.shader_calls == 0u && rel.stats.shader_reloads_deferred == 1u, "partial spv deferred safely");

    /* 2. Valid SPIR-V write triggers shader reload callback */
    tiny_sleep_ms(15u);
    CHECK(write_valid_spv(p_spv, 42u) == 0, "write valid .spv");
    drain_with_retries(rel.watcher, t_after + 10ULL);
    act = malphas_reloader_poll_at(&rel, t_after + 100ULL);
    CHECK((act & MALPHAS_RELOAD_SHADERS) != 0u, "valid spv triggered shader reload");
    CHECK(spy.shader_calls == 1u && rel.stats.shader_reloads_ok == 1u, "shader_reloads_ok == 1");
    CHECK(strcmp(spy.last_shader_file, "visibility.vert.spv") == 0, "shader trigger file matches");

    /* 3. Partial MPAK write deferred safely; valid MPAK triggers pak reload */
    uint8_t partial_pak[16] = { 'M', 'P', 'A', 'K', '0', '0', '0', '1', 1, 0, 0, 0, 0, 0, 0, 0 };
    CHECK(write_bytes_file(p_pak, partial_pak, sizeof(partial_pak)) == 0, "write partial .mpak");
    drain_with_retries(rel.watcher, t_after + 120ULL);
    act = malphas_reloader_poll_at(&rel, t_after + 220ULL);
    CHECK((act & MALPHAS_RELOAD_PAK) == 0u, "partial mpak skipped");
    CHECK(spy.pak_calls == 0u && rel.stats.pak_reloads_deferred == 1u, "pak_reloads_deferred == 1");

    tiny_sleep_ms(15u);
    CHECK(write_valid_mpak(p_pak, 1u) == 0, "write valid .mpak");
    drain_with_retries(rel.watcher, t_after + 240ULL);
    act = malphas_reloader_poll_at(&rel, t_after + 340ULL);
    CHECK((act & MALPHAS_RELOAD_PAK) != 0u, "valid mpak triggered pak reload");
    CHECK(spy.pak_calls == 1u && rel.stats.pak_reloads_ok == 1u, "pak_reloads_ok == 1");

    /* 4. Project .mojo system + .mscene scene notices */
    CHECK(write_text_file(p_sys, "def step(): pass\n") == 0, "write project system .mojo");
    CHECK(write_text_file(p_scn, "scene: sanctum\n") == 0, "write project scene .mscene");
    uint32_t combined = 0u;
    uint64_t t_proj = t_after + 400ULL;
    for (int round = 0; round < 10 && (combined & (MALPHAS_RELOAD_SYSTEM | MALPHAS_RELOAD_SCENE)) != (MALPHAS_RELOAD_SYSTEM | MALPHAS_RELOAD_SCENE); ++round) {
        drain_with_retries(rel.watcher, t_proj);
        t_proj += 100ULL;
        combined |= malphas_reloader_poll_at(&rel, t_proj);
    }
    CHECK((combined & MALPHAS_RELOAD_SYSTEM) != 0u, "project .mojo triggered SYSTEM notice");
    CHECK((combined & MALPHAS_RELOAD_SCENE) != 0u, "project .mscene triggered SCENE notice");
    CHECK(rel.stats.system_notices >= 1u && rel.stats.scene_notices >= 1u, "system & scene telemetry");

    /* 5. Callback failure increments shader_reloads_failed cleanly */
    spy.fail_next_shader = 1;
    tiny_sleep_ms(15u);
    CHECK(write_valid_spv(p_spv, 99u) == 0, "write valid .spv for failure telemetry");
    drain_with_retries(rel.watcher, t_proj + 10ULL);
    act = malphas_reloader_poll_at(&rel, t_proj + 110ULL);
    CHECK((act & MALPHAS_RELOAD_SHADERS) == 0u, "failed callback did not report SHADERS success");
    CHECK(rel.stats.shader_reloads_failed == 1u, "shader_reloads_failed == 1");

#if defined(__linux__)
    close(epfd);
#endif
    malphas_reloader_destroy(&rel);
    malphas_reloader_destroy(&rel); /* idempotent double-destroy */

    (void)remove(p_spv);
    (void)remove(p_pak);
    (void)remove(p_sys);
    (void)remove(p_scn);
    (void)RMDIR_TMP(d_sy);
    (void)RMDIR_TMP(d_sc);
    (void)RMDIR_TMP(d_pr);
    (void)RMDIR_TMP(d_as);
    (void)RMDIR_TMP(d_sh);
    return 0;
}

/* Changes the watcher cannot report one by one must surface as a rescan, never vanish. */
#if defined(__linux__)
static int wait_for(MalphasAssetWatcher* w, uint32_t watch_id, uint32_t mask, const char* name) {
    MalphasWatchEvent evs[16];
    for (int round = 0; round < 200; ++round) {
        uint32_t n = malphas_watcher_poll(w, evs, 16u);
        for (uint32_t i = 0u; i < n; ++i) {
            if (evs[i].watch_id == watch_id && (evs[i].mask & mask) != 0u &&
                strcmp(evs[i].name, name) == 0) return 1;
        }
        if (n == 0u) tiny_sleep_ms(5u);
    }
    return 0;
}
#endif

static int write_burst(const char* dir, uint32_t count) {
    char path[384];
    for (uint32_t i = 0u; i < count; ++i) {
        snprintf(path, sizeof(path), "%s/burst%u.png", dir, i);
        if (write_text_file(path, "x") != 0) return -1;
    }
    return 0;
}

static void remove_burst(const char* dir, uint32_t count) {
    char path[384];
    for (uint32_t i = 0u; i < count; ++i) {
        snprintf(path, sizeof(path), "%s/burst%u.png", dir, i);
        (void)remove(path);
    }
}

static int test_lost_changes(const char* root) {
    char d_a[320], d_b[320], d_old[320], p_pak[384];
    snprintf(d_a, sizeof(d_a), "%s/l_assets", root);
    snprintf(d_b, sizeof(d_b), "%s/l_other", root);
    snprintf(d_old, sizeof(d_old), "%s/l_other_old", root);
    snprintf(p_pak, sizeof(p_pak), "%s/showcase.mpak", d_a);
    CHECK(MKDIR_TMP(d_a) == 0 && MKDIR_TMP(d_b) == 0, "mkdir lost-change dirs");

    /* 1. A burst larger than the pending queue still reloads the pak written after it. */
    ReloadSpy spy;
    memset(&spy, 0, sizeof(spy));
    MalphasAssetReloader rel;
    const MalphasAssetReloaderConfig cfg = { NULL, d_a, p_pak, NULL, NULL, 0u, 0u };
    const MalphasAssetReloadCallbacks cbs = { &spy, NULL, spy_reload_pak, NULL };
    CHECK(malphas_reloader_init(&rel, &cfg, &cbs) == 0, "reloader init");
    CHECK(write_burst(d_a, 100u) == 0 && write_valid_mpak(p_pak, 1u) == 0, "burst then pak");
    for (int round = 0; round < 40 && spy.pak_calls == 0u; ++round) {
        (void)malphas_reloader_poll(&rel);
        tiny_sleep_ms(5u);
    }
    CHECK(spy.pak_calls > 0u, "pak dropped by the burst is still reloaded");
    malphas_reloader_destroy(&rel);
    remove_burst(d_a, 100u);
    (void)remove(p_pak);

#if defined(__linux__)
    /* 2. A directory deleted and created again, or swapped by rename, is watched again. */
    MalphasAssetWatcher* w = malphas_watcher_create();
    CHECK(w != NULL, "watcher create");
    CHECK(malphas_watcher_add_dir(w, d_a) == 0 && malphas_watcher_add_dir(w, d_b) == 1, "watch two dirs");
    char p_new[384];
    snprintf(p_new, sizeof(p_new), "%s/after.png", d_b);
    for (int swap = 0; swap < 2; ++swap) {
        MalphasWatchEvent evs[16];
        CHECK((swap ? rename(d_b, d_old) : RMDIR_TMP(d_b)) == 0, "take the watched dir away");
        for (int i = 0; i < 5; ++i) { (void)malphas_watcher_poll(w, evs, 16u); tiny_sleep_ms(5u); }
        CHECK(malphas_watcher_next_timeout_ms(w, malphas_watcher_now_ms()) > 0, "retry while the dir is gone");
        CHECK(MKDIR_TMP(d_b) == 0, "create it again");
        CHECK(wait_for(w, 1u, MALPHAS_WATCH_RESCAN, ""), "rescan once the dir is back");
        CHECK(write_text_file(p_new, "x") == 0, "write into the new dir");
        CHECK(wait_for(w, 1u, MALPHAS_WATCH_CREATED, "after.png"), "events from the new dir");
        CHECK(remove(p_new) == 0, "remove after.png");
        CHECK(wait_for(w, 1u, MALPHAS_WATCH_DELETED, "after.png"), "settle");
    }
    (void)RMDIR_TMP(d_old);

    /* A directory that another process holds open reports nothing itself; the idle wait still wakes. */
    const int held = open(d_b, O_RDONLY | O_DIRECTORY);
    struct pollfd wake = { malphas_watcher_wake_fd(w), POLLIN, 0 };
    CHECK(held >= 0 && RMDIR_TMP(d_b) == 0 && MKDIR_TMP(d_b) == 0, "replace a held directory");
    CHECK(poll(&wake, 1u, 1000) == 1, "replacing a held directory wakes the idle wait");
    CHECK(wait_for(w, 1u, MALPHAS_WATCH_RESCAN, ""), "rescan the replaced directory");
    CHECK(close(held) == 0, "release the old directory");

    /* 3. An overflowed kernel queue names no directory, so every one is rescanned. */
    uint32_t queue = 16384u;
    FILE* f = fopen("/proc/sys/fs/inotify/max_queued_events", "r");
    if (f) {
        if (fscanf(f, "%u", &queue) != 1) queue = 16384u;
        fclose(f);
    }
    CHECK(write_burst(d_a, queue) == 0, "overflow the inotify queue");
    CHECK(wait_for(w, 1u, MALPHAS_WATCH_RESCAN, ""), "overflow rescans the untouched dir");
    remove_burst(d_a, queue);
    malphas_watcher_destroy(w);

    /* 4. A .spv that is gone again in the same batch does not swallow the rescan. */
    const MalphasAssetReloaderConfig sh_cfg = { d_b, NULL, NULL, NULL, NULL, 40u, 0u };
    const MalphasAssetReloadCallbacks sh_cbs = { &spy, spy_reload_shaders, NULL, NULL };
    memset(&spy, 0, sizeof(spy));
    CHECK(malphas_reloader_init(&rel, &sh_cfg, &sh_cbs) == 0, "shader reloader init");
    CHECK(rename(d_b, d_old) == 0 && MKDIR_TMP(d_b) == 0, "replace the shader dir");
    (void)malphas_reloader_poll_at(&rel, 1000u);
    snprintf(p_new, sizeof(p_new), "%s/scratch.spv", d_b);
    CHECK(write_text_file(p_new, "x") == 0 && remove(p_new) == 0, "temporary .spv");
    (void)malphas_reloader_poll_at(&rel, 1001u);
    (void)malphas_reloader_poll_at(&rel, 1100u);
    CHECK(spy.shader_calls == 1u, "the rescan still reloads shaders");
    malphas_reloader_destroy(&rel);
    (void)RMDIR_TMP(d_old);
#endif

    (void)RMDIR_TMP(d_a);
    (void)RMDIR_TMP(d_b);
    return 0;
}

int main(void) {
    if (test_classification_and_filters() != 0) return 1;

    char root[256];
#if defined(_WIN32)
    const char* tmp = getenv("TEMP");
    if (!tmp) tmp = ".";
    snprintf(root, sizeof(root), "%s\\malphas_watch_test_%lu", tmp, (unsigned long)GetCurrentProcessId());
#else
    snprintf(root, sizeof(root), "/tmp/malphas_watch_test_%d", (int)getpid());
#endif
    CHECK(MKDIR_TMP(root) == 0, "create temp root dir");

    int rc = test_multi_dir_and_debounce(root);
    if (rc == 0) rc = test_asset_reloader_lifecycle(root);
    if (rc == 0) rc = test_lost_changes(root);
    (void)RMDIR_TMP(root);
    if (rc != 0) return rc;

    printf("PASS PAL_WATCHER | backend=%s multi-dir+debounce+filters+reloader+epoll+partial-write-guard+lost-changes OK\n",
           malphas_watcher_backend_name());
    return 0;
}
