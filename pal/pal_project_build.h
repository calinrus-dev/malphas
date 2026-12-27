#ifndef MALPHAS_PAL_PROJECT_BUILD_H
#define MALPHAS_PAL_PROJECT_BUILD_H

/*
 * Builds a project's Mojo systems without Python and hands each library to the loaders in
 * pal_project.h and pal_win32_project.h through `<stage>/systems-<gen>.{so,dylib,dll}` and `<stage>/ready`.
 *
 * Single-threaded: the host calls start on a source change and poll once per frame. A failed build leaves
 * `ready` alone, so the host reports it from `message` and `diagnostic`.
 * POSIX includers define _POSIX_C_SOURCE 200809L before the first system header.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if defined(_WIN32)
  #ifndef WIN32_LEAN_AND_MEAN
    #define WIN32_LEAN_AND_MEAN
  #endif
  #include <windows.h>
  #define PAL_PROJECT_LIB_SUFFIX ".dll"
#else
  #include <errno.h>
  #include <fcntl.h>
  #include <signal.h>
  #include <spawn.h>
  #include <sys/types.h>
  #include <sys/wait.h>
  #include <unistd.h>
  #if defined(__APPLE__)
    #define PAL_PROJECT_LIB_SUFFIX ".dylib"
  #else
    #define PAL_PROJECT_LIB_SUFFIX ".so"
  #endif
#endif

#define PAL_PROJECT_MANIFEST_MAX   4096u
#define PAL_PROJECT_ROOT_MAX       240u /* same limit as read_project in runtime/workbench/project.mojo */
#define PAL_PROJECT_PATH_CAP       512u
#define PAL_PROJECT_ARG_CAP        32u
#define PAL_PROJECT_DIAGNOSTIC_CAP 16384u

#define PAL_PROJECT_BUILD_FAILED   (-1)
#define PAL_PROJECT_BUILD_IDLE     0
#define PAL_PROJECT_BUILD_RUNNING  1
#define PAL_PROJECT_BUILD_READY    2

typedef struct PalProjectManifest {
    char project_name[PAL_PROJECT_ROOT_MAX + 1u]; /* basename of the project folder */
    char systems[32];
    char systems_entry[PAL_PROJECT_PATH_CAP];     /* <root>/<systems>/__init__.mojo */
} PalProjectManifest;

typedef struct PalProjectBuildConfig {
    const char*        project_root; /* absolute folder that holds malphas.project */
    const char*        engine_root;  /* absolute folder with packages/, modules/, runtime/, deps/ and scripts/ */
    const char*        stage_dir;    /* absolute, existing and private to this build; the caller deletes it */
    const char* const* compiler;     /* leading argv, borrowed until close; NULL selects `mojo build` */
    uint32_t           compiler_count;
} PalProjectBuildConfig;

typedef struct PalProjectBuild {
    PalProjectManifest manifest;
    char               engine[PAL_PROJECT_ROOT_MAX + 1u];
    char               stage[PAL_PROJECT_ROOT_MAX + 1u];
    const char* const* compiler;
    uint32_t           compiler_count;
    uint32_t           generation;     /* last generation published in `ready` */
    int32_t            status;         /* last build: 0, the compiler's exit code, or -1 */
    uint8_t            running;
    uint8_t            queued;
    char               message[80];    /* first compiler error, sized for ProjectIo.message */
    uint32_t           diagnostic_len;
    char               diagnostic[PAL_PROJECT_DIAGNOSTIC_CAP];
#if defined(_WIN32)
    HANDLE             process;
    HANDLE             job;
    HANDLE             output;
#else
    pid_t              process;
    int                output;
#endif
} PalProjectBuild;

/* Same rule as valid_scene_name in runtime/workbench/project.mojo. */
static inline int32_t pal_project_name_ok(const char* s, size_t n) {
    static const char devices[][4] = { "con", "nul", "aux", "prn", "com", "lpt" };
    if (n < 1u || n > 31u) return 0;
    for (size_t i = 0u; i < n; ++i) {
        const char c = s[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'))
            return 0;
    }
    for (size_t d = 0u; d < 6u && (n == 3u || n == 4u); ++d) {
        if ((s[0] | 32) != devices[d][0] || (s[1] | 32) != devices[d][1] || (s[2] | 32) != devices[d][2]) continue;
        if (d < 4u ? n == 3u : (n == 4u && s[3] >= '0' && s[3] <= '9')) return 0;
    }
    return 1;
}

/* Absolute paths cannot be mistaken for compiler options. */
static inline int32_t pal_project_path_ok(const char* path) {
    const size_t n = path ? strlen(path) : 0u;
    if (n == 0u || n > PAL_PROJECT_ROOT_MAX) return 0;
    for (size_t i = 0u; i < n; ++i) {
        if ((unsigned char)path[i] < 32u || path[i] == 127) return 0;
    }
#if defined(_WIN32)
    return (path[0] == '\\' && path[1] == '\\') ||
           (n > 2u && path[1] == ':' && (path[2] == '\\' || path[2] == '/'));
#else
    return path[0] == '/';
#endif
}

static inline int32_t pal_project_join(char out[PAL_PROJECT_PATH_CAP], const char* dir, const char* leaf) {
    const int n = snprintf(out, PAL_PROJECT_PATH_CAP, "%s/%s", dir, leaf);
    return (n > 0 && n < (int)PAL_PROJECT_PATH_CAP) ? 0 : -1;
}

/* Accepts the key set of parse_project. The editor validates the scene, asset and size values it uses. */
static inline int32_t pal_project_manifest_parse(const char* data, size_t size, char out_systems[32]) {
    static const char* const keys[] = { "schema", "scenes", "assets", "systems", "width", "height", "pak" };
    const uint32_t key_count = (uint32_t)(sizeof(keys) / sizeof(keys[0]));
    uint32_t seen = 0u;
    if (!data || size > PAL_PROJECT_MANIFEST_MAX) return -1;
    for (size_t i = 0u; i < size; ++i) {
        const unsigned char c = (unsigned char)data[i];
        if ((c < 32u && c != '\n' && c != '\r' && c != '\t') || c == 127u) return -1;
    }
    for (size_t i = 0u; i < size; ++i) {
        const char* line = data + i;
        while (i < size && data[i] != '\n') ++i;
        size_t n = (size_t)(data + i - line);
        if (n > 0u && line[n - 1u] == '\r') --n;
        if (n == 0u || line[0] == '#') continue;
        const char* eq = (const char*)memchr(line, '=', n);
        if (!eq) return -1;
        const size_t key_len = (size_t)(eq - line);
        const size_t value_len = n - key_len - 1u;
        uint32_t k = 0u;
        while (k < key_count && (strlen(keys[k]) != key_len || memcmp(keys[k], line, key_len) != 0)) ++k;
        if (k == key_count || (seen & (1u << k)) != 0u || value_len == 0u) return -1;
        seen |= 1u << k;
        if (k == 0u && (value_len != 1u || eq[1] != '1')) return -1;
        if (k == 3u) {
            if (!pal_project_name_ok(eq + 1, value_len)) return -1;
            memcpy(out_systems, eq + 1, value_len);
            out_systems[value_len] = '\0';
        }
    }
    return (seen & 63u) == 63u ? 0 : -1;
}

static inline int32_t pal_project_manifest_read(const char* root, PalProjectManifest* out) {
    char path[PAL_PROJECT_PATH_CAP];
    char data[PAL_PROJECT_MANIFEST_MAX + 1u];
    memset(out, 0, sizeof(*out));
    if (!pal_project_path_ok(root) || pal_project_join(path, root, "malphas.project") != 0) return -1;
    FILE* file = fopen(path, "rb");
    if (!file) return -1;
    const size_t size = fread(data, 1u, sizeof(data), file);
    const int failed = ferror(file);
    fclose(file);
    if (failed || pal_project_manifest_parse(data, size, out->systems) != 0) return -1;

    size_t end = strlen(root);
    while (end > 0u && (root[end - 1u] == '/' || root[end - 1u] == '\\')) --end;
    size_t start = end;
    while (start > 0u && root[start - 1u] != '/' && root[start - 1u] != '\\') --start;
    memcpy(out->project_name, root + start, end - start);
    const int n = snprintf(out->systems_entry, sizeof(out->systems_entry), "%s/%s/__init__.mojo", root, out->systems);
    return (n > 0 && n < (int)sizeof(out->systems_entry)) ? 0 : -1;
}

static inline void pal_project_build_library_path(
    const PalProjectBuild* b, char out[PAL_PROJECT_PATH_CAP], const char* suffix
) {
    /* stage is at most 240 bytes, so this always fits. */
    (void)snprintf(out, PAL_PROJECT_PATH_CAP, "%s/systems-%u" PAL_PROJECT_LIB_SUFFIX "%s",
                   b->stage, b->generation + 1u, suffix);
}

static inline int32_t pal_project_replace_file(const char* from, const char* to) {
#if defined(_WIN32)
    return MoveFileExA(from, to, MOVEFILE_REPLACE_EXISTING) ? 0 : -1;
#else
    return rename(from, to);
#endif
}

/* scripts/project_module.mojo imports the project's systems folder as `game_systems`. */
static inline int32_t pal_project_link_systems(const char* target, const char* link) {
#if defined(_WIN32)
    /* Symbolic links store the target verbatim, and only backslashes resolve. Needs Developer Mode or elevation. */
    char native[PAL_PROJECT_PATH_CAP];
    size_t n = 0u;
    for (; target[n]; ++n) native[n] = (target[n] == '/') ? '\\' : target[n];
    native[n] = '\0';
    (void)RemoveDirectoryA(link);
    return CreateSymbolicLinkA(link, native, 0x1u | 0x2u /* directory, unprivileged */) ? 0 : -1;
#else
    (void)unlink(link);
    return symlink(target, link);
#endif
}

#if defined(_WIN32)

/* Quotes one argument so that CommandLineToArgvW and the MSVC runtime give back the same bytes. */
static inline int32_t pal_project_quote_arg(char* out, size_t cap, size_t* len, const char* arg) {
    size_t n = *len, slashes = 0u;
    if (n + 2u * strlen(arg) + 4u > cap) return -1;
    if (n > 0u) out[n++] = ' ';
    out[n++] = '"';
    for (; *arg; ++arg) {
        if (*arg == '\\') {
            ++slashes;
        } else {
            if (*arg == '"') {
                for (size_t i = 0u; i <= slashes; ++i) out[n++] = '\\';
            }
            slashes = 0u;
        }
        out[n++] = *arg;
    }
    while (slashes-- > 0u) out[n++] = '\\';
    out[n++] = '"';
    out[n] = '\0';
    *len = n;
    return 0;
}

static inline int32_t pal_project_spawn(PalProjectBuild* b, const char* const* argv) {
    char command[16384];
    size_t len = 0u;
    /* CreateProcess runs batch files through cmd.exe, which expands metacharacters inside quotes. */
    const size_t name_len = strlen(argv[0]);
    if (name_len >= 4u && (_stricmp(argv[0] + name_len - 4u, ".bat") == 0 ||
                           _stricmp(argv[0] + name_len - 4u, ".cmd") == 0)) return -1;
    for (uint32_t i = 0u; argv[i]; ++i) {
        if (pal_project_quote_arg(command, sizeof(command), &len, argv[i]) != 0) return -1;
    }

    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    HANDLE write_end = NULL;
    if (!CreatePipe(&b->output, &write_end, &inherit, 65536u)) return -1;
    (void)SetHandleInformation(b->output, HANDLE_FLAG_INHERIT, 0u);
    HANDLE null_in = CreateFileA("NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                                 OPEN_EXISTING, 0u, NULL);

    /* The job lets cancel stop the linker and any other process the compiler starts. */
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
    memset(&limits, 0, sizeof(limits));
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    b->job = CreateJobObjectA(NULL, NULL);

    STARTUPINFOA startup;
    PROCESS_INFORMATION info;
    memset(&startup, 0, sizeof(startup));
    memset(&info, 0, sizeof(info));
    startup.cb = sizeof(startup);
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = null_in;
    startup.hStdOutput = write_end;
    startup.hStdError = write_end;
    int32_t ok = b->job && null_in != INVALID_HANDLE_VALUE &&
        SetInformationJobObject(b->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) &&
        CreateProcessA(NULL, command, NULL, NULL, TRUE, CREATE_NO_WINDOW | CREATE_SUSPENDED, NULL, NULL,
                       &startup, &info);
    if (ok && !AssignProcessToJobObject(b->job, info.hProcess)) {
        (void)TerminateProcess(info.hProcess, 1u);
        (void)CloseHandle(info.hProcess);
        (void)CloseHandle(info.hThread);
        ok = 0;
    }
    if (null_in != INVALID_HANDLE_VALUE) (void)CloseHandle(null_in);
    (void)CloseHandle(write_end);
    if (!ok) {
        if (b->job) (void)CloseHandle(b->job);
        (void)CloseHandle(b->output);
        return -1;
    }
    (void)ResumeThread(info.hThread);
    (void)CloseHandle(info.hThread);
    b->process = info.hProcess;
    return 0;
}

static inline int32_t pal_project_reap(PalProjectBuild* b, int32_t* out_status) {
    DWORD code = 1u;
    if (WaitForSingleObject(b->process, 0u) == WAIT_TIMEOUT) return 0;
    *out_status = GetExitCodeProcess(b->process, &code) ? (int32_t)code : -1;
    return 1;
}

static inline void pal_project_kill(PalProjectBuild* b) {
    (void)TerminateJobObject(b->job, 1u);
    (void)WaitForSingleObject(b->process, INFINITE);
}

static inline uint32_t pal_project_read_output(PalProjectBuild* b, char* out, uint32_t cap) {
    DWORD available = 0u, got = 0u;
    if (!PeekNamedPipe(b->output, NULL, 0u, NULL, &available, NULL) || available == 0u) return 0u;
    return ReadFile(b->output, out, available < cap ? available : cap, &got, NULL) ? (uint32_t)got : 0u;
}

static inline void pal_project_release(PalProjectBuild* b) {
    (void)CloseHandle(b->job);
    (void)CloseHandle(b->process);
    (void)CloseHandle(b->output);
}

#else

extern char** environ;

static inline int32_t pal_project_spawn(PalProjectBuild* b, const char* const* argv) {
    int fds[2];
    if (pipe(fds) != 0) return -1;
    (void)fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    (void)fcntl(fds[0], F_SETFL, O_NONBLOCK);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    (void)posix_spawn_file_actions_init(&actions);
    (void)posix_spawnattr_init(&attr);
    /* Its own process group lets cancel stop the linker and any other process the compiler starts. */
    int rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    if (rc == 0) rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
    if (rc == 0) {
        char* args[PAL_PROJECT_ARG_CAP];
        memcpy(args, argv, sizeof(args)); /* posix_spawnp takes char* const* but does not write to it */
        rc = posix_spawnp(&b->process, args[0], &actions, &attr, args, environ);
    }
    (void)posix_spawnattr_destroy(&attr);
    (void)posix_spawn_file_actions_destroy(&actions);
    (void)close(fds[1]);
    if (rc != 0) {
        (void)close(fds[0]);
        return -1;
    }
    b->output = fds[0];
    return 0;
}

static inline int32_t pal_project_reap(PalProjectBuild* b, int32_t* out_status) {
    int raw = 0;
    const pid_t pid = waitpid(b->process, &raw, WNOHANG);
    if (pid == 0) return 0;
    if (pid < 0) *out_status = -1;
    else *out_status = WIFEXITED(raw) ? WEXITSTATUS(raw) : 128 + WTERMSIG(raw);
    return 1;
}

static inline void pal_project_kill(PalProjectBuild* b) {
    (void)kill(-b->process, SIGKILL);
    while (waitpid(b->process, NULL, 0) < 0 && errno == EINTR) {}
}

static inline uint32_t pal_project_read_output(PalProjectBuild* b, char* out, uint32_t cap) {
    const ssize_t n = read(b->output, out, cap);
    return n > 0 ? (uint32_t)n : 0u;
}

static inline void pal_project_release(PalProjectBuild* b) {
    (void)close(b->output);
}

#endif

/* Reads at most one full 64 KiB pipe, so a noisy compiler cannot hold the frame. */
static inline void pal_project_build_drain(PalProjectBuild* b) {
    const uint32_t half = PAL_PROJECT_DIAGNOSTIC_CAP / 2u;
    char chunk[4096];
    for (uint32_t i = 0u; i < 16u; ++i) {
        const uint32_t n = pal_project_read_output(b, chunk, sizeof(chunk));
        if (n == 0u) return;
        if (b->diagnostic_len + n >= PAL_PROJECT_DIAGNOSTIC_CAP) {
            /* Warnings can fill the buffer first. Drop the oldest until an error sits in the first half. */
            const char* error = strstr(b->diagnostic, "error:");
            if (error && error < b->diagnostic + half) continue;
            memmove(b->diagnostic, b->diagnostic + half, b->diagnostic_len - half);
            b->diagnostic_len -= half;
        }
        memcpy(b->diagnostic + b->diagnostic_len, chunk, n);
        b->diagnostic_len += n;
        b->diagnostic[b->diagnostic_len] = '\0';
    }
}

static inline int32_t pal_project_build_fail(PalProjectBuild* b, int32_t status, const char* fallback) {
    char path[PAL_PROJECT_PATH_CAP];
    pal_project_build_library_path(b, path, ".tmp");
    (void)remove(path);
    const char* text = strstr(b->diagnostic, "error:");
    text = text ? text + 6 : fallback;
    while (*text == ' ') ++text;
    size_t n = 0u;
    for (; n + 1u < sizeof(b->message) && text[n] && text[n] != '\n' && text[n] != '\r'; ++n) {
        b->message[n] = (text[n] >= 32 && text[n] < 127) ? text[n] : '?';
    }
    b->message[n] = '\0';
    b->status = status;
    return PAL_PROJECT_BUILD_FAILED;
}

/* The library must be in place before `ready` names it. */
static inline int32_t pal_project_build_publish(PalProjectBuild* b) {
    char from[PAL_PROJECT_PATH_CAP], to[PAL_PROJECT_PATH_CAP];
    pal_project_build_library_path(b, from, ".tmp");
    pal_project_build_library_path(b, to, "");
    if (pal_project_replace_file(from, to) != 0) return -1;
    if (pal_project_join(from, b->stage, "ready.tmp") != 0 || pal_project_join(to, b->stage, "ready") != 0) return -1;
    FILE* file = fopen(from, "wb");
    if (!file) return -1;
    const int written = fprintf(file, "%u 0\n\n", b->generation + 1u);
    if (fclose(file) != 0 || written < 0 || pal_project_replace_file(from, to) != 0) return -1;
    b->generation += 1u;
    return 0;
}

static inline int32_t pal_project_build_open(PalProjectBuild* b, const PalProjectBuildConfig* cfg) {
    static const char* const mojo_build[] = { "mojo", "build" };
    char path[PAL_PROJECT_PATH_CAP], target[PAL_PROJECT_PATH_CAP];
    memset(b, 0, sizeof(*b));
    if (!pal_project_path_ok(cfg->engine_root) || !pal_project_path_ok(cfg->stage_dir)) return -1;
    if (pal_project_manifest_read(cfg->project_root, &b->manifest) != 0) return -1;
    memcpy(b->engine, cfg->engine_root, strlen(cfg->engine_root));
    memcpy(b->stage, cfg->stage_dir, strlen(cfg->stage_dir));
    b->compiler = cfg->compiler ? cfg->compiler : mojo_build;
    b->compiler_count = cfg->compiler ? cfg->compiler_count : 2u;

    if (pal_project_join(target, cfg->project_root, b->manifest.systems) != 0 ||
        pal_project_join(path, b->stage, "game_systems") != 0 || pal_project_link_systems(target, path) != 0) return -1;
    /* The loaders ignore generations they have already seen, so continue from the published one. */
    if (pal_project_join(path, b->stage, "ready") != 0) return -1;
    FILE* ready = fopen(path, "rb");
    if (ready) {
        if (fscanf(ready, "%u", &b->generation) != 1) b->generation = 0u;
        fclose(ready);
    }
    return 0;
}

/* Returns 0 when the compiler starts, 1 when a running build queues one follow-up, -1 on failure. */
static inline int32_t pal_project_build_start(PalProjectBuild* b) {
    /* The command is that of build_project_systems in scripts/build_core.py. */
    static const char* const include_dirs[] = { "packages", "modules", "runtime", "deps/stolas/src", "deps/phoenix/src" };
    const char* argv[PAL_PROJECT_ARG_CAP] = { NULL };
    char includes[5][PAL_PROJECT_PATH_CAP], module[PAL_PROJECT_PATH_CAP], output[PAL_PROJECT_PATH_CAP];
    if (b->running) {
        b->queued = 1u;
        return 1;
    }
    b->queued = 0u;
    b->status = 0;
    b->message[0] = '\0';
    b->diagnostic_len = 0u;
    b->diagnostic[0] = '\0';

    uint32_t n = 0u;
    /* The arguments below take 20 slots and the terminating NULL one more. */
    if (b->compiler_count == 0u || b->compiler_count > PAL_PROJECT_ARG_CAP - 21u) {
        return pal_project_build_fail(b, -1, "Invalid compiler command");
    }
    for (; n < b->compiler_count; ++n) argv[n] = b->compiler[n];
    argv[n++] = "-O3";
#if defined(__x86_64__) || defined(_M_X64)
    argv[n++] = "--target-cpu"; /* SDK baseline */
    argv[n++] = "x86-64-v3";
#endif
    argv[n++] = "-I";
    argv[n++] = b->stage;
    for (uint32_t i = 0u; i < 5u; ++i) {
        (void)pal_project_join(includes[i], b->engine, include_dirs[i]);
        argv[n++] = "-I";
        argv[n++] = includes[i];
    }
    (void)pal_project_join(module, b->engine, "scripts/project_module.mojo");
    pal_project_build_library_path(b, output, ".tmp");
    argv[n++] = "--emit";
    argv[n++] = "shared-lib";
    argv[n++] = module;
    argv[n++] = "-o";
    argv[n++] = output;

    (void)remove(output);
    if (pal_project_spawn(b, argv) != 0) return pal_project_build_fail(b, -1, "Cannot start the Mojo compiler");
    b->running = 1u;
    return 0;
}

/* Never blocks. Returns READY or FAILED once per finished build; a queued request starts on the next call. */
static inline int32_t pal_project_build_poll(PalProjectBuild* b) {
    int32_t status = 0;
    if (!b->running) {
        if (!b->queued) return PAL_PROJECT_BUILD_IDLE;
        return pal_project_build_start(b) == 0 ? PAL_PROJECT_BUILD_RUNNING : PAL_PROJECT_BUILD_FAILED;
    }
    const int32_t exited = pal_project_reap(b, &status);
    pal_project_build_drain(b);
    if (!exited) return PAL_PROJECT_BUILD_RUNNING;
    pal_project_release(b);
    b->running = 0u;
    if (status != 0) return pal_project_build_fail(b, status, "Check the compiler output");
    if (pal_project_build_publish(b) != 0) return pal_project_build_fail(b, -1, "Cannot publish the compiled systems");
    return PAL_PROJECT_BUILD_READY;
}

/* Stops the compiler and drops any queued request. The published generation stays. */
static inline void pal_project_build_cancel(PalProjectBuild* b) {
    b->queued = 0u;
    if (!b->running) return;
    pal_project_kill(b);
    pal_project_release(b);
    b->running = 0u;
    (void)pal_project_build_fail(b, -1, "Build canceled");
}

static inline void pal_project_build_close(PalProjectBuild* b) {
    pal_project_build_cancel(b);
    memset(b, 0, sizeof(*b));
}

#endif /* MALPHAS_PAL_PROJECT_BUILD_H */
