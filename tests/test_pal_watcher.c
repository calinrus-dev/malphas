/*
 * Native C11 AssetWatcher test: creates, modifies, and removes .mojo/.slang/.mscene
 * files in a temporary directory and verifies real OS notifications (inotify on Linux,
 * ReadDirectoryChangesW on Windows, stat-diff on macOS) + coalescing under ASan/UBSan.
 */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "pal_watcher.h"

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

static int write_text_file(const char* path, const char* text) {
    FILE* f = fopen(path, "wb");
    if (!f) return -1;
    size_t n = strlen(text);
    size_t w = fwrite(text, 1u, n, f);
    fclose(f);
    return (w == n) ? 0 : -2;
}

static uint32_t poll_with_retries(MalphasAssetWatcher* w, MalphasWatchEvent* evs, uint32_t cap) {
    for (int attempt = 0; attempt < 25; ++attempt) {
        uint32_t n = malphas_watcher_poll(w, evs, cap);
        if (n > 0u) return n;
        tiny_sleep_ms(10u);
    }
    return 0u;
}

int main(void) {
    CHECK(malphas_watcher_classify_path("player.mojo") == MALPHAS_WATCH_KIND_SYSTEM, "classify .mojo");
    CHECK(malphas_watcher_classify_path("tonemap.slang") == MALPHAS_WATCH_KIND_SHADER, "classify .slang");
    CHECK(malphas_watcher_classify_path("vis.spv") == MALPHAS_WATCH_KIND_SHADER, "classify .spv");
    CHECK(malphas_watcher_classify_path("sanctum.mscene") == MALPHAS_WATCH_KIND_ASSET, "classify .mscene");
    CHECK(malphas_watcher_classify_path("hero.GLB") == MALPHAS_WATCH_KIND_ASSET, "classify .GLB case-insensitive");
    CHECK(malphas_watcher_classify_path("readme.txt") == MALPHAS_WATCH_KIND_OTHER, "classify .txt");

    char dir[256];
#if defined(_WIN32)
    const char* tmp = getenv("TEMP");
    if (!tmp) tmp = ".";
    snprintf(dir, sizeof(dir), "%s\\malphas_watch_test_%lu", tmp, (unsigned long)GetCurrentProcessId());
#else
    snprintf(dir, sizeof(dir), "/tmp/malphas_watch_test_%d", (int)getpid());
#endif
    CHECK(MKDIR_TMP(dir) == 0, "create temp watch dir");

    MalphasAssetWatcher* w = malphas_watcher_create();
    CHECK(w != NULL, "watcher create");
    int32_t wid = malphas_watcher_add_dir(w, dir);
    CHECK(wid == 0, "add temp watch dir");
    CHECK(malphas_watcher_add_dir(w, "/nonexistent_malphas_dir_xyz_999") < 0, "reject missing dir");

    /* 1. Create a .mojo system and a .mscene asset + ignored dotfile */
    char p_sys[320], p_scn[320], p_dot[320];
    snprintf(p_sys, sizeof(p_sys), "%s/move.mojo", dir);
    snprintf(p_scn, sizeof(p_scn), "%s/level.mscene", dir);
    snprintf(p_dot, sizeof(p_dot), "%s/.swap.tmp", dir);
    CHECK(write_text_file(p_sys, "def tick(): pass\n") == 0, "write move.mojo");
    CHECK(write_text_file(p_scn, "mscene-data\n") == 0, "write level.mscene");
    CHECK(write_text_file(p_dot, "ignored\n") == 0, "write .swap.tmp");

    MalphasWatchEvent evs[16];
    uint32_t seen_sys = 0u, seen_scn = 0u, seen_dot = 0u;
    for (int round = 0; round < 20 && !(seen_sys && seen_scn); ++round) {
        uint32_t n = poll_with_retries(w, evs, 16u);
        for (uint32_t i = 0u; i < n; ++i) {
            CHECK(evs[i].watch_id == 0u, "watch_id == 0");
            if (strcmp(evs[i].name, "move.mojo") == 0) {
                CHECK(evs[i].kind == MALPHAS_WATCH_KIND_SYSTEM, "move.mojo classified as SYSTEM");
                seen_sys = 1u;
            } else if (strcmp(evs[i].name, "level.mscene") == 0) {
                CHECK(evs[i].kind == MALPHAS_WATCH_KIND_ASSET, "level.mscene classified as ASSET");
                seen_scn = 1u;
            } else if (evs[i].name[0] == '.') {
                seen_dot = 1u;
            }
        }
    }
    CHECK(seen_sys == 1u && seen_scn == 1u && seen_dot == 0u, "received system+asset events and filtered dotfile");

    /* 2. Modify move.mojo twice in a burst -> coalesced into a single MODIFIED event */
    tiny_sleep_ms(20u);
    CHECK(write_text_file(p_sys, "def tick(): return 1\n") == 0, "modify move.mojo #1");
    CHECK(write_text_file(p_sys, "def tick(): return 22\n") == 0, "modify move.mojo #2");
    tiny_sleep_ms(20u);
    uint32_t sys_hits = 0u;
    for (int round = 0; round < 10 && sys_hits == 0u; ++round) {
        uint32_t n_mod = poll_with_retries(w, evs, 16u);
        for (uint32_t i = 0u; i < n_mod; ++i) {
            if (strcmp(evs[i].name, "move.mojo") == 0 && (evs[i].mask & MALPHAS_WATCH_MODIFIED) != 0u) {
                sys_hits += 1u;
            }
        }
    }
    CHECK(sys_hits == 1u, "burst modify coalesced into 1 MODIFIED event");

    /* 3. Delete level.mscene -> DELETED event (drain any trailing async notifications) */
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
    (void)remove(p_sys);
    (void)remove(p_dot);
    (void)RMDIR_TMP(dir);

    printf("PASS PAL_WATCHER | backend=%s create+coalesced-modify+delete+dotfile-filter OK\n",
           malphas_watcher_backend_name());
    return 0;
}
