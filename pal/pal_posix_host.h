#ifndef MALPHAS_PAL_POSIX_HOST_H
#define MALPHAS_PAL_POSIX_HOST_H

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__linux__)
  #include <sys/inotify.h>
#endif

#include "malphas_abi.h"

/* Host Callbacks (Strict <= 4 Scalar Args C ABI) */
#define MAX_REGISTERED_SCHEMAS 32u

static MalphasComponentSchema g_schemas[MAX_REGISTERED_SCHEMAS];
static uint32_t g_schema_count = 0u;
static int32_t  g_schema_validating_reload = 0;
static const char* g_resource_dir = NULL;
static const char* g_pak_path = NULL;

static void* host_alloc_pages(uint64_t size_bytes, uint32_t align_bytes) {
    (void)align_bytes;
    void* p = mmap(NULL, (size_t)size_bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return (p == MAP_FAILED) ? NULL : p;
}

static void host_free_pages(void* ptr, uint64_t size_bytes) {
    if (ptr && size_bytes > 0ULL) munmap(ptr, (size_t)size_bytes);
}

static int32_t host_register_schema(const void* schema_ptr, uint32_t count) {
    if (!schema_ptr || count == 0u || count > MAX_REGISTERED_SCHEMAS) return -1;
    const MalphasComponentSchema* incoming = (const MalphasComponentSchema*)schema_ptr;
    for (uint32_t i = 0; i < count; ++i) {
        if (incoming[i].schema_hash == 0ULL || incoming[i].element_size == 0u) return -1;
    }
    if (g_schema_validating_reload && g_schema_count > 0u) {
        if (count != g_schema_count) return -2;
        for (uint32_t i = 0; i < count; ++i) {
            if (incoming[i].schema_hash != g_schemas[i].schema_hash ||
                incoming[i].element_size != g_schemas[i].element_size ||
                incoming[i].alignment != g_schemas[i].alignment) {
                return -2;
            }
        }
        return (int32_t)count;
    }
    memcpy(g_schemas, incoming, (size_t)count * sizeof(MalphasComponentSchema));
    g_schema_count = count;
    return (int32_t)count;
}

static void host_log_msg(uint32_t level, const char* utf8_ptr, uint32_t byte_len) {
    (void)level;
    if (utf8_ptr && byte_len > 0u) {
        fwrite(utf8_ptr, 1u, (size_t)byte_len, stdout);
        fputc('\n', stdout);
    }
}

static int host_open_readonly_resource(const char* path) {
    int fd = open(path, O_RDONLY);
    if (fd >= 0 || path[0] == '/') return fd;
    if (g_pak_path && g_pak_path[0] &&
        (strcmp(path, "build/assets/showcase.mpak") == 0 ||
         strcmp(path, "assets/showcase.mpak") == 0 ||
         strcmp(path, "showcase.mpak") == 0)) {
        fd = open(g_pak_path, O_RDONLY);
        if (fd >= 0) return fd;
    }
    if (g_resource_dir && g_resource_dir[0]) {
        char alt[4096];
        if (strstr(path, "ui_atlas.mui") != NULL) {
            int n = snprintf(alt, sizeof(alt), "%s/assets/ui_atlas.mui", g_resource_dir);
            if (n > 0 && (size_t)n < sizeof(alt)) {
                fd = open(alt, O_RDONLY);
                if (fd >= 0) return fd;
            }
        } else if (strncmp(path, "assets/", 7u) == 0) {
            int n = snprintf(alt, sizeof(alt), "%s/%s", g_resource_dir, path);
            if (n > 0 && (size_t)n < sizeof(alt)) {
                fd = open(alt, O_RDONLY);
                if (fd >= 0) return fd;
            }
        }
    }
    return -1;
}

static int32_t host_read_file(const char* path, void* out_buf, uint64_t max_bytes, uint64_t* out_size) {
    if (!path || path[0] == '\0' || !out_size) return -1;
    *out_size = 0ULL;
    int fd = host_open_readonly_resource(path);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        return -1;
    }
    const uint64_t fsz = (uint64_t)st.st_size;
    *out_size = fsz;
    if (!out_buf) {
        close(fd);
        return 0;
    }
    if (fsz > max_bytes) {
        close(fd);
        return -2;
    }
    uint8_t* dst = (uint8_t*)out_buf;
    uint64_t off = 0ULL;
    while (off < fsz) {
        const size_t chunk = (fsz - off > 65536ULL) ? 65536u : (size_t)(fsz - off);
        ssize_t n = read(fd, dst + off, chunk);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -3;
        }
        if (n == 0) break;
        off += (uint64_t)n;
    }
    close(fd);
    *out_size = off;
    return (off == fsz) ? 0 : -4;
}

/* Hot-Reloadable Freestanding Core Module (mtime + schema_hash validated) */
typedef struct CoreModule {
    void*             handle;
    MalphasInitFn     init_fn;
    MalphasTickFn     tick_fn;
    MalphasReloadFn   reload_fn;
    MalphasShutdownFn shutdown_fn;
    uint64_t          mtime_ns;
    uint64_t          file_size;
    uint32_t          generation;
    char              staged_path[256];
} CoreModule;

static int stat_core_file(const char* path, uint64_t* out_mtime_ns, uint64_t* out_size) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#if defined(__APPLE__)
    *out_mtime_ns = (uint64_t)st.st_mtimespec.tv_sec * 1000000000ULL + (uint64_t)st.st_mtimespec.tv_nsec;
#else
    *out_mtime_ns = (uint64_t)st.st_mtim.tv_sec * 1000000000ULL + (uint64_t)st.st_mtim.tv_nsec;
#endif
    *out_size = (uint64_t)st.st_size;
    return 0;
}

static int copy_file_bytes(const char* src, const char* dst) {
    int in_fd = open(src, O_RDONLY);
    if (in_fd < 0) return -1;
    int out_fd = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0700);
    if (out_fd < 0) { close(in_fd); return -2; }
    uint8_t buf[16384];
    ssize_t n;
    int rc = 0;
    while ((n = read(in_fd, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out_fd, buf + off, (size_t)(n - off));
            if (w <= 0) { rc = -3; break; }
            off += w;
        }
        if (rc != 0) break;
    }
    if (n < 0) rc = -4;
    close(out_fd);
    close(in_fd);
    return rc;
}

#define LOAD_CORE_SYM(dst, h, name) \
    do { void* _sym = dlsym((h), (name)); memcpy(&(dst), &_sym, sizeof(dst)); } while (0)

static int core_load_staged(const char* src_path, uint32_t gen, CoreModule* out) {
    memset(out, 0, sizeof(*out));
    if (stat_core_file(src_path, &out->mtime_ns, &out->file_size) != 0 || out->file_size == 0ULL) {
        return -1;
    }
    snprintf(out->staged_path, sizeof(out->staged_path), "/tmp/malphas_core_%d_%u.so", (int)getpid(), gen);
    if (copy_file_bytes(src_path, out->staged_path) != 0) {
        unlink(out->staged_path);
        return -2;
    }
    void* h = dlopen(out->staged_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        fprintf(stderr, "error: dlopen('%s') failed: %s\n", src_path, dlerror());
        unlink(out->staged_path);
        return -3;
    }
    out->handle     = h;
    out->generation = gen;
    LOAD_CORE_SYM(out->init_fn,     h, "malphas_init");
    LOAD_CORE_SYM(out->tick_fn,     h, "malphas_tick");
    LOAD_CORE_SYM(out->reload_fn,   h, "malphas_reload");
    LOAD_CORE_SYM(out->shutdown_fn, h, "malphas_shutdown");
    if (!out->init_fn || !out->tick_fn || !out->reload_fn || !out->shutdown_fn) {
        dlclose(h);
        unlink(out->staged_path);
        memset(out, 0, sizeof(*out));
        return -4;
    }
    return 0;
}

static void core_unload(CoreModule* m) {
    if (!m) return;
    if (m->handle) dlclose(m->handle);
    if (m->staged_path[0]) unlink(m->staged_path);
    memset(m, 0, sizeof(*m));
}

#if defined(__linux__)

static int core_try_hot_reload(const char* core_path, CoreModule* active, MalphasHostTable* host) {
    uint64_t mtime_ns = 0ULL, fsize = 0ULL;
    if (stat_core_file(core_path, &mtime_ns, &fsize) != 0) return 0;
    if (mtime_ns == active->mtime_ns && fsize == active->file_size) return 0;

    CoreModule candidate;
    if (core_load_staged(core_path, active->generation + 1u, &candidate) != 0) {
        return -1;
    }
    const uint64_t prev_world = host->frame_state->world_state_ptr;
    g_schema_validating_reload = 1;
    const int32_t rc = candidate.reload_fn(host, prev_world);
    g_schema_validating_reload = 0;

    if (rc != 0) {
        fprintf(stderr, "HOT-RELOAD REJECTED | schema_hash mismatch or reload rc=%d (keeping gen=%u)\n", rc, active->generation);
        core_unload(&candidate);
        active->mtime_ns  = mtime_ns;
        active->file_size = fsize;
        return -2;
    }

    core_unload(active);
    *active = candidate;
    printf("HOT-RELOAD OK | gen=%u schemas=%u world=0x%" PRIx64 "\n",
           active->generation, g_schema_count, host->frame_state->world_state_ptr);
    fflush(stdout);
    return 1;
}

static int setup_inotify_watch(const char* core_path) {
    int ifd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (ifd < 0) return -1;
    char dir[512];
    const char* slash = strrchr(core_path, '/');
    if (slash && (size_t)(slash - core_path) < sizeof(dir) - 1u) {
        size_t len = (size_t)(slash - core_path);
        memcpy(dir, core_path, len);
        dir[len] = '\0';
        if (len == 0u) strcpy(dir, "/");
    } else {
        strcpy(dir, ".");
    }
    inotify_add_watch(ifd, dir, IN_CLOSE_WRITE | IN_MOVED_TO | IN_ATTRIB);
    return ifd;
}

static void drain_inotify(int ifd) {
    if (ifd < 0) return;
    char buf[1024];
    while (read(ifd, buf, sizeof(buf)) > 0) {}
}

#endif /* __linux__ */

#endif /* MALPHAS_PAL_POSIX_HOST_H */
