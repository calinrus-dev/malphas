/*
 * Native project systems build: manifest parsing, compiler spawn, publication through `ready`,
 * compiler errors and cancellation. This executable is also the mock compiler (`--mock <mode>`).
 */
#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
  #define _DARWIN_C_SOURCE
#endif

#include "pal_project_build.h"

#include <stdlib.h>

#if defined(_WIN32)
  #include <direct.h>
  #define make_dir(p)   _mkdir(p)
  #define remove_dir(p) _rmdir(p)
  #define sleep_ms(ms)  Sleep(ms)
#else
  #include <poll.h>
  #include <sys/stat.h>
  #define make_dir(p)   mkdir((p), 0700)
  #define remove_dir(p) rmdir(p)
  #define sleep_ms(ms)  ((void)poll(NULL, 0, (ms)))
#endif

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                           \
            fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, #cond);    \
            return 1;                                                            \
        }                                                                        \
    } while (0)

#define MANIFEST_HEAD "schema=1\nscenes=main\nassets=assets\n"
#define MANIFEST_TAIL "width=1280\nheight=720\n"

static PalProjectBuild g_build;

/* `ok` writes its own argv as the library, so the test can compare what crossed the process boundary. */
static int mock_compiler(int argc, char** argv) {
    const char* mode = argv[2];
    if (strcmp(mode, "ok") == 0) {
        FILE* out = fopen(argv[argc - 1], "wb");
        if (!out) return 9;
        for (int i = 3; i < argc; ++i) fprintf(out, "%s\n", argv[i]);
        return fclose(out) == 0 ? 0 : 9;
    }
    if (strcmp(mode, "fail") == 0) {
        FILE* out = fopen(argv[argc - 1], "wb");
        if (out) fclose(out);
        for (int i = 0; i < 4000; ++i) fprintf(stderr, "systems/__init__.mojo:1:1: warning: unused\n");
        fprintf(stderr, "systems/__init__.mojo:3:5: error: unknown declaration 'tik'\n");
        return 3;
    }
    if (strcmp(mode, "hang") == 0) {
#if !defined(_WIN32)
        if (fork() < 0) return 9;
#endif
        printf("started\n");
        fflush(stdout);
        for (;;) sleep_ms(1000);
    }
    return 0; /* `silent` reports success without a library */
}

static int read_text(const char* dir, const char* name, char* out, size_t cap) {
    char path[PAL_PROJECT_PATH_CAP];
    if (pal_project_join(path, dir, name) != 0) return -1;
    FILE* file = fopen(path, "rb");
    if (!file) return -1;
    const size_t n = fread(out, 1u, cap - 1u, file);
    fclose(file);
    out[n] = '\0';
    return 0;
}

static int write_text(const char* dir, const char* name, const char* text) {
    char path[PAL_PROJECT_PATH_CAP];
    if (pal_project_join(path, dir, name) != 0) return -1;
    FILE* file = fopen(path, "wb");
    if (!file) return -1;
    const int written = fputs(text, file);
    return (fclose(file) == 0 && written >= 0) ? 0 : -1;
}

/* Reads `ready` with the format string of project_refresh. */
static uint32_t ready_generation(const char* stage) {
    char path[PAL_PROJECT_PATH_CAP];
    unsigned int generation = 0u;
    int status = -1;
    if (pal_project_join(path, stage, "ready") != 0) return 0u;
    FILE* file = fopen(path, "r");
    if (!file) return 0u;
    const int fields = fscanf(file, "%u %d\n", &generation, &status);
    fclose(file);
    return (fields == 2 && status == 0) ? generation : 0u;
}

static int32_t wait_build(PalProjectBuild* b) {
    int32_t state = PAL_PROJECT_BUILD_RUNNING;
    for (int i = 0; i < 6000 && state == PAL_PROJECT_BUILD_RUNNING; ++i) {
        state = pal_project_build_poll(b);
        if (state == PAL_PROJECT_BUILD_RUNNING) sleep_ms(5);
    }
    return state;
}

static int test_manifest(void) {
    static const struct { const char* text; int32_t rc; } cases[] = {
        { MANIFEST_HEAD "systems=systems\n" MANIFEST_TAIL, 0 },
        { "# note\r\n\r\n" MANIFEST_HEAD "systems=game_2\r\npak=level\n" "width=1\nheight=1", 0 },
        { "", -1 },
        { MANIFEST_HEAD MANIFEST_TAIL, -1 },
        { "scenes=main\nassets=assets\nsystems=systems\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=systems\nwidth=1280\nhei", -1 },
        { MANIFEST_HEAD "systems=systems\nsystems=other\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=systems\nhook=run\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=../evil\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=..\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=/etc\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=a;touch b\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=$(id)\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=sys\x01tems\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=COM1\n" MANIFEST_TAIL, -1 },
        { MANIFEST_HEAD "systems=a23456789012345678901234567890123\n" MANIFEST_TAIL, -1 },
        { "schema=2\nscenes=main\nassets=assets\nsystems=systems\n" MANIFEST_TAIL, -1 },
    };
    char systems[32];
    for (size_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        const int32_t rc = pal_project_manifest_parse(cases[i].text, strlen(cases[i].text), systems);
        if (rc != cases[i].rc) {
            fprintf(stderr, "FAIL manifest case %u: got %d\n", (unsigned int)i, (int)rc);
            return 1;
        }
    }
    static const char with_nul[] = MANIFEST_HEAD "systems=sys\0tems\n" MANIFEST_TAIL;
    CHECK(pal_project_manifest_parse(with_nul, sizeof(with_nul) - 1u, systems) == -1);

    static char huge[PAL_PROJECT_MANIFEST_MAX + 1u];
    const char* valid = cases[0].text;
    memset(huge, '\n', sizeof(huge));
    memcpy(huge, valid, strlen(valid));
    CHECK(pal_project_manifest_parse(huge, PAL_PROJECT_MANIFEST_MAX, systems) == 0);
    CHECK(strcmp(systems, "systems") == 0);
    CHECK(pal_project_manifest_parse(huge, sizeof(huge), systems) == -1);
    return 0;
}

static int test_publish(PalProjectBuildConfig cfg) {
    char text[4096], expected[4096];
    PalProjectBuild* b = &g_build;
    CHECK(pal_project_build_open(b, &cfg) == 0);
    CHECK(strcmp(b->manifest.project_name, "game $(id); 'x' & y") == 0);
    CHECK(pal_project_build_poll(b) == PAL_PROJECT_BUILD_IDLE);

    CHECK(pal_project_build_start(b) == 0);
    CHECK(wait_build(b) == PAL_PROJECT_BUILD_READY);
    CHECK(ready_generation(cfg.stage_dir) == 1u);
    CHECK(read_text(cfg.stage_dir, "systems-1" PAL_PROJECT_LIB_SUFFIX, text, sizeof(text)) == 0);
    (void)snprintf(expected, sizeof(expected),
                   "-O3\n"
#if defined(__x86_64__) || defined(_M_X64)
                   "--target-cpu\nx86-64-v3\n"
#endif
                   "-I\n%s\n-I\n%s/packages\n-I\n%s/modules\n-I\n%s/runtime\n"
                   "-I\n%s/deps/stolas/src\n-I\n%s/deps/phoenix/src\n--emit\nshared-lib\n"
                   "%s/scripts/project_module.mojo\n-o\n%s/systems-1" PAL_PROJECT_LIB_SUFFIX ".tmp\n",
                   cfg.stage_dir, cfg.engine_root, cfg.engine_root, cfg.engine_root, cfg.engine_root, cfg.engine_root,
                   cfg.engine_root, cfg.stage_dir);
    CHECK(strcmp(text, expected) == 0);
    CHECK(read_text(cfg.stage_dir, "game_systems/__init__.mojo", text, sizeof(text)) == 0);

    /* Requests made during a build collapse into one follow-up. */
    CHECK(pal_project_build_start(b) == 0);
    CHECK(pal_project_build_start(b) == 1 && pal_project_build_start(b) == 1);
    CHECK(wait_build(b) == PAL_PROJECT_BUILD_READY && ready_generation(cfg.stage_dir) == 2u);
    CHECK(wait_build(b) == PAL_PROJECT_BUILD_READY && ready_generation(cfg.stage_dir) == 3u);
    CHECK(pal_project_build_poll(b) == PAL_PROJECT_BUILD_IDLE);
    CHECK(read_text(cfg.stage_dir, "systems-2" PAL_PROJECT_LIB_SUFFIX, text, sizeof(text)) == 0);
    CHECK(read_text(cfg.stage_dir, "ready.tmp", text, sizeof(text)) != 0);
    pal_project_build_close(b);
    return 0;
}

static int test_failures(PalProjectBuildConfig cfg, const char* self) {
    const char* const fail[] = { self, "--mock", "fail" };
    const char* const silent[] = { self, "--mock", "silent" };
    const char* const missing[] = { "malphas-missing-compiler" };
    const struct { const char* const* argv; uint32_t count; int32_t status; const char* message; } cases[] = {
        { fail, 3u, 3, "unknown declaration 'tik'" },
        { silent, 3u, -1, "Cannot publish the compiled systems" },
        { missing, 1u, -1, "Cannot start the Mojo compiler" },
    };
    char text[64];
    PalProjectBuild* b = &g_build;
    for (size_t i = 0u; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        cfg.compiler = cases[i].argv;
        cfg.compiler_count = cases[i].count;
        CHECK(pal_project_build_open(b, &cfg) == 0);
        CHECK(b->generation == 3u);
        const int32_t started = pal_project_build_start(b);
        CHECK(started == -1 || wait_build(b) == PAL_PROJECT_BUILD_FAILED);
        CHECK(b->status == cases[i].status);
        CHECK(strcmp(b->message, cases[i].message) == 0);
        if (i == 0u) CHECK(strstr(b->diagnostic, "systems/__init__.mojo:3:5: error: unknown declaration 'tik'"));
        CHECK(ready_generation(cfg.stage_dir) == 3u);
        CHECK(read_text(cfg.stage_dir, "systems-4" PAL_PROJECT_LIB_SUFFIX, text, sizeof(text)) != 0);
        CHECK(read_text(cfg.stage_dir, "systems-4" PAL_PROJECT_LIB_SUFFIX ".tmp", text, sizeof(text)) != 0);
        pal_project_build_close(b);
    }
    cfg.project_root = "relative/project";
    CHECK(pal_project_build_open(b, &cfg) == -1);
    return 0;
}

static int test_cancel(PalProjectBuildConfig cfg, const char* self) {
    const char* const hang[] = { self, "--mock", "hang" };
    PalProjectBuild* b = &g_build;
    cfg.compiler = hang;
    cfg.compiler_count = 3u;
    CHECK(pal_project_build_open(b, &cfg) == 0);
#if !defined(_WIN32)
    /* The compiler and its child inherit the write end, so end of file means both are gone. */
    int alive[2];
    CHECK(pipe(alive) == 0);
#endif
    CHECK(pal_project_build_start(b) == 0);
    for (int i = 0; i < 6000 && !strstr(b->diagnostic, "started"); ++i) {
        CHECK(pal_project_build_poll(b) == PAL_PROJECT_BUILD_RUNNING);
        sleep_ms(5);
    }
    CHECK(strstr(b->diagnostic, "started"));
    CHECK(pal_project_build_start(b) == 1);
    pal_project_build_cancel(b);
    CHECK(pal_project_build_poll(b) == PAL_PROJECT_BUILD_IDLE);
#if !defined(_WIN32)
    struct pollfd end = { .fd = alive[0], .events = POLLIN };
    char byte;
    close(alive[1]);
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
    CHECK(poll(&end, 1, 5000) == 1 && read(alive[0], &byte, 1u) == 0);
    close(alive[0]);
#endif
    CHECK(ready_generation(cfg.stage_dir) == 3u);

    CHECK(pal_project_build_start(b) == 0);
    pal_project_build_close(b);
#if !defined(_WIN32)
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
#endif
    return 0;
}

int main(int argc, char** argv) {
    if (argc > 3 && strcmp(argv[1], "--mock") == 0) return mock_compiler(argc, argv);

    char base[128], root[PAL_PROJECT_PATH_CAP], systems[PAL_PROJECT_PATH_CAP], stage[PAL_PROJECT_PATH_CAP];
    char link[PAL_PROJECT_PATH_CAP], path[PAL_PROJECT_PATH_CAP];
#if defined(_WIN32)
    char temp[64];
    const DWORD temp_len = GetTempPathA(sizeof(temp), temp);
    CHECK(temp_len > 0u && temp_len < sizeof(temp));
    (void)snprintf(base, sizeof(base), "%smalphas-build-%u", temp, (unsigned int)GetCurrentProcessId());
    CHECK(make_dir(base) == 0);
#else
    (void)snprintf(base, sizeof(base), "/tmp/malphas-build-XXXXXX");
    CHECK(mkdtemp(base) != NULL);
#endif
    CHECK(pal_project_join(root, base, "game $(id); 'x' & y") == 0 && make_dir(root) == 0);
    CHECK(pal_project_join(systems, root, "systems") == 0 && make_dir(systems) == 0);
    CHECK(pal_project_join(stage, base, "stage `id` %PATH%") == 0 && make_dir(stage) == 0);
    CHECK(pal_project_join(link, stage, "game_systems") == 0);
    CHECK(write_text(root, "malphas.project", MANIFEST_HEAD "systems=systems\n" MANIFEST_TAIL) == 0);
    CHECK(write_text(systems, "__init__.mojo", "\n") == 0);

    const char* const ok[] = { argv[0], "--mock", "ok" };
    const PalProjectBuildConfig cfg = {
        .project_root = root, .engine_root = base, .stage_dir = stage, .compiler = ok, .compiler_count = 3u,
    };
    const int failed = test_manifest() || test_publish(cfg) || test_failures(cfg, argv[0]) || test_cancel(cfg, argv[0]);

    static const char* const staged[] = {
        "ready", "systems-1" PAL_PROJECT_LIB_SUFFIX, "systems-2" PAL_PROJECT_LIB_SUFFIX, "systems-3" PAL_PROJECT_LIB_SUFFIX,
    };
    for (size_t i = 0u; i < sizeof(staged) / sizeof(staged[0]); ++i) {
        if (pal_project_join(path, stage, staged[i]) == 0) (void)remove(path);
    }
#if defined(_WIN32)
    (void)remove_dir(link);
#else
    (void)unlink(link);
#endif
    if (pal_project_join(path, systems, "__init__.mojo") == 0) (void)remove(path);
    if (pal_project_join(path, root, "malphas.project") == 0) (void)remove(path);
    (void)remove_dir(systems);
    (void)remove_dir(root);
    (void)remove_dir(stage);
    CHECK(remove_dir(base) == 0 || failed);
    if (failed) return 1;
    printf("PASS PROJECT BUILD | manifest, argv, publication, failures, cancellation\n");
    return 0;
}
