/* Workspace write sandbox, approval diff marks, staged libraries, project library reload and page leaks (POSIX).
   Built with -shared -DFIXTURE_VERSION=N, this file is the project library that the gate reloads and a core that allocates
   one page. Version 2 leaks it. */
#ifdef FIXTURE_VERSION
#include "malphas_abi.h"
int32_t malphas_reload(MalphasHostTable* host, uint64_t world) { (void)host; (void)world; return 0; }
int32_t malphas_system_tick(uint64_t a, uint64_t b, uint32_t c, uint64_t d) {
    (void)a; (void)b; (void)c; (void)d; return FIXTURE_VERSION;
}
int32_t malphas_init(MalphasHostTable* host) {
    host->frame_state->world_state_ptr = (uint64_t)(uintptr_t)host->alloc_pages(4096u, 64u);
    return 0;
}
int32_t malphas_tick(MalphasHostTable* host) {
    if (host->frame_state->frame_flags & MALPHAS_FRAME_FLAG_CLOSE_REQUEST) host->frame_state->frame_flags = MALPHAS_FRAME_FLAG_CLOSE_APPROVED;
    return 0;
}
void malphas_shutdown(MalphasHostTable* host) {
    if (FIXTURE_VERSION == 1) host->free_pages((void*)(uintptr_t)host->frame_state->world_state_ptr, 4096u);
    host->frame_state->world_state_ptr = 0u;
}
#else
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pal_ai.h"
#include <stddef.h>
#include "pal_posix_host.h"
#include "pal_project.h"

#define CHECK(expr, what) do { if (!(expr)) { fprintf(stderr, "FAIL PAL SANDBOX: %s\n", (what)); ++failures; } } while (0)

static int failures = 0;

static void write_bytes(const char* path, char fill, int count) {
    FILE* f = fopen(path, "wb");
    if (!f) { perror(path); exit(2); }
    for (int i = 0; i < count; ++i) fputc(fill, f);
    fclose(f);
}

static int copy_file(const char* src, const char* dst) {
    FILE* in = fopen(src, "rb");
    FILE* out = fopen(dst, "wb");
    int ok = in != NULL && out != NULL;
    char buf[16384];
    size_t n;
    while (ok && (n = fread(buf, 1u, sizeof(buf), in)) > 0u) ok = fwrite(buf, 1u, n, out) == n;
    if (in) fclose(in);
    if (out && fclose(out) != 0) ok = 0;
    return ok;
}

/* Publishes a build in the working directory, as scripts/project_editor.py does. */
static int publish(const char* lib, uint32_t generation) {
    char name[32];
    snprintf(name, sizeof(name), "systems-%u" PAL_PROJECT_LIB_SUFFIX, generation);
    FILE* ready = copy_file(lib, name) ? fopen("ready", "wb") : NULL;
    if (!ready) return 0;
    fprintf(ready, "%u 0\n\n", generation);
    return fclose(ready) == 0;
}

/* A core that runs the systems it finds in the project table. */
static int32_t core_tick(MalphasHostTable* host) {
    const MalphasFrameState* frame = host->frame_state;
    if (!(frame->frame_flags & MALPHAS_FRAME_FLAG_PROJECT)) return 0;
    const ProjectIo* io = (const ProjectIo*)(uintptr_t)frame->io_table_ptr;
    return io->tick ? io->tick(0u, 0u, 0u, 0u) : -1;
}

int main(int argc, char** argv) {
    if (argc != 3) { fprintf(stderr, "usage: %s <library returning 1> <library returning 2>\n", argv[0]); return 2; }
    char ws[] = "/tmp/malphas_sandbox_XXXXXX";
    if (!mkdtemp(ws) || chdir(ws) != 0) return 2;
    if (mkdir(".git", 0700) || mkdir(".git/hooks", 0700) || symlink(".git/hooks", "hk") || symlink(".git", "meta")) return 2;
    write_bytes(".git/config", 'c', 8); /* existing target: the other links take the parent branch */

    static const char* linked[] = { "hk/new-file", "meta/config", "meta/hooks/new-file" };
    char abs_p[1024];
    for (uint32_t i = 0u; i < sizeof(linked) / sizeof(linked[0]); ++i) {
        CHECK(!pal_ai_resolve_workspace_path(ws, linked[i], abs_p, sizeof(abs_p)), linked[i]);
    }

    char rel[64], req[1024], res[4096], next[401];
    memset(rel, 'a', 60); memcpy(rel + 60, ".md", 4);
    memset(next, 'n', 400); next[400] = '\0';
    memcpy(next, "NEWSTART", 8);
    write_bytes(rel, 'o', 600);
    MalphasFileSnapRing* ring = pal_ai_file_ring_create();
    snprintf(req, sizeof(req), "{\"tool\":\"write_file\",\"path\":\"%s\",\"content\":\"%s\"}", rel, next);
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws, req, 1u, res, sizeof(res)) == 1, "stage write");
    CHECK(strstr(res, "NEWSTART") != NULL, "long path keeps the new content in the diff");
    CHECK(strstr(res, "o\\n[truncated]\\n+ ") != NULL, "cut old content is marked");
    CHECK(strstr(res, "n\\n[truncated]\"}") != NULL, "cut new content is marked");
    CHECK(strstr(res, "\"new_bytes\":400,\"diff_truncated\":true") != NULL, "truncation fields");
    pal_ai_file_ring_destroy(ring);

    /* Control bytes must show up in the preview, in the old content too. */
    FILE* old = fopen("ctl.txt", "wb");
    if (!old || fwrite("a\0b\rc", 1u, 5u, old) != 5u || fclose(old) != 0) return 2;
    ring = pal_ai_file_ring_create();
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws, "{\"tool\":\"write_file\",\"path\":\"ctl.txt\",\"content\":\"x\\b\\f\\u001b[2K\\u007f\"}",
                                        1u, res, sizeof(res)) == 1, "stage control bytes");
    CHECK(strstr(res, "- a\\\\u0000b\\\\u000dc\\n+ x\\\\u0008\\\\u000c\\\\u001b[2K\\\\u007f\"") != NULL, "control bytes are visible");
    pal_ai_file_ring_destroy(ring);

    /* The worst-case expansion must still give a complete reply that admits the cut. */
    char big[2560];
    size_t n = (size_t)snprintf(big, sizeof(big), "{\"tool\":\"write_file\",\"path\":\"ctl.txt\",\"content\":\"");
    for (int i = 0; i < 384; ++i) n += (size_t)snprintf(big + n, sizeof(big) - n, "\\u0001");
    snprintf(big + n, sizeof(big) - n, "\"}");
    ring = pal_ai_file_ring_create();
    CHECK(pal_ai_exec_workspace_tool_ex(ring, ws, big, 1u, res, sizeof(res)) == 1, "stage many control bytes");
    CHECK(strstr(res, "\"diff_truncated\":true") != NULL && strstr(res, "\\n[truncated]\"}") != NULL, "expanded diff stays whole");
    pal_ai_file_ring_destroy(ring);

    /* A key at the top level wins over an earlier nested one, which only answers when the top has none. */
    char val[32];
    CHECK(pal_ai_json_find_str("{\"a\":{\"k\":\"in\"},\"k\":\"top\"}", "k", val, sizeof(val)) == 1 && strcmp(val, "top") == 0, "top-level key wins");
    CHECK(pal_ai_json_find_str("{\"a\":{\"k\":\"in\"},\"b", "k", val, sizeof(val)) == 1 && strcmp(val, "in") == 0, "nested key found");
    CHECK(!pal_ai_json_has_top_key("{\"a\":{\"k\":1}}", "k"), "nested key is not a top key");
    CHECK(pal_ai_json_find_str("{\"k\":\"0123456789\"}", "k", val, 11u) == 1 && !pal_ai_json_find_str("{\"k\":\"0123456789\"}", "k", val, 10u), "value limit");
    CHECK(pal_ai_json_append_escaped(val, 14u, 0u, "01234567\x01" "9\"tail", 15u) == 12u && strcmp(val, "012345679\\\"t") == 0, "escape stops at the capacity");

    /* A link planted at the former fixed staging name must not receive the core bytes. */
    char planted[256], victim[256], kept[16] = {0};
    snprintf(victim, sizeof(victim), "%s/victim", ws);
    write_bytes(victim, 'v', 4);
    write_bytes("core", 'x', 8);
    snprintf(planted, sizeof(planted), "/tmp/malphas_core_%d_7.so", (int)getpid());
    if (symlink(victim, planted) != 0) return 2;
    CoreModule module;
    CHECK(core_load_staged("core", 7u, &module) != 0, "a non-ELF core is rejected");
    unlink(planted);
    FILE* f = fopen(victim, "rb");
    CHECK(f && fread(kept, 1u, sizeof(kept) - 1u, f) == 4u && memcmp(kept, "vvvv", 4) == 0, "staging followed a planted link");
    if (f) fclose(f);
    CHECK(access(module.staged_path, F_OK) != 0, "failed load leaves no staged file");

    /* The host can die at any time after a load: no staged copy may stay behind. */
    CHECK(core_load_staged(argv[1], 8u, &module) == 0, "load a core");
    CHECK(module.staged_path[0] != '\0' && access(module.staged_path, F_OK) != 0, "a loaded core leaves no file");
    core_unload(&module);

    /* A rebuilt library renamed over the loaded one must replace the running code. */
    MalphasFrameState frame = {0};
    MalphasHostTable host = { .frame_state = &frame };
    ProjectIo io = {0};
    void* active = NULL;
    void* replaced = NULL; /* Tick of the first build */
    for (int version = 1; version <= 2; ++version) {
        CHECK(copy_file(argv[version], "next.so") && rename("next.so", "lib.so") == 0, "publish project library");
        char lib[256];
        snprintf(lib, sizeof(lib), "%s/lib.so", ws);
        CHECK(project_load_library(&io, lib, &active, &host) == 0, "load project library");
        CHECK(io.tick && io.tick(0u, 0u, 0u, 0u) == version, "reload runs the new project code");
        if (version == 1) memcpy(&replaced, &io.tick, sizeof(replaced));
    }
    Dl_info mapped;
    CHECK(dladdr(replaced, &mapped) != 0, "a replaced build stays open");
    if (active) dlclose(active);
    unlink("lib.so");

    /* Without a file watch, the host looks for a new build every 12 frames and after an idle wait. */
    MalphasHostIoTable plain = {0};
    frame.io_table_ptr = (uint64_t)(uintptr_t)&plain;
    ProjectHost project = { .stage = ws, .updates_fd = -1 };
    CHECK(project_tick(&project, core_tick, &host, 0u) == 0, "a run without a project keeps the plain table");
    project.io.root = ws;
    ProjectHost bare = { .io = { .root = ws }, .updates_fd = -1 };
    CHECK(project_tick(&project, core_tick, &host, 0u) == -1 && project.io.status == 1, "an empty stage waits for its first build");
    CHECK(project_tick(&bare, core_tick, &host, 0u) == -1 && bare.io.status == 0, "without a stage no build is expected");
    static const struct { uint32_t build, idle; uint64_t frame; int32_t runs; } ticks[] = {
        { 1u, 0u, 11u, -1 }, { 1u, 0u, 12u, 1 }, { 2u, 0u, 13u, 1 }, { 2u, 1u, 14u, 2 },
    };
    for (uint32_t i = 0u; i < sizeof(ticks) / sizeof(ticks[0]); ++i) {
        if (i == 0u || ticks[i].build != ticks[i - 1u].build) CHECK(publish(argv[ticks[i].build], ticks[i].build), "publish a build");
        frame.frame_index = ticks[i].frame;
        frame.request_idle_wait = ticks[i].idle;
        CHECK(project_tick(&project, core_tick, &host, 0u) == ticks[i].runs, "the core runs the newest build that was looked up");
        CHECK(frame.io_table_ptr == (uint64_t)(uintptr_t)&plain && frame.frame_flags == 0u, "the tick leaves the plain table");
        if (i == 1u) memcpy(&replaced, &project.io.tick, sizeof(replaced));
    }
    CHECK(dladdr(replaced, &mapped) != 0, "a replaced stage build stays open");
    if (project.systems) dlclose(project.systems);
    unlink("ready"); unlink("systems-1" PAL_PROJECT_LIB_SUFFIX); unlink("systems-2" PAL_PROJECT_LIB_SUFFIX);

    /* A live page is reported, and changes the exit code only under MALPHAS_STRICT=1. */
    void* kept_page = host_alloc_pages(8192u, 64u);
    host_free_pages(host_alloc_pages(4096u, 64u), 4096u);
    host_free_pages(NULL, 4096u);
    CHECK(kept_page && g_total_page_allocs == 2 && g_total_page_frees == 1, "pages are counted");
    CHECK(g_live_page_allocs == 1 && g_live_page_bytes == 8192, "the unfreed page is live");
    CHECK(host_check_page_leaks("1") == 6, "a leak fails a strict host");
    CHECK(host_check_page_leaks(NULL) == 0 && host_check_page_leaks("0") == 0, "a leak is only reported by default");
    host_free_pages(kept_page, 8192u);
    CHECK(host_check_page_leaks("1") == 0, "balanced pages report no leak");

    /* A log line reaches a piped stdout while the host still runs. */
    int log_pipe[2];
    const int terminal = dup(STDOUT_FILENO);
    if (terminal < 0 || pipe(log_pipe) != 0 || fcntl(log_pipe[0], F_SETFL, O_NONBLOCK) != 0) return 2;
    if (dup2(log_pipe[1], STDOUT_FILENO) < 0) return 2;
    host_log_msg(1u, "ready", 5u);
    char line[16];
    const ssize_t got = read(log_pipe[0], line, sizeof(line));
    if (dup2(terminal, STDOUT_FILENO) < 0) return 2;
    close(terminal); close(log_pipe[0]); close(log_pipe[1]);
    CHECK(got == 6 && memcmp(line, "ready\n", 6u) == 0, "a log line reaches the pipe at once");

    unlink(rel); unlink("core"); unlink("victim"); unlink("hk"); unlink("meta"); unlink("ctl.txt"); unlink(".git/config");
    rmdir(".git/hooks"); rmdir(".git");
    if (chdir("/") != 0 || rmdir(ws) != 0) return 2;
    if (failures == 0) printf("PASS PAL SANDBOX\n");
    return failures != 0;
}
#endif
