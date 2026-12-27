/* Private extension after the 40-byte host I/O table, enabled per tick. */
#include <sys/socket.h>

#define PROJECT_UPDATES_FLAG 32u

/* Suffix of the staged libraries, the same as in pal_project_build.h and host_core_ext() of scripts/build_core.py. */
#if defined(__APPLE__)
  #define PAL_PROJECT_LIB_SUFFIX ".dylib"
#else
  #define PAL_PROJECT_LIB_SUFFIX ".so"
#endif

typedef struct {
    uint8_t can_apply;
    uint8_t notice;
    char lines[5][80];
} ProjectUpdateResult;

typedef struct {
    MalphasHostIoTable base;
    const char* root;
    int32_t (*tick)(uint64_t, uint64_t, uint32_t, uint64_t);
    uint32_t generation;
    int32_t status; /* 0 loaded or no build expected, 1 first build pending, -1 build failed, -2 load failed */
    char message[80];
    uint8_t request;
    uint8_t busy;
    uint8_t changed;
    ProjectUpdateResult updates;
} ProjectIo;

/* What the command line says about the project, and the systems library in use. */
typedef struct {
    ProjectIo   io;
    const char* stage;       /* folder where a launcher publishes each build */
    const char* systems_lib; /* or one prebuilt library */
    void*       systems;
    uint64_t    lib_mtime;
    uint64_t    lib_size;
    int         updates_fd;  /* socket of the update panel, or -1 */
} ProjectHost;

_Static_assert(offsetof(ProjectIo, request) == 144, "Editor project table prefix");
_Static_assert(sizeof(ProjectUpdateResult) == 402 && sizeof(ProjectIo) == 552, "Editor update layout");

static void project_update_error(ProjectIo* io, int* fd) {
    close(*fd);
    *fd = -1;
    io->busy = 0;
    io->changed = 1;
    io->updates = (ProjectUpdateResult){ .notice = 1, .lines = { "Update launcher disconnected" } };
}

static void project_receive(ProjectIo* io, int* fd) {
    ssize_t n = recv(*fd, &io->updates, sizeof(io->updates), MSG_DONTWAIT);
    if (n == (ssize_t)sizeof(io->updates)) {
        io->busy = 0;
        io->changed = 1;
    } else if (n >= 0 || (errno != EAGAIN && errno != EINTR)) {
        project_update_error(io, fd);
    }
}

static void project_request(ProjectIo* io, int* fd) {
    io->changed = 0;
    if (!io->request) return;
    if (send(*fd, &io->request, 1, MSG_DONTWAIT) != 1) {
        project_update_error(io, fd);
    } else {
        io->busy = io->request;
    }
    io->request = 0;
}

static void project_refresh(ProjectIo* io, const char* stage, void** active, MalphasHostTable* host) {
    if (io->generation == 0u) io->status = 1;
    char path[4096];
    if (snprintf(path, sizeof(path), "%s/ready", stage) >= (int)sizeof(path)) return;
    FILE* file = fopen(path, "r");
    if (!file) return;
    unsigned int generation = 0;
    int status = 0;
    if (fscanf(file, "%u %d\n", &generation, &status) != 2 || generation <= io->generation) {
        fclose(file);
        return;
    }
    io->generation = generation;
    if (!fgets(io->message, sizeof(io->message), file)) io->message[0] = 0;
    io->message[strcspn(io->message, "\r\n")] = 0;
    fclose(file);
    io->status = -1;
    if (status != 0) return;

    io->status = -2;
    if (snprintf(path, sizeof(path), "%s/systems-%u" PAL_PROJECT_LIB_SUFFIX, stage, generation) >= (int)sizeof(path)) return;
    void* next = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!next) {
        fprintf(stderr, "Project load failed: %s\n", dlerror());
        return;
    }
    MalphasReloadFn reload;
    int32_t (*tick)(uint64_t, uint64_t, uint32_t, uint64_t);
    LOAD_CORE_SYM(reload, next, "malphas_reload");
    LOAD_CORE_SYM(tick, next, "malphas_system_tick");
    if (!reload || !tick || reload(host, host->frame_state->world_state_ptr) != 0) {
        dlclose(next);
        return;
    }
    if (*active) dlclose(*active);
    *active = next;
    io->tick = tick;
    io->status = 0;
}

static int project_load_library(ProjectIo* io, const char* lib_path, void** active, MalphasHostTable* host) {
    if (!io || !lib_path || !lib_path[0] || !active || !host) return -1;
    io->generation += 1u;
    io->status = -2;
    /* dlopen of a path that is already mapped returns the old image, so load a copy per generation. */
    char staged[256];
    if (stage_library(lib_path, "systems", io->generation, staged, sizeof(staged)) != 0) {
        fprintf(stderr, "Project library load failed: cannot copy %s\n", lib_path);
        return -1;
    }
    void* next = dlopen(staged, RTLD_NOW | RTLD_LOCAL);
    unlink(staged);
    if (!next) {
        fprintf(stderr, "Project library load failed: %s\n", dlerror());
        return -1;
    }
    MalphasReloadFn reload;
    int32_t (*tick)(uint64_t, uint64_t, uint32_t, uint64_t);
    LOAD_CORE_SYM(reload, next, "malphas_reload");
    LOAD_CORE_SYM(tick, next, "malphas_system_tick");
    if (!reload || !tick || reload(host, host->frame_state->world_state_ptr) != 0) {
        dlclose(next);
        return -2;
    }
    if (*active) dlclose(*active);
    *active = next;
    io->tick = tick;
    io->status = 0;
    return 0;
}

/* Ticks the core. With --project, the core sees the project table during the tick, and systems that changed are loaded
 * first. `changed` reports a file event. A host without a file watch passes 0 and still finds a new build in the stage
 * every 12 frames and after an idle wait. Loading a build closes the library before it, whose callbacks are still in the
 * world. The core clears them at the start of the tick, so nothing may use the world between the two. */
static int32_t project_tick(ProjectHost* p, MalphasTickFn tick, MalphasHostTable* host, uint32_t changed) {
    if (!p->io.root) return tick(host);
    MalphasFrameState* frame = host->frame_state;
    const uint64_t io_table_ptr = frame->io_table_ptr;
    if (p->updates_fd >= 0) {
        project_receive(&p->io, &p->updates_fd);
        frame->frame_flags |= PROJECT_UPDATES_FLAG;
    }
    if (p->systems_lib) {
        struct stat st;
        if ((!p->systems || changed) && stat(p->systems_lib, &st) == 0 && st.st_size > 0) {
            const uint64_t mtime = (uint64_t)st.st_mtime;
            const uint64_t size = (uint64_t)st.st_size;
            if ((!p->systems || mtime != p->lib_mtime || size != p->lib_size) &&
                project_load_library(&p->io, p->systems_lib, &p->systems, host) == 0) {
                p->lib_mtime = mtime;
                p->lib_size = size;
            }
        }
    } else if (p->stage && (changed || frame->request_idle_wait || frame->frame_index % 12u == 0u)) {
        project_refresh(&p->io, p->stage, &p->systems, host);
    }
    p->io.base = *(const MalphasHostIoTable*)(uintptr_t)io_table_ptr;
    frame->io_table_ptr = (uint64_t)(uintptr_t)&p->io;
    frame->frame_flags |= MALPHAS_FRAME_FLAG_PROJECT;
    const int32_t rc = tick(host);
    frame->io_table_ptr = io_table_ptr;
    frame->frame_flags &= ~(MALPHAS_FRAME_FLAG_PROJECT | PROJECT_UPDATES_FLAG);
    if (rc == 0 && p->updates_fd >= 0) project_request(&p->io, &p->updates_fd);
    return rc;
}
