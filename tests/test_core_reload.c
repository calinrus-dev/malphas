/* Reload a core into a second dlopen image, unmap the first, then exercise the ECS hooks it registered. */
#define _GNU_SOURCE
#include "malphas_abi.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "FAIL CORE RELOAD: %s\n", #expr); return 1; } } while (0)
#define UI_CAPACITY 16384u
#define KEY_F5 16u

typedef struct Core {
    void* handle;
    MalphasInitFn init;
    MalphasTickFn tick;
    MalphasReloadFn reload;
    MalphasShutdownFn shutdown;
} Core;

static uint64_t live_bytes;

static void* alloc_pages(uint64_t bytes, uint32_t alignment) {
    (void)alignment;
    void* p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    live_bytes += bytes;
    return p;
}

static void free_pages(void* p, uint64_t bytes) {
    if (munmap(p, bytes) == 0) live_bytes -= bytes;
}

static void dispatch_jobs(void* ptr, void* ctx, uint32_t count, uint32_t grain) {
    (void)grain;
    MalphasJobFn job;
    memcpy(&job, &ptr, sizeof(job));
    job(ctx, 0, count, 0);
}

static int32_t register_schema(const void* schema, uint32_t count) {
    return schema && count ? 0 : -1;
}

static int copy_file(const char* src, const char* dst) {
    char buf[65536];
    size_t n;
    FILE* in = fopen(src, "rb");
    FILE* out = fopen(dst, "wb");
    int ok = in && out;
    while (ok && (n = fread(buf, 1, sizeof(buf), in)) > 0) ok = fwrite(buf, 1, n, out) == n;
    if (in) { ok = ok && !ferror(in); fclose(in); }
    if (out && fclose(out) != 0) ok = 0;
    return ok;
}

static int load_symbol(void* handle, const char* name, void* out) {
    void* sym = dlsym(handle, name);
    memcpy(out, &sym, sizeof(sym));
    return sym != NULL;
}

static int load_core(const char* path, Core* core) {
    core->handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!core->handle) { fprintf(stderr, "%s\n", dlerror()); return 0; }
    return load_symbol(core->handle, "malphas_init", &core->init) &&
           load_symbol(core->handle, "malphas_tick", &core->tick) &&
           load_symbol(core->handle, "malphas_reload", &core->reload) &&
           load_symbol(core->handle, "malphas_shutdown", &core->shutdown);
}

static int32_t press(const Core* core, MalphasHostTable* host, uint32_t key, uint32_t modifiers) {
    const MalphasInputEvent event = {MALPHAS_EVENT_KEY, key, 0, 0};
    MalphasFrameState* frame = host->frame_state;
    ++frame->frame_index;
    frame->key_modifiers = modifiers;
    frame->input_events_ptr = key ? (uintptr_t)&event : 0u;
    frame->input_count = key != 0u;
    return core->tick(host);
}

static int run(const char* path_a, const char* path_b, int workbench) {
    MalphasFrameState frame = {0};
    MalphasVkCaps caps = {0};
    MalphasHostTable host = {
        .abi_version = MALPHAS_ABI_VERSION, .platform_id = MALPHAS_PLATFORM_LINUX,
        .alloc_pages = alloc_pages, .free_pages = free_pages, .dispatch_jobs = dispatch_jobs,
        .register_schema = register_schema, .vk_caps = &caps, .frame_state = &frame
    };
    frame.dt_seconds = 1.0f / 60.0f;
    frame.fb_width = 1280u;
    frame.fb_height = 720u;
    void* prims = NULL;
    if (workbench) {
        prims = alloc_pages(UI_CAPACITY * sizeof(MalphasUIPrimitive), 64u);
        CHECK(prims);
        frame.ui_primitives_ptr = (uintptr_t)prims;
        frame.ui_primitive_capacity = UI_CAPACITY;
    }

    Core a, b;
    CHECK(load_core(path_a, &a) && a.init(&host) == 0);
    CHECK(press(&a, &host, 0u, 0u) == 0);
    if (workbench) {
        /* Reload during Play, while the authored world is parked beside the sandbox. */
        const uint64_t edit_bytes = live_bytes;
        CHECK(press(&a, &host, KEY_F5, 0u) == 0 && live_bytes > edit_bytes);
    }

    const uint64_t world = frame.world_state_ptr;
    CHECK(load_core(path_b, &b) && b.tick != a.tick);
    CHECK(b.reload(&host, world) == 0 && frame.world_state_ptr == world);
    CHECK(dlclose(a.handle) == 0 && !dlopen(path_a, RTLD_NOW | RTLD_NOLOAD));

    CHECK(press(&b, &host, 0u, 0u) == 0);
    if (workbench) {
        CHECK(press(&b, &host, KEY_F5, 0u) == 0);             /* Stop: destroys the sandbox world */
        const uint64_t selected = frame.selected_entity_id;
        /* Duplicate spawns in the authored world; Undo replaces that world. */
        CHECK(press(&b, &host, 'D', MALPHAS_MOD_CTRL) == 0 && frame.selected_entity_id != selected);
        CHECK(press(&b, &host, 'Z', MALPHAS_MOD_CTRL) == 0 && frame.selected_entity_id == selected);
    }
    b.shutdown(&host);
    if (prims) free_pages(prims, UI_CAPACITY * sizeof(MalphasUIPrimitive));
    CHECK(!frame.world_state_ptr && !live_bytes);
    CHECK(dlclose(b.handle) == 0);
    return 0;
}

int main(int argc, char** argv) {
    if (argc != 3 || (strcmp(argv[1], "player") != 0 && strcmp(argv[1], "editor") != 0)) {
        fprintf(stderr, "usage: %s player|editor <libmalphas_core.so>\n", argv[0]);
        return 2;
    }
    char dir[] = "/tmp/malphas_reload_XXXXXX", path_a[64], path_b[64];
    CHECK(mkdtemp(dir));
    snprintf(path_a, sizeof(path_a), "%s/core_a.so", dir);
    snprintf(path_b, sizeof(path_b), "%s/core_b.so", dir);
    const int rc = copy_file(argv[2], path_a) && copy_file(argv[2], path_b)
        ? run(path_a, path_b, strcmp(argv[1], "editor") == 0) : 1;
    unlink(path_a);
    unlink(path_b);
    rmdir(dir);
    if (rc == 0) printf("PASS CORE RELOAD | %s world survives unmapping the previous image\n", argv[1]);
    return rc;
}
