/* Private extension after the unchanged 32-byte host I/O table, enabled per tick. */
typedef struct {
    MalphasHostIoTable base;
    const char* root;
    int32_t (*tick)(uint64_t, uint64_t, uint32_t, uint64_t);
    uint32_t generation;
    int32_t status;
    char message[80];
} ProjectIo;

_Static_assert(sizeof(ProjectIo) == 136, "Editor project table layout");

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
