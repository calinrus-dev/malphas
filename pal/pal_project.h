/* Private extension after the unchanged 32-byte host I/O table, enabled per tick. */
#include <sys/socket.h>

#define PROJECT_UPDATES_FLAG 32u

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
    int32_t status;
    char message[80];
    uint8_t request;
    uint8_t busy;
    uint8_t changed;
    ProjectUpdateResult updates;
} ProjectIo;

_Static_assert(offsetof(ProjectIo, request) == 136, "Editor project table prefix");
_Static_assert(sizeof(ProjectUpdateResult) == 402 && sizeof(ProjectIo) == 544, "Editor update layout");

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
    if (snprintf(path, sizeof(path), "%s/systems-%u.so", stage, generation) >= (int)sizeof(path)) return;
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
